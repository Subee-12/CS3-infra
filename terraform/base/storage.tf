# Container images
resource "aws_ecr_repository" "app" {
  for_each             = toset(["cs3/frontend", "cs3/api"])
  name                 = each.key
  image_tag_mutability = "IMMUTABLE"
  image_scanning_configuration { scan_on_push = true }
  encryption_configuration { encryption_type = "AES256" }
}

resource "aws_ecr_lifecycle_policy" "app" {
  for_each   = aws_ecr_repository.app
  repository = each.value.name
  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "keep last 10 images"
      selection    = { tagStatus = "any", countType = "imageCountMoreThan", countNumber = 10 }
      action       = { type = "expire" }
    }]
  })
}

# Ansible playbooks for the workspaces (read by SSM State Manager)
resource "aws_s3_bucket" "playbooks" {
  bucket = "cs3-playbooks-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket_versioning" "playbooks" {
  bucket = aws_s3_bucket.playbooks.id
  versioning_configuration { status = "Enabled" }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "playbooks" {
  bucket = aws_s3_bucket.playbooks.id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "AES256" }
  }
}

resource "aws_s3_bucket_public_access_block" "playbooks" {
  bucket                  = aws_s3_bucket.playbooks.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Current portal image tag; written by the app pipeline, read by the runtime stack
resource "aws_ssm_parameter" "image_tag" {
  name  = "/cs3/image-tag"
  type  = "String"
  value = "v1"
  lifecycle { ignore_changes = [value] } # owned by the pipeline after creation
}
