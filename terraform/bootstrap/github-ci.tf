variable "create_github_ci" {
  description = "Retain main-branch GitHub OIDC access for publishing project images."
  type        = bool
  default     = false
}

resource "aws_iam_openid_connect_provider" "github" {
  count          = var.create_github_ci ? 1 : 0
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
  lifecycle { prevent_destroy = true }
}

resource "aws_iam_role" "github_ci" {
  count = var.create_github_ci ? 1 : 0
  name  = "${var.project_name}-${var.environment}-github-ecr-publish"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRoleWithWebIdentity"
      Principal = { Federated = aws_iam_openid_connect_provider.github[0].arn }
      Condition = { StringEquals = {
        "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
        # This repository was created after GitHub's July 2026 immutable-sub rollout.
        "token.actions.githubusercontent.com:sub" = "repo:worker-ants-ktcloud@318458415/3rd_project@1375417074:ref:refs/heads/main"
      } }
    }]
  })
  lifecycle { prevent_destroy = true }
}

resource "aws_iam_role_policy" "github_ci_ecr" {
  count = var.create_github_ci ? 1 : 0
  name  = "publish-project-images"
  role  = aws_iam_role.github_ci[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["ecr:GetAuthorizationToken"], Resource = "*" },
      {
        Effect = "Allow"
        Action = [
          "ecr:BatchCheckLayerAvailability", "ecr:BatchGetImage", "ecr:CompleteLayerUpload",
          "ecr:DescribeImages", "ecr:DescribeRepositories", "ecr:GetDownloadUrlForLayer",
          "ecr:InitiateLayerUpload", "ecr:ListImages", "ecr:PutImage", "ecr:UploadLayerPart"
        ]
        Resource = [for repository in ["ant-ai", "ant-backend", "ant-frontend"] : "arn:aws:ecr:ap-northeast-2:${var.account_id}:repository/${repository}"]
      }
    ]
  })
}

output "github_ci_role_arn" {
  value = try(aws_iam_role.github_ci[0].arn, null)
}
