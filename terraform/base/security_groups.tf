# Zero Trust: every tier has its own SG; rules reference SGs, not CIDRs

resource "aws_security_group" "alb" {
  name        = "cs3-alb"
  description = "Internal ALB HR portal: HTTPS only from workspaces"
  vpc_id      = aws_vpc.cs3.id
}

resource "aws_security_group" "frontend" {
  name        = "cs3-frontend"
  description = "ECS frontend tasks: only from ALB on 8080"
  vpc_id      = aws_vpc.cs3.id
}

resource "aws_security_group" "api" {
  name        = "cs3-api"
  description = "ECS api tasks: only from ALB on 8000"
  vpc_id      = aws_vpc.cs3.id
}

resource "aws_security_group" "ws" {
  name        = "cs3-ws"
  description = "Compliant workspace: may reach the portal"
  vpc_id      = aws_vpc.cs3.id
}

resource "aws_security_group" "ws_quarantine" {
  name        = "cs3-ws-quarantine"
  description = "New workspace until baseline is compliant: internet 80/443 only"
  vpc_id      = aws_vpc.cs3.id
}

# ALB
resource "aws_vpc_security_group_ingress_rule" "alb_from_ws" {
  security_group_id            = aws_security_group.alb.id
  referenced_security_group_id = aws_security_group.ws.id
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
}

resource "aws_vpc_security_group_egress_rule" "alb_to_frontend" {
  security_group_id            = aws_security_group.alb.id
  referenced_security_group_id = aws_security_group.frontend.id
  ip_protocol                  = "tcp"
  from_port                    = 8080
  to_port                      = 8080
}

resource "aws_vpc_security_group_egress_rule" "alb_to_api" {
  security_group_id            = aws_security_group.alb.id
  referenced_security_group_id = aws_security_group.api.id
  ip_protocol                  = "tcp"
  from_port                    = 8000
  to_port                      = 8000
}

# ECS tasks: micro-segmentation per service (replaces Kubernetes NetworkPolicies)
resource "aws_vpc_security_group_ingress_rule" "frontend_from_alb" {
  security_group_id            = aws_security_group.frontend.id
  referenced_security_group_id = aws_security_group.alb.id
  ip_protocol                  = "tcp"
  from_port                    = 8080
  to_port                      = 8080
}

resource "aws_vpc_security_group_ingress_rule" "api_from_alb" {
  security_group_id            = aws_security_group.api.id
  referenced_security_group_id = aws_security_group.alb.id
  ip_protocol                  = "tcp"
  from_port                    = 8000
  to_port                      = 8000
}

# Tasks only go out on 443 (ECR pulls, CloudWatch Logs, DynamoDB, Step Functions)
resource "aws_vpc_security_group_egress_rule" "tasks_https" {
  for_each          = { frontend = aws_security_group.frontend.id, api = aws_security_group.api.id }
  security_group_id = each.value
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

# Workspaces: no inbound at all (access only through Session Manager)
resource "aws_vpc_security_group_egress_rule" "ws_https" {
  for_each          = { ws = aws_security_group.ws.id, quarantine = aws_security_group.ws_quarantine.id }
  security_group_id = each.value
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_vpc_security_group_egress_rule" "ws_http" {
  for_each          = { ws = aws_security_group.ws.id, quarantine = aws_security_group.ws_quarantine.id }
  security_group_id = each.value
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
}

# ALB authentication: the ALB calls the Cognito token/userinfo endpoints (HTTPS, via NAT)
resource "aws_vpc_security_group_egress_rule" "alb_to_cognito" {
  security_group_id = aws_security_group.alb.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

# ---------- Browser workspace (Guacamole) ----------
# Employees open their workspace in the browser: ALB -> Guacamole -> RDP to their own workspace.
resource "aws_security_group" "guac" {
  name        = "cs3-guac"
  description = "Guacamole tasks: only from ALB on 8080, RDP only to workspaces"
  vpc_id      = aws_vpc.cs3.id
}

resource "aws_vpc_security_group_ingress_rule" "guac_from_alb" {
  security_group_id            = aws_security_group.guac.id
  referenced_security_group_id = aws_security_group.alb.id
  ip_protocol                  = "tcp"
  from_port                    = 8080
  to_port                      = 8080
}

resource "aws_vpc_security_group_egress_rule" "alb_to_guac" {
  security_group_id            = aws_security_group.alb.id
  referenced_security_group_id = aws_security_group.guac.id
  ip_protocol                  = "tcp"
  from_port                    = 8080
  to_port                      = 8080
}

resource "aws_vpc_security_group_egress_rule" "guac_to_ws_rdp" {
  security_group_id            = aws_security_group.guac.id
  referenced_security_group_id = aws_security_group.ws.id
  ip_protocol                  = "tcp"
  from_port                    = 3389
  to_port                      = 3389
}

# Image pulls (Docker Hub) and CloudWatch Logs
resource "aws_vpc_security_group_egress_rule" "guac_https" {
  security_group_id = aws_security_group.guac.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

# Only compliant workspaces (cs3-ws) accept RDP, and only from Guacamole. Quarantine stays closed.
resource "aws_vpc_security_group_ingress_rule" "ws_rdp_from_guac" {
  security_group_id            = aws_security_group.ws.id
  referenced_security_group_id = aws_security_group.guac.id
  ip_protocol                  = "tcp"
  from_port                    = 3389
  to_port                      = 3389
}
