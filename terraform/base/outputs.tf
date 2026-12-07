output "vpc_id" { value = aws_vpc.cs3.id }
output "subnet_ids" { value = { for k, s in aws_subnet.this : k => s.id } }
output "sg_ids" {
  value = {
    alb           = aws_security_group.alb.id
    frontend      = aws_security_group.frontend.id
    api           = aws_security_group.api.id
    ws            = aws_security_group.ws.id
    ws_quarantine = aws_security_group.ws_quarantine.id
    guac          = aws_security_group.guac.id
  }
}
output "employees_table" { value = aws_dynamodb_table.employees.name }
output "employees_table_arn" { value = aws_dynamodb_table.employees.arn }
output "ecr_urls" { value = { for k, r in aws_ecr_repository.app : k => r.repository_url } }
output "playbooks_bucket" { value = aws_s3_bucket.playbooks.bucket }
output "alerts_topic_arn" { value = aws_sns_topic.alerts.arn }
output "private_route_table_id" { value = aws_route_table.private.id }
output "user_pool_id" { value = aws_cognito_user_pool.employees.id }
output "user_pool_arn" { value = aws_cognito_user_pool.employees.arn }
output "user_pool_client_id" { value = aws_cognito_user_pool_client.portal.id }
output "user_pool_domain" { value = aws_cognito_user_pool_domain.employees.domain }
output "ws_launch_templates" { value = { for k, t in aws_launch_template.ws : k => t.name } }
output "state_machine_arns" { value = { for k, s in aws_sfn_state_machine.lifecycle : k => s.arn } }
output "nat_public_ip" { value = aws_eip.nat.public_ip }
