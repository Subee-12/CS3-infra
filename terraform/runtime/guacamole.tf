# ---------- Browser workspace: Apache Guacamole ----------
# Employee clicks "Open my workspace" in the portal -> the API builds a signed, encrypted,
# short-lived connection for that employee only -> Guacamole opens RDP to their own workspace.
# No client software, no tunnel and no second password for the employee.

# Shared 128-bit key between the API (signs + encrypts) and Guacamole (verifies + decrypts)
resource "random_id" "guac_key" {
  byte_length = 16
}

resource "aws_ssm_parameter" "guac_key" {
  name  = "/cs3/guac-json-key"
  type  = "SecureString"
  value = random_id.guac_key.hex
}

# ECS reads the key at start-up (execution role), the containers get it as a secret env
resource "aws_iam_role_policy" "execution_secrets" {
  name = "read-guac-key"
  role = aws_iam_role.execution.id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "ssm:GetParameters", Resource = aws_ssm_parameter.guac_key.arn }]
  })
}

resource "aws_cloudwatch_log_group" "guac" {
  name              = "/cs3/guacamole"
  retention_in_days = 14
}

resource "aws_lb_target_group" "guac" {
  name                 = "cs3-guac"
  port                 = 8080
  protocol             = "HTTP"
  target_type          = "ip"
  vpc_id               = local.base.vpc_id
  deregistration_delay = 30
  health_check {
    path    = "/guacamole/"
    matcher = "200-399"
  }
  stickiness { # one browser session stays on the same Guacamole task
    type            = "lb_cookie"
    cookie_duration = 3600
    enabled         = true
  }
}

resource "aws_lb_listener_rule" "guac" {
  listener_arn = aws_lb_listener.https.arn
  priority     = 5
  condition {
    path_pattern { values = ["/guacamole", "/guacamole/*"] }
  }
  action {
    type  = "authenticate-cognito"
    order = 1
    authenticate_cognito {
      user_pool_arn       = local.cognito_auth.user_pool_arn
      user_pool_client_id = local.cognito_auth.user_pool_client_id
      user_pool_domain    = local.cognito_auth.user_pool_domain
      session_timeout     = 3600
    }
  }
  action {
    type             = "forward"
    order            = 2
    target_group_arn = aws_lb_target_group.guac.arn
  }
}

resource "aws_ecs_task_definition" "guac" {
  family                   = "cs3-guacamole"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 512
  memory                   = 1024
  execution_role_arn       = aws_iam_role.execution.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }

  container_definitions = jsonencode([
    {
      name      = "guacd" # does the RDP work; only reachable on localhost inside the task
      image     = "guacamole/guacd:1.6.0"
      essential = true
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          awslogs-group         = aws_cloudwatch_log_group.guac.name
          awslogs-region        = "eu-central-1"
          awslogs-stream-prefix = "guacd"
        }
      }
    },
    {
      name         = "guacamole" # web front end, only accepts the encrypted JSON from the API
      image        = "guacamole/guacamole:1.6.0"
      essential    = true
      portMappings = [{ containerPort = 8080, protocol = "tcp" }]
      environment = [
        { name = "GUACD_HOSTNAME", value = "localhost" },
        { name = "JSON_ENABLED", value = "true" },
      ]
      secrets   = [{ name = "JSON_SECRET_KEY", valueFrom = aws_ssm_parameter.guac_key.arn }]
      dependsOn = [{ containerName = "guacd", condition = "START" }]
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          awslogs-group         = aws_cloudwatch_log_group.guac.name
          awslogs-region        = "eu-central-1"
          awslogs-stream-prefix = "guacamole"
        }
      }
    }
  ])
}

resource "aws_ecs_service" "guac" {
  name            = "cs3-guacamole"
  cluster         = aws_ecs_cluster.cs3.id
  task_definition = aws_ecs_task_definition.guac.arn
  desired_count   = 1 # small demo load; a second task can be added for availability
  launch_type     = "FARGATE"

  network_configuration {
    subnets          = local.app_subnets
    security_groups  = [local.base.sg_ids["guac"]]
    assign_public_ip = false
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.guac.arn
    container_name   = "guacamole"
    container_port   = 8080
  }

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  depends_on = [aws_lb_listener_rule.guac]
}

# The API may look up the employee's own workspace and its first password, nothing more
resource "aws_iam_role_policy" "api_workspace" {
  name = "open-own-workspace"
  role = aws_iam_role.api.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = "ec2:DescribeInstances", Resource = "*" },
      {
        Effect    = "Allow"
        Action    = ["ec2:StartInstances", "ec2:DeleteTags"]
        Resource  = "arn:aws:ec2:eu-central-1:${data.aws_caller_identity.current.account_id}:instance/*"
        Condition = { StringEquals = { "aws:ResourceTag/cs3-workspace" = "true" } }
      },
      {
        Effect = "Allow"
        Action = "ssm:GetParameter"
        Resource = [
          "arn:aws:ssm:eu-central-1:${data.aws_caller_identity.current.account_id}:parameter/cs3/ws/*",
          "arn:aws:ssm:eu-central-1:${data.aws_caller_identity.current.account_id}:parameter/cs3/cost/budget-hold",
        ]
      }
    ]
  })
}
