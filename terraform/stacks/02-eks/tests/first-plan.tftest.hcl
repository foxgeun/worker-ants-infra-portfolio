# Exercise the complete module graph without AWS calls, including first apply.
mock_provider "helm" {}
mock_provider "aws" {
  mock_data "aws_vpc" {
    defaults = { cidr_block = "10.0.0.0/16" }
  }
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012", arn = "arn:aws:iam::123456789012:role/test-admin", user_id = "test" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws", dns_suffix = "amazonaws.com", reverse_dns_prefix = "com.amazonaws" }
  }
  mock_data "aws_iam_session_context" {
    defaults = { issuer_arn = "arn:aws:iam::123456789012:role/test-admin" }
  }
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
}

override_data {
  target = data.terraform_remote_state.network
  values = {
    outputs = {
      handoff = {
        name = "test-dev", region = "ap-northeast-2", vpc_id = "vpc-0123456789abcdef0"
        zones = {
          a = { app_subnet_id = "subnet-0123456789abcdef0" }
          c = { app_subnet_id = "subnet-0123456789abcdef1" }
        }
      }
    }
  }
}

run "first_plan_resolves_identity_before_node_group_counts" {
  command = plan
  variables {
    account_id                = "123456789012"
    project_name              = "test"
    environment               = "dev"
    state_bucket              = "test-state-123456789012"
    kubernetes_version        = "1.35"
    admin_public_access_cidrs = ["203.0.113.10/32"]
    admin_role_arns           = ["arn:aws:iam::123456789012:role/test-admin"]
  }
  assert {
    condition     = length(helm_release.external_dns) == 0
    error_message = "Staged target infrastructure must not write to the shared DNS zone."
  }
  assert {
    condition     = output.handoff.cluster_name == "test-dev" && length(output.handoff.subnet_ids) == 2
    error_message = "The complete EKS graph must plan on the first run without targeted intermediate applies."
  }
  assert {
    condition     = toset(keys(output.ecr_repository_urls)) == toset(["ant-backend", "ant-frontend", "ant-ai"])
    error_message = "EKS must preserve the three existing repository URL outputs after ECR ownership is separated."
  }
}

run "rejects_network_from_another_project" {
  command = plan
  variables {
    account_id                = "123456789012"
    project_name              = "other"
    environment               = "dev"
    state_bucket              = "test-state-123456789012"
    kubernetes_version        = "1.35"
    admin_public_access_cidrs = ["203.0.113.10/32"]
    admin_role_arns           = ["arn:aws:iam::123456789012:role/test-admin"]
  }
  expect_failures = [terraform_data.network_contract]
}
