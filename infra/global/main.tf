terraform {
  required_version = ">= 1.11"
  required_providers {
    aws = { source = "hashicorp/aws", version = ">= 6.59, < 7.0" }
  }
  backend "s3" {
    bucket       = "tfstate-<ACCOUNT_ID>-use2"
    key          = "global/terraform.tfstate"
    region       = "us-east-2"
    encrypt      = true
    use_lockfile = true
  }
}

provider "aws" {
  region = "us-east-2"
  default_tags { tags = { Project = "finapp", Environment = "global", ManagedBy = "terraform" } }
}

resource "aws_ecr_repository" "repo" {
  for_each             = toset(["finance-api", "finance-web"])
  name                 = "finapp/${each.key}"
  image_tag_mutability = "IMMUTABLE"
  image_scanning_configuration { scan_on_push = true }
}

resource "aws_ecr_lifecycle_policy" "keep30" {
  for_each   = aws_ecr_repository.repo
  repository = each.value.name
  policy = jsonencode({ rules = [{
    rulePriority = 1, description = "keep the last 30 images",
    selection    = { tagStatus = "any", countType = "imageCountMoreThan", countNumber = 30 },
    action       = { type = "expire" }
  }] })
}
