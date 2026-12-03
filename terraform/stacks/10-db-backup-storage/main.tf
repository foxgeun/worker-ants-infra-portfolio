locals {
  account_id = "123456789012"
  region     = "ap-northeast-2"
  bucket     = "worker-ants-dev-${local.account_id}-db-backups"
  bucket_arn = "arn:aws:s3:::${local.bucket}"
}

provider "aws" {
  region              = local.region
  allowed_account_ids = [local.account_id]
  default_tags {
    tags = {
      Project     = "worker-ants"
      Environment = "dev"
      ManagedBy   = "Terraform"
      Component   = "db-backup-storage"
    }
  }
}

# Independent state, deliberately absent from normal infrastructure deletion.
# No EKS, VPC, DB, IAM role or credentials are needed to retain/download archives.
resource "aws_s3_bucket" "this" {
  bucket        = local.bucket
  force_destroy = false
  lifecycle { prevent_destroy = true }
}

resource "aws_s3_bucket_public_access_block" "this" {
  bucket                  = aws_s3_bucket.this.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "this" {
  bucket = aws_s3_bucket.this.id
  rule { object_ownership = "BucketOwnerEnforced" }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "this" {
  bucket = aws_s3_bucket.this.id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "AES256" }
  }
}

# New bucket stays unversioned: unique conditional writes, no retained old versions.
resource "aws_s3_bucket_lifecycle_configuration" "this" {
  bucket = aws_s3_bucket.this.id
  rule {
    id     = "expire-postgresql-7-days"
    status = "Enabled"
    filter { prefix = "postgresql/" }
    expiration { days = 7 }
    abort_incomplete_multipart_upload { days_after_initiation = 1 }
  }
}

resource "aws_s3_bucket_policy" "tls" {
  bucket = aws_s3_bucket.this.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyInsecureTransport"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [local.bucket_arn, "${local.bucket_arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
  depends_on = [aws_s3_bucket_public_access_block.this]
}
