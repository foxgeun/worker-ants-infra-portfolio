mock_provider "aws" {}
variables {
  db_password  = "test-only-password-42"
  account_id   = "123456789012"
  state_bucket = "test-state-bucket"
}
override_data {
  target = data.terraform_remote_state.network
  values = { outputs = { handoff = {
    name = "worker-ants-dev", region = "ap-northeast-2", vpc_id = "vpc-0123456789abcdef0"
    zones = {
      a = { az = "ap-northeast-2a", data_subnet_id = "subnet-0aaaaaaaaaaaaaaa", app_cidr = "10.0.11.0/24" }
      c = { az = "ap-northeast-2c", data_subnet_id = "subnet-0ccccccccccccccc", app_cidr = "10.0.22.0/24" }
  } } } }
}
override_data {
  target = data.terraform_remote_state.eks
  values = { outputs = { handoff = { cluster_name = "worker-ants-dev", region = "ap-northeast-2", node_security_group_id = "sg-0123456789abcdef0", endpoint = "https://test.eks.amazonaws.com" } } }
}
override_data {
  target = data.aws_security_group.eks_nodes
  values = { id = "sg-0123456789abcdef0", vpc_id = "vpc-0123456789abcdef0" }
}
run "disposable_dev_lifecycle" {
  command = plan
  assert {
    condition     = !aws_db_instance.this.deletion_protection && aws_db_instance.this.skip_final_snapshot && aws_db_instance.this.delete_automated_backups
    error_message = "Disposable dev RDS must participate in explicit full destroy."
  }
}
