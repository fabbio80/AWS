# ---------------------------------------------------------------------------
# VPC Endpoints — provide AWS service access without an Internet/NAT Gateway
# ---------------------------------------------------------------------------

# Security group for interface endpoints: allow HTTPS from within the VPC.
resource "aws_security_group" "endpoints" {
  name        = "${var.project_name}-vpce-sg"
  description = "Allow HTTPS from the VPC to interface endpoints"
  vpc_id      = aws_vpc.this.id

  ingress {
    description = "HTTPS from VPC"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = [var.vpc_cidr]
  }

  egress {
    description = "Allow all egress"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "${var.project_name}-vpce-sg"
  }
}

# Gateway endpoint for S3 (free). Enables dnf/yum against the Amazon Linux
# package repositories (hosted in regional S3) with no internet access.
resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.this.id
  service_name      = "com.amazonaws.${var.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.private.id]

  tags = {
    Name = "${var.project_name}-s3-gw"
  }
}

# Interface endpoints required for SSM Session Manager + Secrets Manager.
locals {
  interface_endpoints = [
    "ssm",         # SSM Session Manager control channel
    "ssmmessages", # Session Manager data channel
    "ec2messages", # SSM agent <-> service messaging
    "secretsmanager",
    "logs", # CloudWatch Logs - required for the CloudWatch Agent to ship logs
  ]
}

resource "aws_vpc_endpoint" "interface" {
  for_each = toset(local.interface_endpoints)

  vpc_id            = aws_vpc.this.id
  service_name      = "com.amazonaws.${var.region}.${each.value}"
  vpc_endpoint_type = "Interface"
  # Two-AZ ENIs (matches the currently deployed state).
  subnet_ids          = aws_subnet.app[*].id
  security_group_ids  = [aws_security_group.endpoints.id]
  private_dns_enabled = true

  tags = {
    Name = "${var.project_name}-${each.value}"
  }
}
