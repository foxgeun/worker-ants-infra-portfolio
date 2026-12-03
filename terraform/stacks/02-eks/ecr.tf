# stacks/02-eks/ecr.tf

locals {
  ecr_repos = ["ant-backend", "ant-frontend", "ant-ai"]
}

// Existing image storage belongs to the retained 11-container-registry stack.
// The one-click guard blocks this forget operation until the separately
// reviewed ownership migration has completed. Never delete the old objects.
removed {
  from = aws_ecr_repository.app_repos
  lifecycle {
    destroy = false
  }
}

data "aws_ecr_repository" "app_repos" {
  for_each = toset(local.ecr_repos)
  name     = each.key
}

output "ecr_repository_urls" {
  description = "보존용 스택에서 관리하는 기존 ECR 레포지토리 URL 목록"
  value = {
    for repo in local.ecr_repos : repo => data.aws_ecr_repository.app_repos[repo].repository_url
  }
}
