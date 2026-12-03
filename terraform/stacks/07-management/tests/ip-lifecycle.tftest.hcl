mock_provider "aws" {
  mock_resource "aws_iam_policy" {
    defaults = { arn = "arn:aws:iam::123456789012:policy/test-eks-describe" }
  }
  # Restore must reuse the exact address retained for the team.
  mock_data "aws_eip" {
    defaults = { id = "eipalloc-093fad2778db17934", public_ip = "x.x.x.x" }
  }
  mock_resource "aws_eip" {
    defaults = { id = "eipalloc-managed", public_ip = "203.0.113.25" }
  }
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
  management_eip_allocation_id = "eipalloc-093fad2778db17934"
  account_id        = "123456789012"
  project_name      = "commerce"
  environment       = "dev"
  state_bucket      = "example-state-bucket"
  ami_id            = "ami-0123456789abcdef0"
  ssh_public_key    = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestOnly"
  ssh_allowed_cidrs = ["203.0.113.10/32"]
  aws_cli_sha256    = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
}

# All AWS calls are mocked, including apply and automatic destroy cleanup.
run "reuse_retained_bastion_address" {
  command = apply
  variables { install_kafka_on_boot = false }
  assert {
    condition = (
      aws_eip_association.management.allocation_id == "eipalloc-093fad2778db17934" &&
      aws_eip_association.management.instance_id == aws_instance.management.id &&
      output.handoff.public_ip == "x.x.x.x"
    )
    error_message = "Restore must connect and publish the retained team address, not allocate another IP."
  }
}
