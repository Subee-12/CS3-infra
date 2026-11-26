# ECS on Fargate: no nodes to patch; each task gets its own ENI + security group
resource "aws_ecs_cluster" "cs3" {
  name = "cs3-ecs"
  setting {
    name  = "containerInsights"
    value = "enabled" # CPU/memory/task metrics for the dashboard
  }
}

resource "aws_ecs_cluster_capacity_providers" "cs3" {
  cluster_name       = aws_ecs_cluster.cs3.name
  capacity_providers = ["FARGATE"]
  default_capacity_provider_strategy {
    capacity_provider = "FARGATE"
    weight            = 1
  }
}

# Logs of both services (log aggregation)
resource "aws_cloudwatch_log_group" "app" {
  for_each          = toset(["frontend", "api"])
  name              = "/cs3/${each.key}"
  retention_in_days = 14
}

# Execution role: used by ECS itself to pull images and write logs
resource "aws_iam_role" "execution" {
  name = "cs3-ecs-execution"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id } }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "execution" {
  role       = aws_iam_role.execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

# Task role of the api: only the employee table (least privilege).
# StartExecution on the lifecycle workflow is added in step 4.
resource "aws_iam_role" "api" {
  name               = "cs3-api-task"
  assume_role_policy = aws_iam_role.execution.assume_role_policy
}

resource "aws_iam_role_policy" "api_dynamodb" {
  name = "employees-table"
  role = aws_iam_role.api.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:UpdateItem", "dynamodb:Query", "dynamodb:Scan"]
      Resource = local.base.employees_table_arn
    }]
  })
}

# api may start the lifecycle workflows (and nothing else)
resource "aws_iam_role_policy" "api_lifecycle" {
  name = "lifecycle-workflows"
  role = aws_iam_role.api.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "states:StartExecution"
      Resource = values(local.base.state_machine_arns)
    }]
  })
}
