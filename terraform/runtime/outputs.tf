output "ecs_cluster" { value = aws_ecs_cluster.cs3.name }
output "alb_dns" { value = aws_lb.portal.dns_name }
output "portal_url" { value = "https://hr.cs3.internal" }
output "target_group_arns" { value = { for k, t in aws_lb_target_group.app : k => t.arn } }
output "execution_role_arn" { value = aws_iam_role.execution.arn }
output "api_task_role_arn" { value = aws_iam_role.api.arn }
output "portal_ca_pem" {
  value     = tls_self_signed_cert.portal.cert_pem
  sensitive = true # installed on the workspaces by the baseline playbook
}
output "services" { value = [for s in aws_ecs_service.app : s.name] }
