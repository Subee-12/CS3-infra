# ---------- End users: Amazon Cognito (cloud identity provider) ----------
# IAM Identity Center is blocked by the school SCP, so employees live in Cognito.

resource "aws_cognito_user_pool" "employees" {
  name = "cs3-employees"

  admin_create_user_config {
    allow_admin_create_user_only = true # no self sign-up: only the lifecycle workflow creates users
  }

  # Personal welcome mail with a clear guide (Lambda builds the text, Cognito sends it)
  lambda_config {
    custom_message = aws_lambda_function.welcome.arn
  }

  username_attributes      = ["email"]
  auto_verified_attributes = ["email"]

  password_policy {
    minimum_length                   = 12
    require_lowercase                = true
    require_uppercase                = true
    require_numbers                  = true
    require_symbols                  = true
    temporary_password_validity_days = 3
  }

  mfa_configuration = "OPTIONAL"
  software_token_mfa_configuration { enabled = true }

  account_recovery_setting {
    recovery_mechanism {
      name     = "verified_email"
      priority = 1
    }
  }

  schema {
    name                = "department"
    attribute_data_type = "String"
    mutable             = true
    string_attribute_constraints {
      min_length = 1
      max_length = 64
    }
  }

  deletion_protection = "ACTIVE"
}

# RBAC for the portal and the workspaces: one group per role
resource "aws_cognito_user_group" "role" {
  for_each = {
    "cs3-hr"         = "HR employees: view and edit employees in the portal, own workspace"
    "cs3-developers" = "Developers: own workspace, no portal"
    "cs3-admins"     = "Portal administrators"
  }
  user_pool_id = aws_cognito_user_pool.employees.id
  name         = each.key
  description  = each.value
}

# Hosted sign-in page used by the ALB (step 5)
resource "aws_cognito_user_pool_domain" "employees" {
  domain       = "cs3-innovatech-${data.aws_caller_identity.current.account_id}"
  user_pool_id = aws_cognito_user_pool.employees.id
}

resource "aws_cognito_user_pool_client" "portal" {
  name                                 = "cs3-hr-portal"
  user_pool_id                         = aws_cognito_user_pool.employees.id
  generate_secret                      = true # required for ALB authentication
  allowed_oauth_flows_user_pool_client = true
  allowed_oauth_flows                  = ["code"]
  allowed_oauth_scopes                 = ["openid", "email", "profile"]
  supported_identity_providers         = ["COGNITO"]
  callback_urls                        = ["https://hr.cs3.internal/oauth2/idpresponse"]
  logout_urls                          = ["https://hr.cs3.internal/"]
  prevent_user_existence_errors        = "ENABLED"
  access_token_validity                = 1 # hours
  id_token_validity                    = 1
  refresh_token_validity               = 8
  token_validity_units {
    access_token  = "hours"
    id_token      = "hours"
    refresh_token = "hours"
  }
}

# ---------- Cloud administrators: IAM groups ----------
resource "aws_iam_group" "admins" {
  name = "cs3-admins"
}

resource "aws_iam_group" "auditors" {
  name = "cs3-auditors"
}

resource "aws_iam_group_policy_attachment" "admins" {
  group      = aws_iam_group.admins.name
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
}

resource "aws_iam_group_policy_attachment" "auditors" {
  group      = aws_iam_group.auditors.name
  policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess"
}

# Zero Trust: admin rights only after MFA sign-in
resource "aws_iam_group_policy" "admins_require_mfa" {
  name  = "require-mfa"
  group = aws_iam_group.admins.name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid    = "DenyAllWithoutMFA"
      Effect = "Deny"
      NotAction = [
        "iam:ChangePassword", "iam:GetUser", "iam:ListMFADevices", "iam:ListVirtualMFADevices",
        "iam:CreateVirtualMFADevice", "iam:EnableMFADevice", "iam:ResyncMFADevice", "sts:GetSessionToken"
      ]
      Resource  = "*"
      Condition = { BoolIfExists = { "aws:MultiFactorAuthPresent" = "false" } }
    }]
  })
}
