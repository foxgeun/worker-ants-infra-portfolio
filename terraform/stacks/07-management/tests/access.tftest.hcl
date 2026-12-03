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

run "management_boundaries" {
  command = plan
  assert {
    condition = (
      aws_instance.management.metadata_options[0].http_tokens == "required" &&
      aws_instance.management.root_block_device[0].encrypted &&
      aws_instance.management.credit_specification[0].cpu_credits == "standard" &&
      aws_instance.management.subnet_id == "subnet-0123456789abcdef0"
    )
    error_message = "Management host requires encrypted storage, IMDSv2 and the existing public subnet."
  }
  assert {
    condition = (
      alltrue([for rule in aws_vpc_security_group_ingress_rule.ssh : rule.from_port == 22 && rule.to_port == 22 && contains(var.ssh_allowed_cidrs, rule.cidr_ipv4)]) &&
      length(aws_vpc_security_group_ingress_rule.ssh) == length(var.ssh_allowed_cidrs) &&
      aws_vpc_security_group_ingress_rule.eks_api.from_port == 443 &&
      aws_vpc_security_group_ingress_rule.eks_api.security_group_id == "sg-0123456789abcdef0" &&
      aws_iam_role_policy_attachment.ssm.policy_arn == "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
    )
    error_message = "SSH must use port 22, EKS API access the private cluster security group, and the role retain its SSM attachment."
  }
}

run "reject_open_ssh" {
  command = plan
  variables { ssh_allowed_cidrs = ["0.0.0.0/0"] }
  expect_failures = [var.ssh_allowed_cidrs]
}

run "reject_other_project" {
  command = plan
  override_data {
    target = data.terraform_remote_state.eks
    values = { outputs = { handoff = { cluster_name = "another-dev", region = "ap-northeast-2", endpoint = "https://example.eks.amazonaws.com" } } }
  }
  expect_failures = [terraform_data.contract]
}

run "reject_different_vpc" {
  command = plan
  override_data {
    target = data.aws_eks_cluster.existing
    values = { version = "1.31", identity = [{ oidc = [{ issuer = "https://oidc.eks.ap-northeast-2.amazonaws.com/id/TEST" }] }], vpc_config = [{ vpc_id = "vpc-abcdef01234567890", endpoint_private_access = true, cluster_security_group_id = "sg-0123456789abcdef0", subnet_ids = ["subnet-0123456789abcdef0"] }] }
  }
  expect_failures = [terraform_data.contract]
}
