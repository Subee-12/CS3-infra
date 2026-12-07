# ---------- Employee lifecycle: Step Functions (onboarding + offboarding) ----------
locals {
  asl_vars = {
    user_pool_id    = aws_cognito_user_pool.employees.id
    lt_hr           = aws_launch_template.ws["HR"].name
    lt_dev          = aws_launch_template.ws["Developer"].name
    ws_subnet       = aws_subnet.this["ws-a"].id
    sg_quarantine   = aws_security_group.ws_quarantine.id
    sg_ws           = aws_security_group.ws.id
    table           = aws_dynamodb_table.employees.name
    topic           = aws_sns_topic.alerts.arn
    association_ids = jsonencode([for a in aws_ssm_association.ws : a.association_id])
  }
  acct = data.aws_caller_identity.current.account_id
}

resource "aws_cloudwatch_log_group" "lifecycle" {
  name              = "/cs3/lifecycle"
  retention_in_days = 30
}

resource "aws_iam_role" "lifecycle" {
  name = "cs3-lifecycle"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "states.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = local.acct } }
    }]
  })
}

# Least privilege: only the actions the two workflows call, scoped to CS3 resources
resource "aws_iam_role_policy" "lifecycle" {
  name = "cs3-lifecycle"
  role = aws_iam_role.lifecycle.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "Cognito"
        Effect   = "Allow"
        Action   = ["cognito-idp:AdminCreateUser", "cognito-idp:AdminAddUserToGroup", "cognito-idp:AdminDisableUser", "cognito-idp:AdminDeleteUser"]
        Resource = aws_cognito_user_pool.employees.arn
      },
      {
        Sid    = "StartWorkspace"
        Effect = "Allow"
        Action = "ec2:RunInstances"
        Resource = [
          "arn:aws:ec2:eu-central-1:${local.acct}:instance/*",
          "arn:aws:ec2:eu-central-1:${local.acct}:volume/*",
          "arn:aws:ec2:eu-central-1:${local.acct}:network-interface/*",
          aws_subnet.this["ws-a"].arn,
          aws_security_group.ws_quarantine.arn,
          aws_launch_template.ws["HR"].arn,
          aws_launch_template.ws["Developer"].arn,
          "arn:aws:ec2:eu-central-1::image/*"
        ]
      },
      {
        Sid       = "TagOnLaunch"
        Effect    = "Allow"
        Action    = "ec2:CreateTags"
        Resource  = "*"
        Condition = { StringEquals = { "ec2:CreateAction" = "RunInstances" } }
      },
      {
        Sid       = "PassWorkspaceRole"
        Effect    = "Allow"
        Action    = "iam:PassRole"
        Resource  = aws_iam_role.ws.arn
        Condition = { StringEquals = { "iam:PassedToService" = "ec2.amazonaws.com" } }
      },
      {
        Sid       = "ManageOnlyWorkspaces"
        Effect    = "Allow"
        Action    = ["ec2:ModifyInstanceAttribute", "ec2:TerminateInstances"]
        Resource  = "*"
        Condition = { StringEquals = { "aws:ResourceTag/cs3-workspace" = "true" } }
      },
      {
        Sid      = "SwitchToWorkspaceSG"
        Effect   = "Allow"
        Action   = "ec2:ModifyInstanceAttribute"
        Resource = [aws_security_group.ws.arn, "arn:aws:ec2:eu-central-1:${local.acct}:network-interface/*"]
      },
      {
        Sid      = "Read"
        Effect   = "Allow"
        Action   = ["ec2:DescribeInstances", "ssm:DescribeInstanceAssociationsStatus"]
        Resource = "*"
      },
      {
        Sid      = "FirstPassword"
        Effect   = "Allow"
        Action   = "ssm:DeleteParameter"
        Resource = "arn:aws:ssm:eu-central-1:${local.acct}:parameter/cs3/ws/*"
      },
      {
        Sid      = "RerunPlaybooks"
        Effect   = "Allow"
        Action   = "ssm:StartAssociationsOnce"
        Resource = [for a in aws_ssm_association.ws : a.arn]
      },
      { Sid = "Table", Effect = "Allow", Action = "dynamodb:UpdateItem", Resource = aws_dynamodb_table.employees.arn },
      { Sid = "Alert", Effect = "Allow", Action = "sns:Publish", Resource = aws_sns_topic.alerts.arn },
      {
        Sid    = "Logs"
        Effect = "Allow"
        Action = ["logs:CreateLogDelivery", "logs:GetLogDelivery", "logs:UpdateLogDelivery", "logs:DeleteLogDelivery",
        "logs:ListLogDeliveries", "logs:PutResourcePolicy", "logs:DescribeResourcePolicies", "logs:DescribeLogGroups"]
        Resource = "*"
      }
    ]
  })
}

resource "aws_sfn_state_machine" "lifecycle" {
  for_each   = toset(["onboarding", "offboarding"])
  name       = "cs3-${each.key}"
  role_arn   = aws_iam_role.lifecycle.arn
  type       = "STANDARD" # full execution history = audit trail
  definition = templatefile("${path.module}/lifecycle/${each.key}.asl.json", local.asl_vars)

  logging_configuration {
    log_destination        = "${aws_cloudwatch_log_group.lifecycle.arn}:*"
    include_execution_data = false # no personal data in the logs
    level                  = "ALL"
  }
}

# Failed workflow -> alert
resource "aws_cloudwatch_metric_alarm" "lifecycle_failed" {
  for_each            = aws_sfn_state_machine.lifecycle
  alarm_name          = "cs3-${each.key}-failed"
  namespace           = "AWS/States"
  metric_name         = "ExecutionsFailed"
  dimensions          = { StateMachineArn = each.value.arn }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]
}
