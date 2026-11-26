# One-time bootstrap (applied by hand): lets GitHub Actions log in to AWS without stored keys.
# Two roles = least privilege per trigger:
#   cs3-github-plan   pull requests -> read-only (can plan, cannot change anything)
#   cs3-github-deploy main branch   -> may apply

data "aws_caller_identity" "current" {}

# The GitHub OIDC provider already exists (created in CS2) -> reuse it
data "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"
}

locals {
  repo  = "repo:Subee-12@232369347/CS3-infra@1473572229" # GitHub sub incl. immutable owner/repo IDs
  state = "arn:aws:s3:::cs2-tfstate-${data.aws_caller_identity.current.account_id}"
}

data "aws_iam_policy_document" "trust" {
  for_each = { plan = "${local.repo}:pull_request", deploy = "${local.repo}:ref:refs/heads/main" }
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [data.aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals" # exact match: only this repo + this trigger
      variable = "token.actions.githubusercontent.com:sub"
      values   = [each.value]
    }
  }
}

resource "aws_iam_role" "github" {
  for_each             = data.aws_iam_policy_document.trust
  name                 = "cs3-github-${each.key}"
  assume_role_policy   = each.value.json
  max_session_duration = 3600
}

# Plan role: read everything, write only the Terraform lock files of CS3
resource "aws_iam_role_policy_attachment" "plan_readonly" {
  role       = aws_iam_role.github["plan"].name
  policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess"
}

resource "aws_iam_role_policy" "plan_state_lock" {
  name = "terraform-state-lock"
  role = aws_iam_role.github["plan"].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["s3:PutObject", "s3:DeleteObject"]
      Resource = "${local.state}/cs3/*.tflock"
    }]
  })
}

# Deploy role: creates IAM roles, networks, ECS, ... -> broad rights, but only from main
resource "aws_iam_role_policy_attachment" "deploy_admin" {
  role       = aws_iam_role.github["deploy"].name
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
}
