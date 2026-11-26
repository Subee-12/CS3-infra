# Employee table (ID, Name, Email, Department, Status, Role).
# Lives in the base stack: runtime (EKS) can be destroyed and rebuilt, data stays.
# DynamoDB stores every item in 3 AZs, so no failover to manage.
resource "aws_dynamodb_table" "employees" {
  name         = "cs3-employees"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "id"

  attribute {
    name = "id"
    type = "S"
  }

  point_in_time_recovery { enabled = true }
  server_side_encryption { enabled = true }
  deletion_protection_enabled = true
}

# Private path from the VPC to DynamoDB (free gateway endpoint, no internet)
resource "aws_vpc_endpoint" "dynamodb" {
  vpc_id            = aws_vpc.cs3.id
  service_name      = "com.amazonaws.eu-central-1.dynamodb"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.private.id]
  tags              = { Name = "cs3-dynamodb-endpoint" }
}
