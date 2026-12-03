mock_provider "aws" {}

variables {
  account_id      = "123456789012"
  target_base_url = "https://load-test.example.com"
}

run "runner_is_opt_in" {
  command = plan

  assert {
    condition     = length(aws_instance.runner) == 0 && output.dashboard_connection == null
    error_message = "The default plan must not create an EC2 runner or advertise a connection."
  }
  assert {
    condition     = aws_s3_bucket.results.force_destroy == false && aws_s3_bucket_public_access_block.results.block_public_policy
    error_message = "Keep results private and protect a populated bucket from automatic deletion."
  }
}

run "runner_uses_fixed_dashboard_port_and_no_inbound_rules" {
  command = plan

  variables {
    runner_enabled = true
  }

  assert {
    condition     = length(aws_security_group.runner.ingress) == 0 && aws_instance.runner[0].metadata_options[0].http_tokens == "required"
    error_message = "An opt-in runner must use IMDSv2 with no inbound rules."
  }
  assert {
    condition     = jsondecode(aws_ssm_document.dashboard.content).properties.portNumber == "5665" && length(aws_iam_user_policy_attachment.dashboard_viewers) == 0
    error_message = "The viewer document must fix the remote port and grant no users access by default."
  }
}
