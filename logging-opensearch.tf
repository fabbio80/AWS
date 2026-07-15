data "aws_caller_identity" "current" {}

# ---------------------------------------------------------------------------
# CloudWatch Log Group for application (httpd) logs
# ---------------------------------------------------------------------------
resource "aws_cloudwatch_log_group" "app" {
  name              = "/private-app/httpd"
  retention_in_days = var.log_retention_days
}

# ---------------------------------------------------------------------------
# OpenSearch — VPC domain, private, encrypted
# ---------------------------------------------------------------------------
resource "aws_security_group" "opensearch" {
  name        = "${var.project_name}-opensearch-sg"
  description = "OpenSearch - HTTPS from app instances and Firehose ENIs"
  vpc_id      = aws_vpc.this.id

  ingress {
    description = "HTTPS from within the VPC (app + firehose ENIs)"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = [var.vpc_cidr]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "${var.project_name}-opensearch-sg"
  }
}

resource "aws_opensearch_domain" "logs" {
  domain_name    = "${var.project_name}-logs"
  engine_version = var.opensearch_engine_version

  cluster_config {
    instance_type          = var.opensearch_instance_type
    instance_count         = var.opensearch_instance_count
    zone_awareness_enabled = false
  }

  ebs_options {
    ebs_enabled = true
    volume_type = "gp3"
    volume_size = var.opensearch_volume_size
  }

  # Single-AZ VPC domain -> one subnet.
  vpc_options {
    subnet_ids         = [aws_subnet.data[0].id]
    security_group_ids = [aws_security_group.opensearch.id]
  }

  encrypt_at_rest {
    enabled = true
  }

  node_to_node_encryption {
    enabled = true
  }

  domain_endpoint_options {
    enforce_https       = true
    tls_security_policy = "Policy-Min-TLS-1-2-2019-07"
  }

  # VPC + SG gate access; permissive resource policy for the demo.
  access_policies = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { AWS = "*" }
      Action    = "es:ESHttp*"
      Resource  = "arn:aws:es:${var.region}:${data.aws_caller_identity.current.account_id}:domain/${var.project_name}-logs/*"
    }]
  })

  tags = {
    Name = "${var.project_name}-logs"
  }
}

