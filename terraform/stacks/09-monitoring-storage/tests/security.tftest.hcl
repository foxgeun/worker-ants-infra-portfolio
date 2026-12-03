mock_provider "aws" {}

variables {
  account_id = "123456789012"
}

override_data {
  target = data.aws_eks_cluster.this
  values = {
    name       = "worker-ants-dev"
    arn        = "arn:aws:eks:ap-northeast-2:123456789012:cluster/worker-ants-dev"
    status     = "ACTIVE"
    identity   = [{ oidc = [{ issuer = "https://oidc.eks.ap-northeast-2.amazonaws.com/id/TEST" }] }]
    vpc_config = [{ vpc_id = "vpc-0123456789abcdef0", subnet_ids = ["subnet-aaa", "subnet-ccc"] }]
  }
}

override_data {
  target = data.aws_iam_openid_connect_provider.this
  values = {
    arn            = "arn:aws:iam::123456789012:oidc-provider/oidc.eks.ap-northeast-2.amazonaws.com/id/TEST"
    url            = "oidc.eks.ap-northeast-2.amazonaws.com/id/TEST"
    client_id_list = ["sts.amazonaws.com"]
  }
}

override_data {
  target = data.aws_vpc_endpoint.s3
  values = {
    id                = "vpce-0123456789abcdef0"
    state             = "available"
    vpc_endpoint_type = "Gateway"
    route_table_ids   = ["rtb-aaa", "rtb-ccc"]
  }
}

override_data {
  target = data.aws_route_table.app["a"]
  values = { id = "rtb-aaa" }
}

override_data {
  target = data.aws_route_table.app["c"]
  values = { id = "rtb-ccc" }
}

run "private_retention_and_isolated_irsa" {
  command = plan

  assert {
    condition     = alltrue([for b in aws_s3_bucket_public_access_block.this : b.block_public_acls && b.block_public_policy && b.ignore_public_acls && b.restrict_public_buckets]) && alltrue([for b in aws_s3_bucket.this : !b.force_destroy])
    error_message = "Both buckets must block public access and refuse forced data deletion."
  }
  assert {
    condition     = alltrue([for b in aws_s3_bucket_lifecycle_configuration.this : one(one(b.rule).expiration).days == 14 && one(b.rule).status == "Enabled"])
    error_message = "Dev logs and traces must expire after 14 days."
  }
  assert {
    condition = alltrue([for name, role in aws_iam_role.this :
      jsondecode(role.assume_role_policy).Statement[0].Action == "sts:AssumeRoleWithWebIdentity" &&
      jsondecode(role.assume_role_policy).Statement[0].Principal.Federated == data.aws_iam_openid_connect_provider.this.arn &&
      jsondecode(role.assume_role_policy).Statement[0].Condition.StringEquals["oidc.eks.ap-northeast-2.amazonaws.com/id/TEST:sub"] == "system:serviceaccount:monitoring:lgtm-${name}" &&
      jsondecode(role.assume_role_policy).Statement[0].Condition.StringEquals["oidc.eks.ap-northeast-2.amazonaws.com/id/TEST:aud"] == "sts.amazonaws.com"
    ])
    error_message = "Only the exact matching service account and STS audience may assume each role."
  }
  assert {
    condition = alltrue([for name, policy in aws_iam_policy.this :
      jsondecode(policy.policy).Statement[0].Resource == "arn:aws:s3:::worker-ants-${name}-data-dev-${var.account_id}" &&
      jsondecode(policy.policy).Statement[0].Action == "s3:ListBucket" &&
      jsondecode(policy.policy).Statement[1].Resource == "arn:aws:s3:::worker-ants-${name}-data-dev-${var.account_id}/*" &&
      toset(jsondecode(policy.policy).Statement[1].Action) == toset(["s3:GetObject", "s3:PutObject", "s3:DeleteObject"])
    ])
    error_message = "Each role must access only its own bucket using the four requested S3 actions."
  }
  assert {
    condition = (
      jsondecode(aws_iam_role.grafana_cloudwatch.assume_role_policy).Statement[0].Principal.Federated == data.aws_iam_openid_connect_provider.this.arn &&
      jsondecode(aws_iam_role.grafana_cloudwatch.assume_role_policy).Statement[0].Condition.StringEquals["oidc.eks.ap-northeast-2.amazonaws.com/id/TEST:sub"] == "system:serviceaccount:monitoring:lgtm-metrics-grafana" &&
      jsondecode(aws_iam_role.grafana_cloudwatch.assume_role_policy).Statement[0].Condition.StringEquals["oidc.eks.ap-northeast-2.amazonaws.com/id/TEST:aud"] == "sts.amazonaws.com" &&
      aws_iam_role_policy_attachment.grafana_cloudwatch_attach.policy_arn == "arn:aws:iam::aws:policy/CloudWatchReadOnlyAccess"
    )
    error_message = "Grafana must use its exact service account, current EKS OIDC and existing CloudWatch read policy."
  }
  assert {
    condition     = try(output.handoff.grafana.service_account == "lgtm-metrics-grafana", false)
    error_message = "Monitoring handoff must include Grafana's service account."
  }
}

run "reject_missing_sts_audience" {
  command = plan
  override_data {
    target = data.aws_iam_openid_connect_provider.this
    values = { client_id_list = ["other.example"] }
  }
  expect_failures = [terraform_data.contract]
}

run "reject_missing_app_endpoint_route" {
  command = plan
  override_data {
    target = data.aws_vpc_endpoint.s3
    values = { state = "available", vpc_endpoint_type = "Gateway", route_table_ids = ["rtb-aaa"] }
  }
  expect_failures = [terraform_data.contract]
}

run "reject_wrong_cluster_account" {
  command = plan
  variables { account_id = "999999999999" }
  expect_failures = [terraform_data.contract]
}

run "reject_production_retention" {
  command = plan
  variables { environment = "prod" }
  expect_failures = [var.environment]
}
