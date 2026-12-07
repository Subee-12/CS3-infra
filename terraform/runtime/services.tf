# ---------- HR portal: two services, two tasks each (one per AZ) ----------
locals {
  ecr = local.base.ecr_urls
  services = {
    frontend = {
      image   = "${local.ecr["cs3/frontend"]}:${local.image_tag}"
      port    = 8080
      sg      = local.base.sg_ids["frontend"]
      role    = null
      env     = []
      secrets = []
    }
    api = {
      image = "${local.ecr["cs3/api"]}:${local.image_tag}"
      port  = 8000
      sg    = local.base.sg_ids["api"]
      role  = aws_iam_role.api.arn
      env = [
        { name = "TABLE_NAME", value = local.base.employees_table },
        { name = "USER_POOL_ID", value = local.base.user_pool_id },
        { name = "ONBOARDING_ARN", value = local.base.state_machine_arns["onboarding"] },
        { name = "OFFBOARDING_ARN", value = local.base.state_machine_arns["offboarding"] },
      ]
      secrets = [{ name = "GUAC_JSON_KEY", valueFrom = aws_ssm_parameter.guac_key.arn }]
    }
  }
}

resource "aws_ecs_task_definition" "app" {
  for_each                 = local.services
  family                   = "cs3-${each.key}"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 256
  memory                   = 512
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = each.value.role

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }

  container_definitions = jsonencode([{
    name                   = each.key
    image                  = each.value.image
    essential              = true
    readonlyRootFilesystem = false
    portMappings           = [{ containerPort = each.value.port, protocol = "tcp" }]
    environment            = each.value.env
    secrets                = each.value.secrets
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.app[each.key].name
        awslogs-region        = "eu-central-1"
        awslogs-stream-prefix = each.key
      }
    }
  }])
}

resource "aws_ecs_service" "app" {
  for_each        = local.services
  name            = "cs3-${each.key}"
  cluster         = aws_ecs_cluster.cs3.id
  task_definition = aws_ecs_task_definition.app[each.key].arn
  desired_count   = 2 # Fargate spreads the tasks over both AZs
  launch_type     = "FARGATE"

  network_configuration {
    subnets          = local.app_subnets
    security_groups  = [each.value.sg]
    assign_public_ip = false
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.app[each.key].arn
    container_name   = each.key
    container_port   = each.value.port
  }

  deployment_circuit_breaker {
    enable   = true
    rollback = true # broken release -> automatic rollback
  }

  depends_on = [aws_lb_listener.https]
}
