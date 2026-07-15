# ---------------------------------------------------------------------------
# AWS DevOps Agent space, co-located in eu-west-1 with the infrastructure.
# Faithful to the official sample: aws-samples/sample-aws-devops-agent-terraform.
# Gated by var.enable_local_agent_space (needs the awscc provider).
# ---------------------------------------------------------------------------

data "aws_region" "current" {}

resource "random_id" "agent_suffix" {
  count       = var.enable_local_agent_space ? 1 : 0
  byte_length = 4
}

# --- Agent Space role (assumed by the DevOps Agent service to monitor) ---
data "aws_iam_policy_document" "agentspace_trust" {
  count = var.enable_local_agent_space ? 1 : 0
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["aidevops.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:aws:aidevops:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:agentspace/*"]
    }
  }
}

resource "aws_iam_role" "agentspace" {
  count              = var.enable_local_agent_space ? 1 : 0
  name               = "DevOpsAgentRole-AgentSpace-${random_id.agent_suffix[0].hex}"
  assume_role_policy = data.aws_iam_policy_document.agentspace_trust[0].json
}

resource "aws_iam_role_policy_attachment" "agentspace_access" {
  count      = var.enable_local_agent_space ? 1 : 0
  role       = aws_iam_role.agentspace[0].name
  policy_arn = "arn:aws:iam::aws:policy/AIDevOpsAgentAccessPolicy"
}

data "aws_iam_policy_document" "agentspace_inline" {
  count = var.enable_local_agent_space ? 1 : 0
  statement {
    sid       = "AllowCreateServiceLinkedRoles"
    effect    = "Allow"
    actions   = ["iam:CreateServiceLinkedRole"]
    resources = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/aws-service-role/resource-explorer-2.amazonaws.com/AWSServiceRoleForResourceExplorer"]
  }
}

resource "aws_iam_role_policy" "agentspace_inline" {
  count  = var.enable_local_agent_space ? 1 : 0
  name   = "AllowCreateServiceLinkedRoles"
  role   = aws_iam_role.agentspace[0].id
  policy = data.aws_iam_policy_document.agentspace_inline[0].json
}

# --- Operator App role ---
data "aws_iam_policy_document" "operator_trust" {
  count = var.enable_local_agent_space ? 1 : 0
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["aidevops.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:aws:aidevops:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:agentspace/*"]
    }
  }
}

resource "aws_iam_role" "operator" {
  count              = var.enable_local_agent_space ? 1 : 0
  name               = "DevOpsAgentRole-WebappAdmin-${random_id.agent_suffix[0].hex}"
  assume_role_policy = data.aws_iam_policy_document.operator_trust[0].json
}

resource "aws_iam_role_policy_attachment" "operator_access" {
  count      = var.enable_local_agent_space ? 1 : 0
  role       = aws_iam_role.operator[0].name
  policy_arn = "arn:aws:iam::aws:policy/AIDevOpsOperatorAppAccessPolicy"
}

# --- Wait for IAM propagation before creating the agent space ---
resource "time_sleep" "wait_for_iam" {
  count           = var.enable_local_agent_space ? 1 : 0
  create_duration = "30s"
  depends_on = [
    aws_iam_role.agentspace,
    aws_iam_role_policy_attachment.agentspace_access,
    aws_iam_role_policy.agentspace_inline,
    aws_iam_role.operator,
    aws_iam_role_policy_attachment.operator_access,
  ]
}

# --- Agent space (with operator app) ---
resource "awscc_devopsagent_agent_space" "eu" {
  count       = var.enable_local_agent_space ? 1 : 0
  name        = var.agent_space_name
  description = var.agent_space_description

  operator_app = {
    iam = {
      operator_app_role_arn = aws_iam_role.operator[0].arn
    }
  }

  depends_on = [time_sleep.wait_for_iam]
}

# --- Associate this account (122610479311) as a monitored account ---
resource "awscc_devopsagent_association" "primary" {
  count          = var.enable_local_agent_space ? 1 : 0
  agent_space_id = awscc_devopsagent_agent_space.eu[0].id
  service_id     = "aws"

  configuration = {
    aws = {
      assumable_role_arn = aws_iam_role.agentspace[0].arn
      account_id         = data.aws_caller_identity.current.account_id
      account_type       = "monitor"
      resources          = []
    }
  }

  depends_on = [awscc_devopsagent_agent_space.eu]
}
