# Internal ALB: only reachable from inside the VPC (SG: only from compliant workspaces)
resource "aws_lb" "portal" {
  name                       = "cs3-alb"
  internal                   = false
  load_balancer_type         = "application"
  subnets                    = [local.base.subnet_ids["public-a"], local.base.subnet_ids["public-b"]]
  security_groups            = [local.base.sg_ids["alb"]]
  drop_invalid_header_fields = true
}

# Self-signed certificate for hr.cs3.internal (no public domain needed)
resource "tls_private_key" "portal" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_self_signed_cert" "portal" {
  private_key_pem       = tls_private_key.portal.private_key_pem
  validity_period_hours = 24 * 90
  dns_names             = ["hr.cs3.internal", aws_lb.portal.dns_name]
  allowed_uses          = ["key_encipherment", "digital_signature", "server_auth"]
  subject {
    common_name  = "hr.cs3.internal"
    organization = "Innovatech (CS3)"
  }
}

resource "aws_acm_certificate" "portal" {
  private_key      = tls_private_key.portal.private_key_pem
  certificate_body = tls_self_signed_cert.portal.cert_pem
  lifecycle { create_before_destroy = true }
}

# Who may reach the portal: the office and the workspaces (their traffic leaves via the NAT)
resource "aws_vpc_security_group_ingress_rule" "alb_from_office" {
  for_each          = toset(concat(var.office_cidrs, ["${local.base.nat_public_ip}/32"]))
  security_group_id = local.base.sg_ids["alb"]
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  description       = "Portal HTTPS"
}

# Cognito app client for the ALB, owned by this stack because it needs the ALB address
resource "aws_cognito_user_pool_client" "web" {
  name                                 = "cs3-hr-portal-web"
  user_pool_id                         = local.base.user_pool_id
  generate_secret                      = true
  allowed_oauth_flows_user_pool_client = true
  allowed_oauth_flows                  = ["code"]
  allowed_oauth_scopes                 = ["openid", "email", "profile"]
  supported_identity_providers         = ["COGNITO"]
  callback_urls = [
    "https://hr.cs3.internal/oauth2/idpresponse",
    "https://${aws_lb.portal.dns_name}/oauth2/idpresponse",
  ]
  prevent_user_existence_errors = "ENABLED"
  access_token_validity         = 1
  id_token_validity             = 1
  refresh_token_validity        = 8
  token_validity_units {
    access_token  = "hours"
    id_token      = "hours"
    refresh_token = "hours"
  }
}

locals {
  cognito_auth = {
    user_pool_arn       = local.base.user_pool_arn
    user_pool_client_id = aws_cognito_user_pool_client.web.id
    user_pool_domain    = local.base.user_pool_domain
  }
  portal_url = "https://${aws_lb.portal.dns_name}"
}

resource "aws_lb_target_group" "app" {
  for_each    = { frontend = 8080, api = 8000 }
  name        = "cs3-${each.key}"
  port        = each.value
  protocol    = "HTTP"
  target_type = "ip" # Fargate tasks

  deregistration_delay = 30 # old tasks leave quickly during a rolling deploy
  vpc_id               = local.base.vpc_id
  health_check {
    path    = each.key == "api" ? "/api/health" : "/"
    matcher = "200"
  }
}

resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.portal.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = aws_acm_certificate.portal.arn
  default_action {
    type  = "authenticate-cognito"
    order = 1
    authenticate_cognito {
      user_pool_arn       = local.base.user_pool_arn
      user_pool_client_id = local.cognito_auth.user_pool_client_id
      user_pool_domain    = local.base.user_pool_domain
      session_timeout     = 3600
    }
  }
  default_action {
    type             = "forward"
    order            = 2
    target_group_arn = aws_lb_target_group.app["frontend"].arn
  }
}

resource "aws_lb_listener_rule" "api" {
  listener_arn = aws_lb_listener.https.arn
  priority     = 10
  condition {
    path_pattern { values = ["/api/*"] }
  }
  action {
    type  = "authenticate-cognito"
    order = 1
    authenticate_cognito {
      user_pool_arn       = local.base.user_pool_arn
      user_pool_client_id = local.cognito_auth.user_pool_client_id
      user_pool_domain    = local.base.user_pool_domain
      session_timeout     = 3600
    }
  }
  action {
    type             = "forward"
    order            = 2
    target_group_arn = aws_lb_target_group.app["api"].arn
  }
}

# Internal DNS: hr.cs3.internal -> ALB
resource "aws_route53_zone" "internal" {
  name = "cs3.internal"
  vpc { vpc_id = local.base.vpc_id }
}

resource "aws_route53_record" "hr" {
  zone_id = aws_route53_zone.internal.zone_id
  name    = "hr.cs3.internal"
  type    = "A"
  alias {
    name                   = aws_lb.portal.dns_name
    zone_id                = aws_lb.portal.zone_id
    evaluate_target_health = true
  }
}

# Workspaces read this to trust the self-signed portal certificate
resource "aws_ssm_parameter" "portal_ca" {
  name  = "/cs3/portal-ca"
  type  = "String"
  value = tls_self_signed_cert.portal.cert_pem
}

# The welcome mail (base stack) reads the current portal address from here
resource "aws_ssm_parameter" "portal_url" {
  name  = "/cs3/portal-url"
  type  = "String"
  value = local.portal_url
}
