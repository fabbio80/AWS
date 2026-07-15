# ---------------------------------------------------------------------------
# Investigation notifications via Lambda + SES (eu-west-1).
# Clean formatted email, real link, NO SNS unsubscribe footer.
# EventBridge (aws.aidevops lifecycle) -> Lambda -> SES SendEmail.
# Gated by var.enable_incident_email.
# ---------------------------------------------------------------------------

# SES identity for sender/recipient (same address = sandbox friendly).
resource "aws_ses_email_identity" "notifier" {
  count = var.enable_incident_email ? 1 : 0
  email = var.incident_notification_email
}

# --- Lambda packaging ---
data "archive_file" "notifier" {
  count       = var.enable_incident_email ? 1 : 0
  type        = "zip"
  source_file = "${path.module}/lambda/incident_notifier.py"
  output_path = "${path.module}/build/incident_notifier.zip"
}

# --- Lambda IAM role ---
data "aws_iam_policy_document" "notifier_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "notifier" {
  count              = var.enable_incident_email ? 1 : 0
  name               = "${var.project_name}-incident-notifier-role"
  assume_role_policy = data.aws_iam_policy_document.notifier_assume.json
}

resource "aws_iam_role_policy_attachment" "notifier_logs" {
  count      = var.enable_incident_email ? 1 : 0
  role       = aws_iam_role.notifier[0].name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

data "aws_iam_policy_document" "notifier_ses" {
  statement {
    sid       = "SendEmail"
    effect    = "Allow"
    actions   = ["ses:SendEmail", "ses:SendRawEmail"]
    resources = ["*"]
  }
  statement {
    sid       = "CreateOpsItem"
    effect    = "Allow"
    actions   = ["ssm:CreateOpsItem"]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "notifier_ses" {
  count  = var.enable_incident_email ? 1 : 0
  name   = "${var.project_name}-notifier-ses"
  role   = aws_iam_role.notifier[0].id
  policy = data.aws_iam_policy_document.notifier_ses.json
}

# --- Lambda function ---
resource "aws_lambda_function" "notifier" {
  count            = var.enable_incident_email ? 1 : 0
  function_name    = "${var.project_name}-incident-notifier"
  role             = aws_iam_role.notifier[0].arn
  handler          = "incident_notifier.handler"
  runtime          = "python3.12"
  timeout          = 15
  filename         = data.archive_file.notifier[0].output_path
  source_code_hash = data.archive_file.notifier[0].output_base64sha256

  environment {
    variables = {
      SENDER    = var.incident_notification_email
      RECIPIENT = var.incident_notification_email
      APP_URL   = var.devops_agent_app_url
    }
  }
}

# --- EventBridge rule: investigation lifecycle events ---
resource "aws_cloudwatch_event_rule" "investigation_done" {
  count       = var.enable_incident_email ? 1 : 0
  name        = "${var.project_name}-investigation-lifecycle"
  description = "DevOps Agent investigation start (Created/In Progress) and end (Completed/Failed/Timed Out)"

  event_pattern = jsonencode({
    source = ["aws.aidevops"]
    "detail-type" = [
      "Investigation Created",
      "Investigation In Progress",
      "Investigation Completed",
      "Investigation Failed",
      "Investigation Timed Out"
    ]
  })
}

# --- EventBridge -> Lambda (no input transformer; the Lambda formats) ---
resource "aws_cloudwatch_event_target" "to_lambda" {
  count = var.enable_incident_email ? 1 : 0
  rule  = aws_cloudwatch_event_rule.investigation_done[0].name
  arn   = aws_lambda_function.notifier[0].arn
}

resource "aws_lambda_permission" "events_invoke" {
  count         = var.enable_incident_email ? 1 : 0
  statement_id  = "AllowEventBridgeInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.notifier[0].function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.investigation_done[0].arn
}
