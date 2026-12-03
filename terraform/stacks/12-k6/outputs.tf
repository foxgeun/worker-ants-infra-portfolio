output "runner_instance_id" { value = var.runner_enabled ? aws_instance.runner[0].id : null }
output "runner_public_ip" { value = var.runner_enabled ? aws_instance.runner[0].public_ip : null }
output "session_command" {
  value = var.runner_enabled ? "aws ssm start-session --region ${var.region} --target ${aws_instance.runner[0].id}" : null
}
output "dashboard_url" {
  description = "PC browser URL after opening an SSM tunnel; available only while k6 is running."
  value       = var.runner_enabled ? "http://127.0.0.1:5665" : null
}
output "dashboard_tunnel_command" {
  description = "Run in PowerShell from stacks/12-k6; optionally append -Profile with your local AWS profile. Starts a tunnel only."
  value       = var.runner_enabled ? ".\\Start-K6Dashboard.ps1 -InstanceId ${aws_instance.runner[0].id} -Region ${var.region} -AccountId ${var.account_id} -DocumentName ${aws_ssm_document.dashboard.name}" : null
}
output "dashboard_connection" {
  description = "Share this credential-free JSON with the script. It grants no permissions and contains no Terraform state or secrets."
  value = var.runner_enabled ? {
    schema_version = 1
    account_id     = var.account_id
    region         = var.region
    instance_id    = aws_instance.runner[0].id
    document_name  = aws_ssm_document.dashboard.name
    remote_port    = 5665
  } : null
}
output "dashboard_viewer_policy_arn" {
  value = var.runner_enabled ? aws_iam_policy.dashboard_viewer[0].arn : null
}
output "dashboard_viewer_policy_json" {
  description = "For administrator review/export; attachments remain opt-in."
  value       = var.runner_enabled ? aws_iam_policy.dashboard_viewer[0].policy : null
}
output "manual_run_document" { value = aws_ssm_document.run.name }
output "results_bucket" { value = aws_s3_bucket.results.id }
output "dedicated_vpc_id" { value = aws_vpc.runner.id }
output "bootstrap_script" {
  description = "Secret-free bootstrap; provided for local mock/render validation."
  value       = local.bootstrap
  sensitive   = true
}
