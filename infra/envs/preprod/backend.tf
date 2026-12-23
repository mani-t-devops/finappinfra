terraform {
  backend "s3" {
    bucket       = "tfstate-<ACCOUNT_ID>-use2"
    key          = "preprod/terraform.tfstate"
    region       = "us-east-2"
    encrypt      = true
    use_lockfile = true
  }
}
