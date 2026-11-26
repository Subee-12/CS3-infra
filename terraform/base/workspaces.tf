# ---------- Workspaces (one EC2 desktop per employee) ----------
# Instances are started by the lifecycle workflow (step 4) from these launch templates.

data "aws_ssm_parameter" "ubuntu" {
  name = "/aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id"
}

resource "aws_iam_role" "ws" {
  name = "cs3-ws"
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Principal = { Service = "ec2.amazonaws.com" }, Action = "sts:AssumeRole" }]
  })
}

resource "aws_iam_role_policy_attachment" "ws_ssm" {
  role       = aws_iam_role.ws.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# Least privilege: read playbooks, read portal CA, store (not read) first passwords
resource "aws_iam_role_policy" "ws" {
  name = "cs3-ws"
  role = aws_iam_role.ws.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["s3:GetObject", "s3:ListBucket"], Resource = [aws_s3_bucket.playbooks.arn, "${aws_s3_bucket.playbooks.arn}/*"] },
      { Effect = "Allow", Action = "ssm:GetParameter", Resource = "arn:aws:ssm:eu-central-1:${data.aws_caller_identity.current.account_id}:parameter/cs3/portal-ca" },
      # write-only: a workspace can store a first password but never read anyone's
      { Effect = "Allow", Action = "ssm:PutParameter", Resource = "arn:aws:ssm:eu-central-1:${data.aws_caller_identity.current.account_id}:parameter/cs3/ws/*" }
    ]
  })
}

resource "aws_iam_instance_profile" "ws" {
  name = "cs3-ws-profile"
  role = aws_iam_role.ws.name
}

resource "aws_launch_template" "ws" {
  for_each      = toset(["HR", "Developer"])
  name          = "cs3-ws-${lower(each.key)}"
  image_id      = data.aws_ssm_parameter.ubuntu.value
  instance_type = "t3.medium"

  iam_instance_profile { arn = aws_iam_instance_profile.ws.arn }

  # Ansible from the Ubuntu repo (pip is blocked on Ubuntu 24.04, PEP 668);
  # apt waits for a running install instead of failing (two playbooks at once)
  user_data = base64encode(<<-EOT
    #!/bin/bash
    echo 'DPkg::Lock::Timeout "900";' > /etc/apt/apt.conf.d/90-cs3-lock
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y ansible
  EOT
  )

  network_interfaces {
    associate_public_ip_address = false
    security_groups             = [aws_security_group.ws_quarantine.id] # baseline first, access later
  }

  metadata_options {
    http_tokens            = "required" # IMDSv2 only
    instance_metadata_tags = "enabled"  # playbooks read Username/Role tags
  }

  block_device_mappings {
    device_name = "/dev/sda1"
    ebs {
      volume_size           = 20
      volume_type           = "gp3"
      encrypted             = true
      delete_on_termination = true # offboarding removes the disk too
    }
  }

  tag_specifications {
    resource_type = "instance"
    tags          = { Project = "cs3", "cs3-workspace" = "true", Role = each.key }
  }
  tag_specifications {
    resource_type = "volume"
    tags          = { Project = "cs3" }
  }
}

# ---------- Configuration management: SSM State Manager runs Ansible ----------
resource "aws_ssm_association" "ws" {
  for_each = {
    "cs3-baseline" = { key = "tag:cs3-workspace", value = "true", playbook = "baseline.yml" }
    "cs3-apps-hr"  = { key = "tag:Role", value = "HR", playbook = "apps-hr.yml" }
    "cs3-apps-dev" = { key = "tag:Role", value = "Developer", playbook = "apps-dev.yml" }
  }
  association_name    = each.key
  name                = "AWS-ApplyAnsiblePlaybooks"
  schedule_expression = "rate(30 minutes)" # drift is corrected automatically
  compliance_severity = "HIGH"

  targets {
    key    = each.value.key
    values = [each.value.value]
  }

  parameters = {
    SourceType          = "S3"
    SourceInfo          = jsonencode({ path = "https://s3.eu-central-1.amazonaws.com/${aws_s3_bucket.playbooks.bucket}/workspace/" })
    InstallDependencies = "False"
    PlaybookFile        = each.value.playbook
    Check               = "False"
    Verbose             = "-v"
  }
}

# Drift on a workspace (association NON_COMPLIANT) -> alert
resource "aws_cloudwatch_event_rule" "ws_drift" {
  name        = "cs3-ws-noncompliant"
  description = "A workspace failed its baseline or role association"
  event_pattern = jsonencode({
    source        = ["aws.ssm"]
    "detail-type" = ["Configuration Compliance State Change"]
    detail        = { "compliance-type" = ["Association"], "compliance-status" = ["non_compliant"] }
  })
}

resource "aws_cloudwatch_event_target" "ws_drift" {
  rule = aws_cloudwatch_event_rule.ws_drift.name
  arn  = aws_sns_topic.alerts.arn
}
