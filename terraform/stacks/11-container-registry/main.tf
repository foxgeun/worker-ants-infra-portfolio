locals {
  account_id = "123456789012"
  region     = "ap-northeast-2"
  ecr_repos  = toset(["ant-backend", "ant-frontend", "ant-ai"])
}

provider "aws" {
  region              = local.region
  allowed_account_ids = [local.account_id]
  default_tags {
    tags = {
      Project     = "worker-ants"
      Environment = "dev"
      ManagedBy   = "Terraform"
    }
  }
}

# Retained independently of EKS/VPC. Intentionally excluded from destroy-all.
# No lifecycle expiry policy: this split does not remove any existing images.
resource "aws_ecr_repository" "app_repos" {
  for_each             = local.ecr_repos
  name                 = each.key
  image_tag_mutability = "MUTABLE"
  force_delete         = false

  lifecycle {
    prevent_destroy = true
  }

  image_scanning_configuration {
    scan_on_push = true
  }
}

output "ecr_repository_urls" {
  value = { for name, repo in aws_ecr_repository.app_repos : name => repo.repository_url }
}
