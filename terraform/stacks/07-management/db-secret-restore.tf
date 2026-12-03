# Linux init discovers current DB metadata and restores only the retained pair.
# This does not grant DB creation, password changes or Parameter Store writes.
resource "aws_iam_role_policy" "db_secret_restore" {
  name = "${local.name}-db-secret-restore"
  role = data.aws_iam_role.management.name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "DescribeBackendDatabase"
        Effect   = "Allow"
        Action   = ["rds:DescribeDBInstances"]
        Resource = "arn:aws:rds:ap-northeast-2:${var.account_id}:db:${local.name}-postgresql"
      },
      {
        Sid      = "ReadRetainedBackendCredentials"
        Effect   = "Allow"
        Action   = ["ssm:GetParameter"]
        Resource = "arn:aws:ssm:ap-northeast-2:${var.account_id}:parameter/${var.project_name}/${var.environment}/postgresql/credentials"
      }
    ]
  })
}
