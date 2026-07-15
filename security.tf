# ---------------------------------------------------------------------------
# Security Groups
# ---------------------------------------------------------------------------

# Internal ALB — reachable from within the VPC and from the allowed source IP.
# NOTE: keep the SG-level description unchanged — it is immutable in AWS, so
# editing it forces a destroy/replace of the SG (which fails due to name reuse
# and dependencies). Add/adjust rules only.
resource "aws_security_group" "alb" {
  name        = "${var.project_name}-alb-sg"
  description = "Internal ALB - HTTP from the allowed source IP only"
  vpc_id      = aws_vpc.this.id

  ingress {
    description = "HTTP from the allowed source IP only"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = [var.allowed_alb_cidr]
  }

  ingress {
    description = "HTTP from anywhere inside the VPC (e.g. VPC CloudShell, in-VPC clients)"
    from_port   = 80
    to_port     = 80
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
    Name = "${var.project_name}-alb-sg"
  }
}

# Application instances — HTTP only from the ALB.
resource "aws_security_group" "app" {
  name        = "${var.project_name}-app-sg"
  description = "App instances - HTTP from ALB only"
  vpc_id      = aws_vpc.this.id

  ingress {
    description     = "HTTP from ALB"
    from_port       = 80
    to_port         = 80
    protocol        = "tcp"
    security_groups = [aws_security_group.alb.id]
  }

  egress {
    description = "Allow all egress (reaches RDS, VPC endpoints, S3)"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "${var.project_name}-app-sg"
  }
}

# RDS — MySQL only from the application instances.
resource "aws_security_group" "rds" {
  name        = "${var.project_name}-rds-sg"
  description = "RDS MySQL - 3306 from app instances only"
  vpc_id      = aws_vpc.this.id

  ingress {
    description     = "MySQL from app instances"
    from_port       = 3306
    to_port         = 3306
    protocol        = "tcp"
    security_groups = [aws_security_group.app.id]
  }

  egress {
    description = "Allow all egress"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "${var.project_name}-rds-sg"
  }
}
