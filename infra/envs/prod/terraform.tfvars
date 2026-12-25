# infra/envs/prod/terraform.tfvars
env                    = "prod"
cidr                   = "10.30.0.0/16"
kubernetes_version     = "1.35"
node_instance_type     = "t3.small"
node_capacity_type     = "ON_DEMAND"
node_min               = 2
node_desired           = 2
node_max               = 3
db_instance_class      = "db.t4g.micro"
db_deletion_protection = true # deleting prod's database needs a reviewed PR first
db_backup_days         = 7
api_allowed_cidrs      = ["18.225.48.78/32", "223.178.85.13/32"]
admin_role_arn         = "arn:aws:iam::371818807296:user/your-name"
