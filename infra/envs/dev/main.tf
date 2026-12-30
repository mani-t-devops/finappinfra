terraform {
  required_version = ">= 1.11"
  required_providers {
    aws    = { source = "hashicorp/aws", version = ">= 6.59, < 7.0" }
    random = { source = "hashicorp/random", version = "~> 3.6" }
  }
}

variable "env" { type = string }
variable "cidr" { type = string }
variable "kubernetes_version" { type = string }
variable "node_instance_type" { type = string }
variable "node_capacity_type" { type = string }
variable "node_min" { type = number }
variable "node_desired" { type = number }
variable "node_max" { type = number }
variable "db_instance_class" { type = string }
variable "db_deletion_protection" { type = bool }
variable "db_backup_days" { type = number }
variable "api_allowed_cidrs" { type = list(string) }
variable "admin_role_arn" { type = string }

provider "aws" {
  region = "us-east-2"
  default_tags {
    tags = { Project = "finapp", Environment = var.env, ManagedBy = "terraform" }
  }
}

locals { name = "finapp-${var.env}" }

module "network" {
  source = "../../modules/network"
  name   = local.name
  cidr   = var.cidr
}

module "eks" {
  source             = "../../modules/eks"
  name               = local.name
  vpc_id             = module.network.vpc_id
  subnet_ids         = module.network.private_subnets
  kubernetes_version = var.kubernetes_version
  instance_type      = var.node_instance_type
  capacity_type      = var.node_capacity_type
  min_size           = var.node_min
  desired_size       = var.node_desired
  max_size           = var.node_max
  api_allowed_cidrs  = var.api_allowed_cidrs
  admin_role_arn     = var.admin_role_arn
}

module "data" {
  source                 = "../../modules/data"
  name                   = local.name
  vpc_id                 = module.network.vpc_id
  db_subnet_group_name   = module.network.db_subnet_group_name
  node_security_group_id = module.eks.node_security_group_id
  oidc_provider_arn      = module.eks.oidc_provider_arn
  oidc_provider          = module.eks.oidc_provider
  instance_class         = var.db_instance_class
  deletion_protection    = var.db_deletion_protection
  backup_retention_days  = var.db_backup_days
}

# Prometheus + Grafana on a free tier eligible EC2 server
module "monitoring" {
  source                    = "../../modules/monitoring"
  name                      = local.name
  vpc_id                    = module.network.vpc_id
  subnet_id                 = module.network.public_subnets[0]
  allowed_cidrs             = var.api_allowed_cidrs
  cluster_name              = module.eks.cluster_name
  cluster_endpoint          = module.eks.cluster_endpoint
  cluster_ca                = module.eks.cluster_ca
  cluster_security_group_id = module.eks.cluster_security_group_id
  node_security_group_id    = module.eks.node_security_group_id
}

output "cluster_name" { value = module.eks.cluster_name }
output "vpc_id" { value = module.network.vpc_id }
output "lbc_role_arn" { value = module.eks.lbc_role_arn }
output "db_host" { value = module.data.db_host }
output "master_secret_arn" { value = module.data.master_secret_arn }
output "app_secret_arn" { value = module.data.app_secret_arn }
output "jwt_secret_arn" { value = module.data.jwt_secret_arn }
output "api_role_arn" { value = module.data.api_role_arn }
output "migrator_role_arn" { value = module.data.migrator_role_arn }
output "grafana_url" { value = module.monitoring.grafana_url }
output "monitoring_instance_id" { value = module.monitoring.instance_id }
output "monitoring_private_ip" { value = module.monitoring.private_ip }
output "grafana_password_parameter" { value = module.monitoring.password_parameter }
