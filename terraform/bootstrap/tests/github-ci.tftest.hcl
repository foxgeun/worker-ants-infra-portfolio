mock_provider "aws" {}

variables {
  eks_admin_principal_arns = []
  account_id               = "123456789012"
  project_name             = "worker-ants"
  environment              = "dev"
  create_github_ci         = true
}

run "only_main_can_publish_project_images" {
  command = apply
  assert {
    condition = (
      jsondecode(aws_iam_role.github_ci[0].assume_role_policy).Statement[0].Condition.StringEquals == {
        "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
        "token.actions.githubusercontent.com:sub" = "repo:worker-ants-ktcloud@318458415/3rd_project@1375417074:ref:refs/heads/main"
      } &&
      aws_iam_openid_connect_provider.github[0].client_id_list == toset(["sts.amazonaws.com"])
    )
    error_message = "Only this immutable owner/repository identity's main branch and STS audience may use the publishing role."
  }
  assert {
    condition = (
      jsondecode(aws_iam_role_policy.github_ci_ecr[0].policy).Statement[0].Action == ["ecr:GetAuthorizationToken"] &&
      jsondecode(aws_iam_role_policy.github_ci_ecr[0].policy).Statement[1].Resource == [
        "arn:aws:ecr:ap-northeast-2:123456789012:repository/ant-ai",
        "arn:aws:ecr:ap-northeast-2:123456789012:repository/ant-backend",
        "arn:aws:ecr:ap-northeast-2:123456789012:repository/ant-frontend"
      ] &&
      !strcontains(aws_iam_role_policy.github_ci_ecr[0].policy, "ecr:Delete") &&
      !strcontains(aws_iam_role_policy.github_ci_ecr[0].policy, "iam:")
    )
    error_message = "CI may publish/read only the three project repositories, without deletion or IAM administration."
  }
}
