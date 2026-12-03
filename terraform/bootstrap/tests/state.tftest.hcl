mock_provider "aws" {}

variables {
  account_id               = "123456789012"
  project_name             = "infra-project"
  environment              = "dev"
  eks_admin_principal_arns = []
}

run "state_recovery_and_access_controls" {
  command = apply
  assert {
    condition = (
      aws_s3_bucket_versioning.state.versioning_configuration[0].status == "Enabled" &&
      one(aws_s3_bucket_server_side_encryption_configuration.state.rule).apply_server_side_encryption_by_default[0].sse_algorithm == "AES256" &&
      aws_s3_bucket_public_access_block.state.block_public_acls &&
      aws_s3_bucket_public_access_block.state.block_public_policy &&
      aws_s3_bucket_public_access_block.state.ignore_public_acls &&
      aws_s3_bucket_public_access_block.state.restrict_public_buckets &&
      !aws_s3_bucket.state.force_destroy
    )
    error_message = "Shared state must have versioning, encryption and no public access or force deletion."
  }
  assert {
    condition = (
      jsondecode(aws_s3_bucket_policy.state.policy).Statement[0].Effect == "Deny" &&
      jsondecode(aws_s3_bucket_policy.state.policy).Statement[0].Condition.Bool["aws:SecureTransport"] == "false"
    )
    error_message = "State access must require TLS."
  }
}

run "reject_invalid_account" {
  command = plan
  variables { account_id = "wrong-account" }
  expect_failures = [var.account_id]
}

run "eks_admin_role_trusts_only_selected_existing_operator" {
  command = apply
  variables {
    eks_admin_principal_arns = ["arn:aws:iam::123456789012:user/terraform-admin"]
  }
  assert {
    condition = (
      jsondecode(aws_iam_role.eks_admin[0].assume_role_policy).Statement[0].Principal.AWS == ["arn:aws:iam::123456789012:user/terraform-admin"] &&
      jsondecode(aws_iam_role_policy.eks_admin_describe[0].policy).Statement[0].Resource == "arn:aws:eks:ap-northeast-2:123456789012:cluster/infra-project-dev"
    )
    error_message = "Only the selected IAM operator can assume the role, and AWS permission must target this cluster."
  }
}

run "fresh_account_bastion_prerequisites" {
  command = apply
  variables { create_bastion_access = true }
  assert {
    condition = (
      aws_iam_instance_profile.bastion[0].role == aws_iam_role.bastion[0].name &&
      jsondecode(aws_iam_role.bastion[0].assume_role_policy).Statement[0].Principal.Service == "ec2.amazonaws.com" &&
      aws_iam_role_policy_attachment.bastion_cache_inventory[0].policy_arn == "arn:aws:iam::aws:policy/AmazonElastiCacheReadOnlyAccess" &&
      length(aws_eks_access_entry.team_access) == 0
    )
    error_message = "A new account needs its retained EC2 role/profile without depending on an existing EKS cluster."
  }
}