# ---------------------------------------------------------------------------
# S3 bucket for Firehose backup (required by Firehose)
# ---------------------------------------------------------------------------
resource "aws_s3_bucket" "firehose_backup" {
  bucket        = "${var.project_name}-firehose-backup-${data.aws_caller_identity.current.account_id}"
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "firehose_backup" {
  bucket                  = aws_s3_bucket.firehose_backup.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# ---------------------------------------------------------------------------
# Firehose delivery role (OpenSearch VPC delivery + S3 backup + ENIs)
# ---------------------------------------------------------------------------
data "aws_iam_policy_document" "firehose_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["firehose.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "firehose" {
  name               = "${var.project_name}-firehose-role"
  assume_role_policy = data.aws_iam_policy_document.firehose_assume.json
}

data "aws_iam_policy_document" "firehose" {
  statement {
    sid    = "S3Backup"
    effect = "Allow"
    actions = [
      "s3:AbortMultipartUpload", "s3:GetBucketLocation", "s3:GetObject",
      "s3:ListBucket", "s3:ListBucketMultipartUploads", "s3:PutObject"
    ]
    resources = [
      aws_s3_bucket.firehose_backup.arn,
      "${aws_s3_bucket.firehose_backup.arn}/*"
    ]
  }

  statement {
    sid    = "OpenSearch"
    effect = "Allow"
    actions = [
      "es:DescribeElasticsearchDomain", "es:DescribeElasticsearchDomains",
      "es:DescribeElasticsearchDomainConfig", "es:DescribeDomain", "es:DescribeDomains",
      "es:DescribeDomainConfig", "es:ESHttpGet", "es:ESHttpPost", "es:ESHttpPut"
    ]
    resources = [
      aws_opensearch_domain.logs.arn,
      "${aws_opensearch_domain.logs.arn}/*"
    ]
  }

  statement {
    sid    = "VpcEni"
    effect = "Allow"
    actions = [
      "ec2:DescribeVpcs", "ec2:DescribeVpcAttribute", "ec2:DescribeSubnets",
      "ec2:DescribeSecurityGroups", "ec2:DescribeNetworkInterfaces",
      "ec2:CreateNetworkInterface", "ec2:CreateNetworkInterfacePermission",
      "ec2:DeleteNetworkInterface"
    ]
    resources = ["*"]
  }

  statement {
    sid       = "Logs"
    effect    = "Allow"
    actions   = ["logs:PutLogEvents"]
    resources = ["*"]
  }

  statement {
    sid    = "InvokeTransform"
    effect = "Allow"
    actions = [
      "lambda:InvokeFunction",
      "lambda:GetFunctionConfiguration",
    ]
    resources = [
      aws_lambda_function.firehose_transform.arn,
      "${aws_lambda_function.firehose_transform.arn}:*",
    ]
  }
}

resource "aws_iam_role_policy" "firehose" {
  name   = "${var.project_name}-firehose-policy"
  role   = aws_iam_role.firehose.id
  policy = data.aws_iam_policy_document.firehose.json
}

# ---------------------------------------------------------------------------
# Firehose transform Lambda: decompress CloudWatch Logs records -> JSON for
# OpenSearch (native decompression isn't supported for the OpenSearch dest).
# ---------------------------------------------------------------------------
data "archive_file" "firehose_transform" {
  type        = "zip"
  source_file = "${path.module}/lambda/firehose_cwl_transform.py"
  output_path = "${path.module}/build/firehose_cwl_transform.zip"
}

data "aws_iam_policy_document" "firehose_transform_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "firehose_transform" {
  name               = "${var.project_name}-firehose-transform-role"
  assume_role_policy = data.aws_iam_policy_document.firehose_transform_assume.json
}

resource "aws_iam_role_policy_attachment" "firehose_transform_logs" {
  role       = aws_iam_role.firehose_transform.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_lambda_function" "firehose_transform" {
  function_name    = "${var.project_name}-firehose-cwl-transform"
  role             = aws_iam_role.firehose_transform.arn
  handler          = "firehose_cwl_transform.handler"
  runtime          = "python3.12"
  timeout          = 60
  filename         = data.archive_file.firehose_transform.output_path
  source_code_hash = data.archive_file.firehose_transform.output_base64sha256
}

# ---------------------------------------------------------------------------
# Firehose error logging (so delivery failures to OpenSearch are visible).
# Firehose does NOT create these; the log group + streams must pre-exist.
# ---------------------------------------------------------------------------
resource "aws_cloudwatch_log_group" "firehose" {
  name              = "/aws/kinesisfirehose/${var.project_name}-logs-to-opensearch"
  retention_in_days = var.log_retention_days
}

resource "aws_cloudwatch_log_stream" "firehose_opensearch" {
  name           = "OpenSearchDelivery"
  log_group_name = aws_cloudwatch_log_group.firehose.name
}

resource "aws_cloudwatch_log_stream" "firehose_s3backup" {
  name           = "S3Backup"
  log_group_name = aws_cloudwatch_log_group.firehose.name
}

# ---------------------------------------------------------------------------
# Firehose delivery stream: -> OpenSearch (VPC), S3 backup for failures
# ---------------------------------------------------------------------------
resource "aws_kinesis_firehose_delivery_stream" "to_opensearch" {
  name        = "${var.project_name}-logs-to-opensearch"
  destination = "opensearch"

  opensearch_configuration {
    domain_arn = aws_opensearch_domain.logs.arn
    role_arn   = aws_iam_role.firehose.arn
    index_name = var.opensearch_index_name

    s3_backup_mode = "FailedDocumentsOnly"

    cloudwatch_logging_options {
      enabled         = true
      log_group_name  = aws_cloudwatch_log_group.firehose.name
      log_stream_name = aws_cloudwatch_log_stream.firehose_opensearch.name
    }

    # Native "Decompression" is NOT supported for the OpenSearch destination,
    # so a Lambda transform decompresses the gzipped CloudWatch Logs records
    # and emits valid JSON that OpenSearch can index.
    processing_configuration {
      enabled = true
      processors {
        type = "Lambda"
        parameters {
          parameter_name  = "LambdaArn"
          parameter_value = "${aws_lambda_function.firehose_transform.arn}:$LATEST"
        }
      }
    }

    vpc_config {
      subnet_ids         = [aws_subnet.data[0].id]
      security_group_ids = [aws_security_group.opensearch.id]
      role_arn           = aws_iam_role.firehose.arn
    }

    s3_configuration {
      role_arn   = aws_iam_role.firehose.arn
      bucket_arn = aws_s3_bucket.firehose_backup.arn

      cloudwatch_logging_options {
        enabled         = true
        log_group_name  = aws_cloudwatch_log_group.firehose.name
        log_stream_name = aws_cloudwatch_log_stream.firehose_s3backup.name
      }
    }
  }
}

# ---------------------------------------------------------------------------
# CloudWatch Logs subscription filter -> Firehose
# ---------------------------------------------------------------------------
data "aws_iam_policy_document" "cwl_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["logs.${var.region}.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "cwl_to_firehose" {
  name               = "${var.project_name}-cwl-to-firehose"
  assume_role_policy = data.aws_iam_policy_document.cwl_assume.json
}

data "aws_iam_policy_document" "cwl_to_firehose" {
  statement {
    effect    = "Allow"
    actions   = ["firehose:PutRecord", "firehose:PutRecordBatch"]
    resources = [aws_kinesis_firehose_delivery_stream.to_opensearch.arn]
  }
}

resource "aws_iam_role_policy" "cwl_to_firehose" {
  name   = "${var.project_name}-cwl-to-firehose"
  role   = aws_iam_role.cwl_to_firehose.id
  policy = data.aws_iam_policy_document.cwl_to_firehose.json
}

resource "aws_cloudwatch_log_subscription_filter" "to_firehose" {
  name            = "${var.project_name}-to-firehose"
  log_group_name  = aws_cloudwatch_log_group.app.name
  filter_pattern  = ""
  destination_arn = aws_kinesis_firehose_delivery_stream.to_opensearch.arn
  role_arn        = aws_iam_role.cwl_to_firehose.arn
}

# ---------------------------------------------------------------------------
# CloudWatch Agent config (SSM param). Name prefixed "AmazonCloudWatch-" so the
# managed CloudWatchAgentServerPolicy grants ssm:GetParameter on it.
# ---------------------------------------------------------------------------
resource "aws_ssm_parameter" "cwagent" {
  name = "AmazonCloudWatch-${var.project_name}-cwagent"
  type = "String"
  value = jsonencode({
    agent = { run_as_user = "root" }
    logs = {
      logs_collected = {
        files = {
          collect_list = [
            {
              file_path       = "/var/log/httpd/access_log"
              log_group_name  = aws_cloudwatch_log_group.app.name
              log_stream_name = "{instance_id}/access"
            },
            {
              file_path       = "/var/log/httpd/error_log"
              log_group_name  = aws_cloudwatch_log_group.app.name
              log_stream_name = "{instance_id}/error"
            }
          ]
        }
      }
    }
  })
}
