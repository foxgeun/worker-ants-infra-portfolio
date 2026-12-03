output "loki_bucket_name" {
  value = aws_s3_bucket.this["loki"].bucket
}

output "tempo_bucket_name" {
  value = aws_s3_bucket.this["tempo"].bucket
}

output "loki_role_arn" {
  value = aws_iam_role.this["loki"].arn
}

output "tempo_role_arn" {
  value = aws_iam_role.this["tempo"].arn
}

output "handoff" {
  value = {
    cluster_name   = local.name
    region         = local.region
    namespace      = "monitoring"
    retention_days = 14
    s3_endpoint_id = data.aws_vpc_endpoint.s3.id
    grafana = {
      service_account = "lgtm-metrics-grafana"
      role_arn        = aws_iam_role.grafana_cloudwatch.arn
      annotations = {
        "eks.amazonaws.com/role-arn"               = aws_iam_role.grafana_cloudwatch.arn
        "eks.amazonaws.com/sts-regional-endpoints" = "true"
      }
    }
    workloads = { for name in local.workloads : name => {
      bucket_name     = aws_s3_bucket.this[name].bucket
      service_account = "lgtm-${name}"
      role_arn        = aws_iam_role.this[name].arn
      annotations     = { "eks.amazonaws.com/role-arn" = aws_iam_role.this[name].arn, "eks.amazonaws.com/sts-regional-endpoints" = "true" }
    } }
  }
}


output "grafana_cloudwatch_role_arn" {
  value       = aws_iam_role.grafana_cloudwatch.arn
  description = "Grafana CloudWatch 읽기 권한용 IRSA Role ARN"
}
