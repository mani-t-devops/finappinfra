variable "name" { type = string }
variable "cidr" { type = string }

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 6.0"

  name = var.name
  cidr = var.cidr
  azs  = ["us-east-2a", "us-east-2b"]

  public_subnets   = [cidrsubnet(var.cidr, 8, 0), cidrsubnet(var.cidr, 8, 1)]   # ALB, NAT
  private_subnets  = [cidrsubnet(var.cidr, 8, 10), cidrsubnet(var.cidr, 8, 11)] # EKS nodes and pods
  database_subnets = [cidrsubnet(var.cidr, 8, 20), cidrsubnet(var.cidr, 8, 21)] # RDS, no internet route

  enable_nat_gateway           = true
  single_nat_gateway           = true # one NAT per environment keeps cost down
  enable_dns_hostnames         = true
  create_database_subnet_group = true

  public_subnet_tags  = { "kubernetes.io/role/elb" = 1 }
  private_subnet_tags = { "kubernetes.io/role/internal-elb" = 1 }
}

output "vpc_id" { value = module.vpc.vpc_id }
output "private_subnets" { value = module.vpc.private_subnets }
output "db_subnet_group_name" { value = module.vpc.database_subnet_group_name }
output "public_subnets" { value = module.vpc.public_subnets }
