# Retained SecureString values are enrolled outside the rebuildable Terraform
# state. Destroy removes this reader policy, not the credential parameter.
resource "aws_iam_role_policy" "runtime_secret_restore" {
  name = "${local.name}-runtime-secret-restore"
  role = data.aws_iam_role.management.name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid      = "ReadRetainedRuntimeCredentials"
      Effect   = "Allow"
      Action   = ["ssm:GetParameter"]
      Resource = "arn:aws:ssm:ap-northeast-2:${var.account_id}:parameter/${var.project_name}/${var.environment}/runtime-secrets"
    }]
  })
}
