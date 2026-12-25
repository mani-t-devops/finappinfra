# infra/envs/preprod/terraform.tfvars
env                    = "preprod"
cidr                   = "10.20.0.0/16"
kubernetes_version     = "1.35"
node_instance_type     = "t3.small"
node_capacity_type     = "ON_DEMAND"
node_min               = 2
node_desired           = 2
node_max               = 3
db_instance_class      = "db.t4g.micro"
db_deletion_protection = false
db_backup_days         = 1
api_allowed_cidrs      = ["18.225.48.78/32", "223.178.85.13/32"]
admin_role_arn         = "arn:aws:iam::371818807296:user/your-name"
