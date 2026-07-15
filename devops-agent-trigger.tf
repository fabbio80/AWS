# ---------------------------------------------------------------------------
# DevOps Agent trigger pipeline: CloudWatch Alarm -> SNS -> Lambda -> Webhook
# Everything here is gated by var.enable_devops_agent_trigger.
# ---------------------------------------------------------------------------

# Store the webhook URL + signing secret in Secrets Manager.
resource "aws_secretsmanager_secret" "devops_agent_webhook" {
  count       = var.enable_devops_agent_trigger ? 1 : 0
  name        = "${var.project_name}-devops-agent-webhook"
  description = "DevOps Agent webhook. Set value in console as JSON: {\"url\":\"...\",\"secret\":\"...\"}"
}

resource "aws_secretsmanager_secret_version" "devops_agent_webhook" {
  count     = var.enable_devops_agent_trigger ? 1 : 0
  secret_id = aws_secretsmanager_secret.devops_agent_webhook[0].id
  secret_string = jsonencode({
    url    = var.devops_agent_webhook_url
    secret = var.devops_agent_webhook_secret
  })
}

# SNS topic that CloudWatch alarms publish to.
resource "aws_sns_topic" "devops_agent" {
  count = var.enable_devops_agent_trigger ? 1 : 0
  name  = "${var.project_name}-devops-agent-alarms"
}

# --- Lambda packaging ---
data "archive_file" "trigger" {
  count       = var.enable_devops_agent_trigger ? 1 : 0
  type        = "zip"
  source_file = "${path.module}/lambda/devops_agent_trigger.py"
  output_path = "${path.module}/build/devops_agent_trigger.zip"
}

# --- Lambda IAM role ---
data "aws_iam_policy_document" "lambda_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "trigger" {
  count              = var.enable_devops_agent_trigger ? 1 : 0
  name               = "${var.project_name}-devops-agent-trigger-role"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
}

resource "aws_iam_role_policy_attachment" "trigger_logs" {
  count      = var.enable_devops_agent_trigger ? 1 : 0
  role       = aws_iam_role.trigger[0].name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

data "aws_iam_policy_document" "trigger_read_secret" {
  count = var.enable_devops_agent_trigger ? 1 : 0
  statement {
    effect    = "Allow"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [aws_secretsmanager_secret.devops_agent_webhook[0].arn]
  }
}

resource "aws_iam_role_policy" "trigger_read_secret" {
  count  = var.enable_devops_agent_trigger ? 1 : 0
  name   = "${var.project_name}-read-webhook-secret"
  role   = aws_iam_role.trigger[0].id
  policy = data.aws_iam_policy_document.trigger_read_secret[0].json
}

# --- Lambda function ---
resource "aws_lambda_function" "trigger" {
  count            = var.enable_devops_agent_trigger ? 1 : 0
  function_name    = "${var.project_name}-devops-agent-trigger"
  role             = aws_iam_role.trigger[0].arn
  handler          = "devops_agent_trigger.handler"
  runtime          = "python3.12"
  timeout          = 15
  filename         = data.archive_file.trigger[0].output_path
  source_code_hash = data.archive_file.trigger[0].output_base64sha256

  environment {
    variables = {
      WEBHOOK_SECRET_ARN = aws_secretsmanager_secret.devops_agent_webhook[0].arn
      SERVICE_NAME       = var.project_name
      PRIORITY           = "HIGH"
    }
  }
}

# --- Wire SNS -> Lambda ---
resource "aws_sns_topic_subscription" "trigger" {
  count     = var.enable_devops_agent_trigger ? 1 : 0
  topic_arn = aws_sns_topic.devops_agent[0].arn
  protocol  = "lambda"
  endpoint  = aws_lambda_function.trigger[0].arn
}

resource "aws_lambda_permission" "sns_invoke" {
  count         = var.enable_devops_agent_trigger ? 1 : 0
  statement_id  = "AllowSNSInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.trigger[0].function_name
  principal     = "sns.amazonaws.com"
  source_arn    = aws_sns_topic.devops_agent[0].arn
}
