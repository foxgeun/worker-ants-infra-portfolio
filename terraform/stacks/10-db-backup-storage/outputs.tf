output "handoff" {
  value = {
    account_id     = local.account_id
    region         = local.region
    bucket         = aws_s3_bucket.this.id
    prefix         = "postgresql/"
    retention_days = 7
  }
}
