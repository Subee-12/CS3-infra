# ---------- Cost saver: EventBridge + Lambda keep the environment cheap by themselves ----------
#  weekdays 18:00  -> pause  (workspaces stopped, portal containers to 0)
#  weekdays 08:00  -> resume (only what pause stopped; not while the budget hold is on)
#  every 30 min    -> idle   (stop workspaces that did nothing for an hour)
#  budget 80%      -> SNS -> budget (pause everything + budget hold)

data "archive_file" "cost_saver" {
  type        = "zip"
  source_file = "${path.module}/cost_saver/handler.py"
  output_path = "${path.module}/.build/cost_saver.zip"
}

resource "aws_cloudwatch_log_group" "cost_saver" {
  name              = "/aws/lambda/cs3-cost-saver"
  retention_in_days = 30
}

resource "aws_iam_role" "cost_saver" {
  name = "cs3-cost-saver"
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Principal = { Service = "lambda.amazonaws.com" }, Action = "sts:AssumeRole" }]
  })
}

# Least privilege: only workspaces (tag cs3-workspace=true) and the CS3 ECS services
resource "aws_iam_role_policy" "cost_saver" {
  name = "cs3-cost-saver"
  role = aws_iam_role.cost_saver.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Sid = "Logs", Effect = "Allow", Action = ["logs:CreateLogStream", "logs:PutLogEvents"], Resource = "${aws_cloudwatch_log_group.cost_saver.arn}:*" },
      { Sid = "Read", Effect = "Allow", Action = ["ec2:DescribeInstances", "cloudwatch:GetMetricStatistics", "ecs:DescribeServices"], Resource = "*" },
      {
        Sid       = "StopStartWorkspacesOnly"
        Effect    = "Allow"
        Action    = ["ec2:StopInstances", "ec2:StartInstances", "ec2:CreateTags", "ec2:DeleteTags"]
        Resource  = "arn:aws:ec2:eu-central-1:${data.aws_caller_identity.current.account_id}:instance/*"
        Condition = { StringEquals = { "aws:ResourceTag/cs3-workspace" = "true" } }
      },
      {
        Sid      = "ScaleCs3Services"
        Effect   = "Allow"
        Action   = "ecs:UpdateService"
        Resource = "arn:aws:ecs:eu-central-1:${data.aws_caller_identity.current.account_id}:service/cs3-ecs/*"
      },
      {
        Sid      = "OwnState"
        Effect   = "Allow"
        Action   = ["ssm:GetParameter", "ssm:PutParameter"]
        Resource = "arn:aws:ssm:eu-central-1:${data.aws_caller_identity.current.account_id}:parameter/cs3/cost/*"
      }
    ]
  })
}

resource "aws_lambda_function" "cost_saver" {
  function_name    = "cs3-cost-saver"
  role             = aws_iam_role.cost_saver.arn
  runtime          = "python3.12"
  handler          = "handler.handler"
  filename         = data.archive_file.cost_saver.output_path
  source_code_hash = data.archive_file.cost_saver.output_base64sha256
  timeout          = 60
  environment {
    variables = {
      CLUSTER          = "cs3-ecs"
      SERVICES         = "cs3-frontend,cs3-api,cs3-guacamole"
      IDLE_MINUTES     = "60"
      IDLE_CPU_PERCENT = "3"
      DRY_RUN          = "false"
    }
  }
  depends_on = [aws_cloudwatch_log_group.cost_saver]
}

# Budget hold: set by the budget action, cleared by an admin on purpose
resource "aws_ssm_parameter" "budget_hold" {
  name  = "/cs3/cost/budget-hold"
  type  = "String"
  value = "false"
  lifecycle { ignore_changes = [value] }
}

# ---------- EventBridge Scheduler: office hours ----------
resource "aws_iam_role" "scheduler" {
  name = "cs3-cost-scheduler"
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Principal = { Service = "scheduler.amazonaws.com" }, Action = "sts:AssumeRole" }]
  })
}

resource "aws_iam_role_policy" "scheduler" {
  name = "invoke-cost-saver"
  role = aws_iam_role.scheduler.id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "lambda:InvokeFunction", Resource = aws_lambda_function.cost_saver.arn }]
  })
}

resource "aws_scheduler_schedule" "office" {
  for_each = {
    pause  = { hour = var.office_hours.stop, input = { action = "pause", reason = "schedule" } }
    resume = { hour = var.office_hours.start, input = { action = "resume" } }
  }
  name                         = "cs3-${each.key}"
  schedule_expression          = "cron(0 ${each.value.hour} ? * MON-FRI *)"
  schedule_expression_timezone = "Europe/Amsterdam"
  flexible_time_window { mode = "OFF" }
  target {
    arn      = aws_lambda_function.cost_saver.arn
    role_arn = aws_iam_role.scheduler.arn
    input    = jsonencode(each.value.input)
  }
}

# ---------- EventBridge rule: idle workspaces ----------
resource "aws_cloudwatch_event_rule" "idle" {
  name                = "cs3-idle-check"
  description         = "Stop workspaces that did nothing for an hour"
  schedule_expression = "rate(30 minutes)"
}

resource "aws_cloudwatch_event_target" "idle" {
  rule  = aws_cloudwatch_event_rule.idle.name
  arn   = aws_lambda_function.cost_saver.arn
  input = jsonencode({ action = "idle" })
}

resource "aws_lambda_permission" "idle" {
  statement_id  = "eventbridge-idle"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.cost_saver.function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.idle.arn
}

# ---------- Budget brake: 80% -> SNS -> Lambda ----------
resource "aws_sns_topic" "budget_guard" {
  name = "cs3-budget-guard"
}

resource "aws_sns_topic_policy" "budget_guard" {
  arn = aws_sns_topic.budget_guard.arn
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "budgets.amazonaws.com" }
      Action    = "SNS:Publish"
      Resource  = aws_sns_topic.budget_guard.arn
      Condition = { StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id } }
    }]
  })
}

resource "aws_sns_topic_subscription" "budget_guard_lambda" {
  topic_arn = aws_sns_topic.budget_guard.arn
  protocol  = "lambda"
  endpoint  = aws_lambda_function.cost_saver.arn
}

resource "aws_sns_topic_subscription" "budget_guard_email" {
  topic_arn = aws_sns_topic.budget_guard.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

resource "aws_lambda_permission" "budget_guard" {
  statement_id  = "sns-budget-guard"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.cost_saver.function_name
  principal     = "sns.amazonaws.com"
  source_arn    = aws_sns_topic.budget_guard.arn
}
