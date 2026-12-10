resource "aws_sns_topic" "alerts" {
  name = "cs3-alerts"
}

resource "aws_sns_topic_subscription" "email" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

resource "aws_budgets_budget" "monthly" {
  name         = "cs3-monthly"
  budget_type  = "COST"
  limit_amount = var.budget_limit_usd
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  cost_filter {
    name   = "TagKeyValue"
    values = ["user:Project$cs3"]
  }

  dynamic "notification" {
    # 80% actual goes to the budget guard: the cost-saver Lambda pauses everything
    for_each = [
      { t = 50, type = "ACTUAL", topic = aws_sns_topic.alerts.arn },
      { t = 80, type = "ACTUAL", topic = aws_sns_topic.budget_guard.arn },
      { t = 100, type = "FORECASTED", topic = aws_sns_topic.alerts.arn },
    ]
    content {
      comparison_operator       = "GREATER_THAN"
      threshold                 = notification.value.t
      threshold_type            = "PERCENTAGE"
      notification_type         = notification.value.type
      subscriber_sns_topic_arns = [notification.value.topic]
    }
  }
}

# Budgets must be allowed to publish to the topic
resource "aws_sns_topic_policy" "alerts" {
  arn = aws_sns_topic.alerts.arn
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = ["budgets.amazonaws.com", "cloudwatch.amazonaws.com", "events.amazonaws.com"] }
      Action    = "SNS:Publish"
      Resource  = aws_sns_topic.alerts.arn
      Condition = { StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id } }
    }]
  })
}
