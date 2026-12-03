mock_provider "aws" {
  mock_data "aws_eks_cluster" {
    defaults = {
      version    = "1.31"
      identity   = [{ oidc = [{ issuer = "https://oidc.eks.ap-northeast-2.amazonaws.com/id/TEST" }] }]
      vpc_config = [{ vpc_id = "vpc-0123456789abcdef0", endpoint_private_access = true, cluster_security_group_id = "sg-0123456789abcdef0", subnet_ids = ["subnet-0123456789abcdef0"] }]
    }
  }
}

override_data {
  target = data.terraform_remote_state.network
  values = { outputs = { handoff = {
    name  = "commerce-dev", region = "ap-northeast-2", vpc_id = "vpc-0123456789abcdef0"
    zones = { a = { public_subnet_id = "subnet-0123456789abcdef0" } }
  } } }
}

override_data {
  target = data.terraform_remote_state.eks
  values = { outputs = { handoff = {
    cluster_name = "commerce-dev", region = "ap-northeast-2", endpoint = "https://example.eks.amazonaws.com"
  } } }
}

variables {
  management_eip_allocation_id = "eipalloc-0123456789abcdef0"
  account_id        = "123456789012"
  project_name      = "commerce"
  environment       = "dev"
  state_bucket      = "example-state-bucket"
  ami_id            = "ami-0123456789abcdef0"
  ssh_public_key    = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestOnly"
  ssh_allowed_cidrs = ["203.0.113.10/32"]
  aws_cli_sha256    = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
}

run "base_restore_does_not_install_kafka" {
  command = plan
  variables { install_kafka_on_boot = false }
  assert {
    condition = (
      !strcontains(aws_instance.management.user_data, "kubectl apply -f /home/ubuntu/kafka") &&
      !strcontains(aws_instance.management.user_data, "strimzi-cluster-operator") &&
      !strcontains(aws_instance.management.user_data, "kubectl patch storageclass") &&
      strcontains(aws_instance.management.user_data, "aws eks update-kubeconfig") &&
      strcontains(aws_instance.management.user_data, "commerce-management-ready")
    )
    error_message = "Base restore must prepare access tools without mutating Kafka or its storage class."
  }
}

run "normal_deployment_keeps_legacy_kafka_bootstrap" {
  command = plan
  assert {
    condition     = strcontains(aws_instance.management.user_data, "kubectl apply -f /home/ubuntu/kafka/kafka-ui.yaml")
    error_message = "Normal deployments must keep their existing Kafka bootstrap default."
  }
}

run "kubectl_download_matches_cluster_minor" {
  command = plan
  assert {
    condition = (
      strcontains(aws_instance.management.user_data, "--output kubectl https://dl.k8s.io/release/v1.31.14/bin/linux/amd64/kubectl") &&
      strcontains(aws_instance.management.user_data, "--output kubectl.sha256 https://dl.k8s.io/release/v1.31.14/bin/linux/amd64/kubectl.sha256")
    )
    error_message = "The rendered bootstrap must download the reviewed kubectl and checksum for EKS 1.31."
  }
}

run "reject_kubectl_cluster_minor_mismatch" {
  command = plan
  override_data {
    target = data.aws_eks_cluster.existing
    values = {
      version    = "1.32"
      identity   = [{ oidc = [{ issuer = "https://oidc.eks.ap-northeast-2.amazonaws.com/id/TEST" }] }]
      vpc_config = [{ vpc_id = "vpc-0123456789abcdef0", endpoint_private_access = true, cluster_security_group_id = "sg-0123456789abcdef0", subnet_ids = ["subnet-0123456789abcdef0"] }]
    }
  }
  expect_failures = [terraform_data.contract]
}

run "reviewed_patch_for_another_cluster_minor" {
  command = plan
  variables { kubectl_version = "1.32.13" }
  override_data {
    target = data.aws_eks_cluster.existing
    values = {
      version    = "1.32"
      identity   = [{ oidc = [{ issuer = "https://oidc.eks.ap-northeast-2.amazonaws.com/id/TEST" }] }]
      vpc_config = [{ vpc_id = "vpc-0123456789abcdef0", endpoint_private_access = true, cluster_security_group_id = "sg-0123456789abcdef0", subnet_ids = ["subnet-0123456789abcdef0"] }]
    }
  }
  assert {
    condition = (
      strcontains(aws_instance.management.user_data, "--output kubectl https://dl.k8s.io/release/v1.32.13/bin/linux/amd64/kubectl") &&
      strcontains(aws_instance.management.user_data, "--output kubectl.sha256 https://dl.k8s.io/release/v1.32.13/bin/linux/amd64/kubectl.sha256")
    )
    error_message = "An explicit matching patch must also select the matching checksum."
  }
}

run "reject_invalid_kubectl_version_input" {
  command = plan
  variables { kubectl_version = "v1.31.14" }
  expect_failures = [var.kubectl_version]
}
