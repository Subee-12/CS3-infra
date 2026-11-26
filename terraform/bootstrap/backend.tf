# Reuses the CS2 state bucket, separate key per CS3 stack
terraform {
  backend "s3" {
    bucket       = "cs2-tfstate-519956515893"
    key          = "cs3/bootstrap/terraform.tfstate"
    region       = "eu-central-1"
    encrypt      = true
    use_lockfile = true
  }
}
