# Runtime stack: may be destroyed when idle; data (DynamoDB) lives in base
data "terraform_remote_state" "base" {
  backend = "s3"
  config = {
    bucket = "cs2-tfstate-519956515893"
    key    = "cs3/base/terraform.tfstate"
    region = "eu-central-1"
  }
}

data "aws_caller_identity" "current" {}

data "aws_ssm_parameter" "image_tag" {
  name = "/cs3/image-tag"
}

locals {
  image_tag   = var.image_tag != "" ? var.image_tag : data.aws_ssm_parameter.image_tag.insecure_value
  base        = data.terraform_remote_state.base.outputs
  app_subnets = [local.base.subnet_ids["eks-a"], local.base.subnet_ids["eks-b"]] # cs3-app-a / -b
}
