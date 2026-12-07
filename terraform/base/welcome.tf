# ---------- Welcome mail (Cognito CustomMessage trigger) ----------
data "archive_file" "welcome" {
  type        = "zip"
  source_file = "${path.module}/welcome/handler.py"
  output_path = "${path.module}/.build/welcome.zip"
}

resource "aws_iam_role" "welcome" {
  name = "cs3-welcome-mail"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

# Least privilege: own logs + read the portal address
resource "aws_iam_role_policy" "welcome" {
  name = "cs3-welcome-mail"
  role = aws_iam_role.welcome.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.welcome.arn}:*"
      },
      {
        Effect   = "Allow"
        Action   = "ssm:GetParameter"
        Resource = "arn:aws:ssm:eu-central-1:${data.aws_caller_identity.current.account_id}:parameter/cs3/portal-url"
      }
    ]
  })
}

resource "aws_cloudwatch_log_group" "welcome" {
  name              = "/aws/lambda/cs3-welcome-mail"
  retention_in_days = 14
}

resource "aws_lambda_function" "welcome" {
  function_name    = "cs3-welcome-mail"
  role             = aws_iam_role.welcome.arn
  runtime          = "python3.12"
  handler          = "handler.handler"
  filename         = data.archive_file.welcome.output_path
  source_code_hash = data.archive_file.welcome.output_base64sha256
  timeout          = 5
  environment {
    variables = { IT_CONTACT = var.alert_email }
  }
  depends_on = [aws_cloudwatch_log_group.welcome]
}

resource "aws_lambda_permission" "cognito_welcome" {
  statement_id  = "cognito-custom-message"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.welcome.function_name
  principal     = "cognito-idp.amazonaws.com"
  source_arn    = aws_cognito_user_pool.employees.arn
}
