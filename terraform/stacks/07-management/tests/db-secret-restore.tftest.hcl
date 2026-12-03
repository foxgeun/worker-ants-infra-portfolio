mock_provider "aws" {
  mock_data "aws_eks_cluster" {
    defaults = {
      version    = "1.35"
      identity   = [{ oidc = [{ issuer = "https://oidc.eks.ap-northeast-2.amazonaws.com/id/TEST" }] }]
      vpc_config = [{ vpc_id = "vpc-0123456789abcdef0", endpoint_private_access = true, cluster_security_group_id = "sg-0123456789abcdef0", subnet_ids = ["subnet-0123456789abcdef0"] }]
    }
  }
  mock_data "aws_iam_instance_profile" {
    defaults = { role_name = "bastion-eks-access-role" }
  }
}

override_data {
  target = data.terraform_remote_state.network
  values = { outputs = { handoff = {
    name  = "worker-ants-dev", region = "ap-northeast-2", vpc_id = "vpc-0123456789abcdef0"
    zones = { a = { public_subnet_id = "subnet-0123456789abcdef0" } }
  } } }
}

override_data {
  target = data.terraform_remote_state.eks
  values = { outputs = { handoff = {
    cluster_name = "worker-ants-dev", region = "ap-northeast-2", endpoint = "https://example.eks.amazonaws.com"
  } } }
}

variables {
  management_eip_allocation_id = "eipalloc-0123456789abcdef0"
  account_id                   = "123456789012"
  project_name                 = "worker-ants"
  environment                  = "dev"
  state_bucket                 = "example-state-bucket"
  ami_id                       = "ami-0123456789abcdef0"
  ssh_public_key               = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestOnly"
  ssh_allowed_cidrs            = ["203.0.113.10/32"]
  aws_cli_sha256               = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  kubectl_version              = "1.35.0"
}

run "restore_permission_boundaries" {
  command = plan
  assert {
    condition = (
      aws_iam_role_policy.redis_secret_restore.role == "bastion-eks-access-role" &&
      jsondecode(aws_iam_role_policy.redis_secret_restore.policy) == {
        Version = "2012-10-17"
        Statement = [
          {
            Sid      = "DescribeRateLimitRedis"
            Effect   = "Allow"
            Action   = ["elasticache:DescribeCacheClusters"]
            Resource = "arn:aws:elasticache:ap-northeast-2:123456789012:cluster:worker-ants-dev-redis"
          },
          {
            Sid      = "DescribeRateLimitRedisVpc"
            Effect   = "Allow"
            Action   = ["elasticache:DescribeCacheSubnetGroups"]
            Resource = "arn:aws:elasticache:ap-northeast-2:123456789012:subnetgroup:worker-ants-dev-redis-subnet-group"
          }
        ]
      }
    )
    error_message = "Redis recovery may only describe its exact cache and subnet group; no write or wildcard permissions."
  }
  assert {
    condition = (
      aws_iam_role_policy.runtime_secret_restore.role == "bastion-eks-access-role" &&
      jsondecode(aws_iam_role_policy.runtime_secret_restore.policy) == {
        Version = "2012-10-17"
        Statement = [{
          Sid      = "ReadRetainedRuntimeCredentials"
          Effect   = "Allow"
          Action   = ["ssm:GetParameter"]
          Resource = "arn:aws:ssm:ap-northeast-2:123456789012:parameter/worker-ants/dev/runtime-secrets"
        }]
      }
    )
    error_message = "Runtime restore may only read its exact retained parameter; no write or wildcard permission."
  }
  assert {
    condition = (
      aws_iam_role_policy.db_secret_restore.role == "bastion-eks-access-role" &&
      jsondecode(aws_iam_role_policy.db_secret_restore.policy) == {
        Version = "2012-10-17"
        Statement = [
          {
            Sid      = "DescribeBackendDatabase"
            Effect   = "Allow"
            Action   = ["rds:DescribeDBInstances"]
            Resource = "arn:aws:rds:ap-northeast-2:123456789012:db:worker-ants-dev-postgresql"
          },
          {
            Sid      = "ReadRetainedBackendCredentials"
            Effect   = "Allow"
            Action   = ["ssm:GetParameter"]
            Resource = "arn:aws:ssm:ap-northeast-2:123456789012:parameter/worker-ants/dev/postgresql/credentials"
          }
        ]
      }
    )
    error_message = "DB Secret restore may only read the specific project DB and retained credentials; no write or wildcard permissions."
  }
}
