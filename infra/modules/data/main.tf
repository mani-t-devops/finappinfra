variable "name"                   { type = string }
variable "vpc_id"                 { type = string }
variable "db_subnet_group_name"   { type = string }
variable "node_security_group_id" { type = string }
variable "oidc_provider_arn"      { type = string }
variable "oidc_provider"          { type = string }
variable "instance_class"         { type = string }
variable "deletion_protection"    { type = bool }
variable "backup_retention_days"  { type = number }

resource "aws_security_group" "rds" {
  name   = "${var.name}-rds"
  vpc_id = var.vpc_id
  ingress {
    description     = "PostgreSQL from this environment's EKS nodes only"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [var.node_security_group_id]
  }
}

resource "aws_db_parameter_group" "pg" {
  name   = "${var.name}-pg17"
  family = "postgres17"
  parameter {
    name  = "rds.force_ssl"
    value = "1"
  }
}

resource "aws_db_instance" "db" {
  identifier                  = "${var.name}-db"
  engine                      = "postgres"
  engine_version              = "17"
  instance_class              = var.instance_class
  allocated_storage           = 20
  storage_type                = "gp3"
  storage_encrypted           = true
  db_name                     = "finapp"
  username                    = "finapp_admin"
  manage_master_user_password = true    # RDS keeps the admin password in Secrets Manager
  db_subnet_group_name        = var.db_subnet_group_name
  vpc_security_group_ids      = [aws_security_group.rds.id]
  parameter_group_name        = aws_db_parameter_group.pg.name
  publicly_accessible         = false
  multi_az                    = false   # production would use true (doubles the cost)
  backup_retention_period     = var.backup_retention_days
  deletion_protection         = var.deletion_protection
  skip_final_snapshot         = true
}

resource "random_password" "app_db" {
  length  = 32
  special = false
}

resource "random_password" "jwt" {
  length  = 64
  special = false
}

resource "aws_secretsmanager_secret" "app_db" {
  name                    = "${var.name}/app-db"
  recovery_window_in_days = 0   # allows immediate re-creation after a teardown
}

resource "aws_secretsmanager_secret_version" "app_db" {
  secret_id     = aws_secretsmanager_secret.app_db.id
  secret_string = jsonencode({ username = "finapp_app", password = random_password.app_db.result })
}

resource "aws_secretsmanager_secret" "jwt" {
  name                    = "${var.name}/jwt-key"
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "jwt" {
  secret_id     = aws_secretsmanager_secret.jwt.id
  secret_string = random_password.jwt.result
}

# IRSA trust, one per service account in namespace finapp
locals {
  service_accounts = { api = "finance-api", migrator = "finance-migrator" }
}

data "aws_iam_policy_document" "irsa" {
  for_each = local.service_accounts
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [var.oidc_provider_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${var.oidc_provider}:sub"
      values   = ["system:serviceaccount:finapp:${each.value}"]
    }
    condition {
      test     = "StringEquals"
      variable = "${var.oidc_provider}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "api" {
  name               = "${var.name}-api"
  assume_role_policy = data.aws_iam_policy_document.irsa["api"].json
}

resource "aws_iam_role_policy" "api" {
  role = aws_iam_role.api.id
  policy = jsonencode({ Version = "2012-10-17", Statement = [{
    Effect   = "Allow", Action = "secretsmanager:GetSecretValue",
    Resource = [aws_secretsmanager_secret.app_db.arn, aws_secretsmanager_secret.jwt.arn]
  }] })
}

resource "aws_iam_role" "migrator" {
  name               = "${var.name}-migrator"
  assume_role_policy = data.aws_iam_policy_document.irsa["migrator"].json
}

resource "aws_iam_role_policy" "migrator" {
  role = aws_iam_role.migrator.id
  policy = jsonencode({ Version = "2012-10-17", Statement = [{
    Effect   = "Allow", Action = "secretsmanager:GetSecretValue",
    Resource = [aws_db_instance.db.master_user_secret[0].secret_arn, aws_secretsmanager_secret.app_db.arn]
  }] })
}

output "db_host"           { value = aws_db_instance.db.address }
output "master_secret_arn" { value = aws_db_instance.db.master_user_secret[0].secret_arn }
output "app_secret_arn"    { value = aws_secretsmanager_secret.app_db.arn }
output "jwt_secret_arn"    { value = aws_secretsmanager_secret.jwt.arn }
output "api_role_arn"      { value = aws_iam_role.api.arn }
output "migrator_role_arn" { value = aws_iam_role.migrator.arn }
