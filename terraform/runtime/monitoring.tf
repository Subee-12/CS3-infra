# ---------- Monitoring: dashboard (KPIs), log parsing, alerts ----------
locals {
  topic = local.base.alerts_topic_arn
  lb    = aws_lb.portal.arn_suffix
  tg    = { for k, t in aws_lb_target_group.app : k => t.arn_suffix }
  sfn   = local.base.state_machine_arns
}

# --- log parsing: the api writes one JSON line per event ---
resource "aws_cloudwatch_log_metric_filter" "portal" {
  for_each       = { AccessDenied = "access_denied", AuthFailed = "auth_failed", Onboardings = "employee_onboarding", Offboardings = "employee_offboarding" }
  name           = "cs3-${each.value}"
  log_group_name = aws_cloudwatch_log_group.app["api"].name
  pattern        = "{ $.event = \"${each.value}\" }"
  metric_transformation {
    name          = each.key
    namespace     = "CS3/Portal"
    value         = "1"
    default_value = "0"
  }
}

# --- alerts (all to SNS cs3-alerts) ---
locals {
  alarms = {
    "cs3-portal-5xx" = {
      ns   = "AWS/ApplicationELB", metric = "HTTPCode_Target_5XX_Count", stat = "Sum", threshold = 5
      dims = { LoadBalancer = local.lb }, desc = "Portal returns server errors"
    }
    "cs3-portal-slow" = {
      ns   = "AWS/ApplicationELB", metric = "TargetResponseTime", stat = "p95", threshold = 1
      dims = { LoadBalancer = local.lb }, desc = "p95 response time above 1 s"
    }
    "cs3-frontend-unhealthy" = {
      ns   = "AWS/ApplicationELB", metric = "UnHealthyHostCount", stat = "Maximum", threshold = 1
      dims = { LoadBalancer = local.lb, TargetGroup = local.tg["frontend"] }, desc = "A frontend task is unhealthy"
    }
    "cs3-api-unhealthy" = {
      ns   = "AWS/ApplicationELB", metric = "UnHealthyHostCount", stat = "Maximum", threshold = 1
      dims = { LoadBalancer = local.lb, TargetGroup = local.tg["api"] }, desc = "An api task is unhealthy"
    }
    "cs3-api-cpu" = {
      ns   = "AWS/ECS", metric = "CPUUtilization", stat = "Average", threshold = 80
      dims = { ClusterName = aws_ecs_cluster.cs3.name, ServiceName = "cs3-api" }, desc = "api CPU above 80%"
    }
    "cs3-portal-access-denied" = {
      ns   = "CS3/Portal", metric = "AccessDenied", stat = "Sum", threshold = 5
      dims = {}, desc = "Repeated access attempts without the right group"
    }
  }
}

resource "aws_cloudwatch_metric_alarm" "portal" {
  for_each            = local.alarms
  alarm_name          = each.key
  alarm_description   = each.value.desc
  namespace           = each.value.ns
  metric_name         = each.value.metric
  dimensions          = length(each.value.dims) > 0 ? each.value.dims : null
  statistic           = each.value.stat == "p95" ? null : each.value.stat
  extended_statistic  = each.value.stat == "p95" ? "p95" : null
  period              = 300
  evaluation_periods  = 1
  threshold           = each.value.threshold
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [local.topic]
  ok_actions          = [local.topic]
}

# --- dashboard: platform + application + lifecycle KPIs ---
resource "aws_cloudwatch_dashboard" "cs3" {
  dashboard_name = "cs3-overview"
  dashboard_body = jsonencode({
    widgets = [
      { type = "text", x = 0, y = 0, width = 24, height = 1,
      properties = { markdown = "## CS3 Innovatech · HR portal (ECS) · employee lifecycle · workspaces" } },

      { type = "metric", x = 0, y = 1, width = 8, height = 6, properties = {
        title = "Portal requests and errors", region = "eu-central-1", stat = "Sum", period = 300,
        metrics = [["AWS/ApplicationELB", "RequestCount", "LoadBalancer", local.lb],
        [".", "HTTPCode_Target_5XX_Count", ".", "."], [".", "HTTPCode_Target_4XX_Count", ".", "."]]
      } },
      { type = "metric", x = 8, y = 1, width = 8, height = 6, properties = {
        title   = "Response time p95 (s)", region = "eu-central-1", stat = "p95", period = 300,
        metrics = [["AWS/ApplicationELB", "TargetResponseTime", "LoadBalancer", local.lb]]
      } },
      { type = "metric", x = 16, y = 1, width = 8, height = 6, properties = {
        title = "Healthy tasks per service", region = "eu-central-1", stat = "Minimum", period = 60,
        metrics = [["AWS/ApplicationELB", "HealthyHostCount", "TargetGroup", local.tg["frontend"], "LoadBalancer", local.lb, { label = "frontend" }],
        ["AWS/ApplicationELB", "HealthyHostCount", "TargetGroup", local.tg["api"], "LoadBalancer", local.lb, { label = "api" }]]
      } },

      { type = "metric", x = 0, y = 7, width = 12, height = 6, properties = {
        title = "ECS CPU / memory (%)", region = "eu-central-1", stat = "Average", period = 300,
        metrics = [for p in setproduct(["CPUUtilization", "MemoryUtilization"], ["cs3-frontend", "cs3-api"]) :
        ["AWS/ECS", p[0], "ClusterName", aws_ecs_cluster.cs3.name, "ServiceName", p[1], { label = "${p[1]} ${p[0]}" }]]
      } },
      { type = "metric", x = 12, y = 7, width = 12, height = 6, properties = {
        title = "Lifecycle workflows", region = "eu-central-1", stat = "Sum", period = 3600,
        metrics = [for p in setproduct(["onboarding", "offboarding"], ["ExecutionsSucceeded", "ExecutionsFailed"]) :
        ["AWS/States", p[1], "StateMachineArn", local.sfn[p[0]], { label = "${p[0]} ${p[1]}" }]]
      } },

      { type = "metric", x = 0, y = 13, width = 12, height = 6, properties = {
        title   = "Portal events (from api logs)", region = "eu-central-1", stat = "Sum", period = 3600,
        metrics = [for m in ["Onboardings", "Offboardings", "AccessDenied", "AuthFailed"] : ["CS3/Portal", m]]
      } },
      { type = "log", x = 12, y = 13, width = 12, height = 6, properties = {
        title = "Last portal actions", region = "eu-central-1", view = "table",
        query = "SOURCE '/cs3/api' | fields @timestamp, event, by, id, role | filter ispresent(event) | sort @timestamp desc | limit 20"
      } },

      { type = "alarm", x = 0, y = 19, width = 24, height = 3, properties = {
        title = "Alarms", alarms = [for a in aws_cloudwatch_metric_alarm.portal : a.arn]
      } }
    ]
  })
}
