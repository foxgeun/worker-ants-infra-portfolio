mock_provider "aws" {}

run "private_seven_day_archive" {
  command = plan
  assert {
    condition     = aws_s3_bucket.this.bucket == "worker-ants-dev-123456789012-db-backups" && !aws_s3_bucket.this.force_destroy
    error_message = "Only the dedicated retained team bucket is allowed."
  }
  assert {
    condition     = aws_s3_bucket_public_access_block.this.block_public_acls && aws_s3_bucket_public_access_block.this.block_public_policy && aws_s3_bucket_public_access_block.this.ignore_public_acls && aws_s3_bucket_public_access_block.this.restrict_public_buckets
    error_message = "All public access must be blocked."
  }
  assert {
    condition     = one(aws_s3_bucket_ownership_controls.this.rule).object_ownership == "BucketOwnerEnforced" && one(one(aws_s3_bucket_server_side_encryption_configuration.this.rule).apply_server_side_encryption_by_default).sse_algorithm == "AES256"
    error_message = "Owner enforcement and AES256 encryption are mandatory."
  }
  assert {
    condition     = one(one(aws_s3_bucket_lifecycle_configuration.this.rule).expiration).days == 7 && one(one(aws_s3_bucket_lifecycle_configuration.this.rule).filter).prefix == "postgresql/"
    error_message = "Only project archives expire after seven days."
  }
  assert {
    condition     = jsondecode(aws_s3_bucket_policy.tls.policy).Statement[0].Effect == "Deny" && jsondecode(aws_s3_bucket_policy.tls.policy).Statement[0].Condition.Bool["aws:SecureTransport"] == "false"
    error_message = "Non-TLS S3 access must be denied."
  }
}
