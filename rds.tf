# ---------------------------------------------------------------------------
# DB credentials — generated and stored in Secrets Manager
# ---------------------------------------------------------------------------
resource "random_password" "db" {
  length  = 20
  special = false # avoid MySQL-unfriendly characters
}

resource "aws_secretsmanager_secret" "db" {
  name        = "${var.project_name}-rds-credentials"
  description = "Master credentials for the ${var.project_name} RDS MySQL instance"
}

resource "aws_secretsmanager_secret_version" "db" {
  secret_id = aws_secretsmanager_secret.db.id
  secret_string = jsonencode({
    username = var.db_username
    password = random_password.db.result
    engine   = "mysql"
    dbname   = var.db_name
    host     = aws_db_instance.primary.address
    port     = 3306
  })
}

# ---------------------------------------------------------------------------
# Subnet group over the private data subnets
# ---------------------------------------------------------------------------
resource "aws_db_subnet_group" "this" {
  name       = "${var.project_name}-db-subnets"
  subnet_ids = aws_subnet.data[*].id

  tags = {
    Name = "${var.project_name}-db-subnets"
  }
}

# ---------------------------------------------------------------------------
# Primary MySQL instance — private, encrypted, backups enabled
# ---------------------------------------------------------------------------
resource "aws_db_instance" "primary" {
  identifier     = "${var.project_name}-mysql-primary"
  engine         = "mysql"
  engine_version = var.db_engine_version
  instance_class = var.db_instance_class

  allocated_storage = var.db_allocated_storage
  storage_type      = "gp3"
  storage_encrypted = true

  db_name  = var.db_name
  username = var.db_username
  password = random_password.db.result

  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [aws_security_group.rds.id]
  publicly_accessible    = false
  multi_az               = false

  # backup_retention_period must be > 0 to create a read replica
  backup_retention_period = var.db_backup_retention_days

  skip_final_snapshot = true # demo setting; enable a final snapshot for prod
  apply_immediately   = true

  tags = {
    Name = "${var.project_name}-mysql-primary"
  }

  lifecycle {
    prevent_destroy = true # guard against accidental destroy/replace
  }
}

# ---------------------------------------------------------------------------
# Read Replica — same region, private
# ---------------------------------------------------------------------------
resource "aws_db_instance" "replica" {
  identifier          = "${var.project_name}-mysql-replica"
  replicate_source_db = aws_db_instance.primary.identifier
  instance_class      = var.db_instance_class

  # Inherited from the encrypted source. Set explicitly so Terraform does not
  # read it as "true -> null" and force a replacement on subsequent plans.
  storage_encrypted = true

  vpc_security_group_ids = [aws_security_group.rds.id]
  publicly_accessible    = false
  skip_final_snapshot    = true

  tags = {
    Name = "${var.project_name}-mysql-replica"
  }

  lifecycle {
    prevent_destroy = true # guard against accidental destroy/replace
  }
}
