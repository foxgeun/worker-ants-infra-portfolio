mock_provider "aws" {}
variables {
  db_password  = "test-only-password-42"
  account_id   = "123456789012"
  state_bucket = "test-state-bucket"
}
override_data {
  target = data.terraform_remote_state.network
  values = {
    outputs = {
      handoff = {
        name = "worker-ants-dev", region = "ap-northeast-2", vpc_id = "vpc-0123456789abcdef0"
        zones = {
          a = { az = "ap-northeast-2a", data_subnet_id = "subnet-0aaaaaaaaaaaaaaa", app_cidr = "10.0.11.0/24" }
          c = { az = "ap-northeast-2c", data_subnet_id = "subnet-0ccccccccccccccc", app_cidr = "10.0.22.0/24" }
        }
      }
    }
  }
}
override_data {
  target = data.terraform_remote_state.eks
  values = { outputs = { handoff = {
    cluster_name = "worker-ants-dev", region = "ap-northeast-2", node_security_group_id = "sg-0123456789abcdef0", endpoint = "https://test.eks.amazonaws.com"
  } } }
}
override_data {
  target = data.aws_security_group.eks_nodes
  values = { id = "sg-0123456789abcdef0", vpc_id = "vpc-0123456789abcdef0" }
}
run "private_database_and_disposable_lifecycle" {
  command = plan
  assert {
    condition     = !aws_db_instance.this.publicly_accessible && !aws_db_instance.this.multi_az && aws_db_instance.this.storage_encrypted
    error_message = "Development DB must stay private, encrypted and explicitly Single-AZ."
  }
  assert {
    condition     = aws_db_instance.this.backup_retention_period == 7 && !aws_db_instance.this.apply_immediately
    error_message = "Keep seven days of automated backups and defer disruptive changes to maintenance."
  }
  assert {
    condition     = !aws_db_instance.this.deletion_protection && aws_db_instance.this.skip_final_snapshot && aws_db_instance.this.delete_automated_backups
    error_message = "Explicit dev deletion must retain its existing final-snapshot and backup cleanup policy."
  }
  assert {
    condition     = aws_db_instance.this.manage_master_user_password != true && aws_db_instance.this.password == null && aws_db_instance.this.username == "postgres" && aws_db_instance.this.password_wo_version == 1
    error_message = "Password must be write-only and login must match the approved postgres username."
  }
  assert {
    condition     = aws_vpc_security_group_ingress_rule.application.from_port == 5432 && aws_vpc_security_group_ingress_rule.application.to_port == 5432 && aws_vpc_security_group_ingress_rule.application.referenced_security_group_id == "sg-0123456789abcdef0" && aws_vpc_security_group_ingress_rule.application.cidr_ipv4 == null
    error_message = "Only the current EKS node security group may reach PostgreSQL."
  }
  assert {
    condition     = !output.handoff.network_must_persist && output.handoff.tls_mode == "verify-full" && aws_db_instance.this.db_name == "app"
    error_message = "The disposable handoff must require verified TLS."
  }
}
run "reject_different_project_network" {
  command = plan
  variables { project_name = "another-project" }
  expect_failures = [terraform_data.network_contract]
}
run "reject_unsupported_major_version" {
  command = plan
  variables { engine_version = "18.0" }
  expect_failures = [var.engine_version]
}

run "reject_production" {
  command = plan
  variables { environment = "prod" }
  expect_failures = [var.environment]
}
run "reject_eks_in_previous_vpc" {
  command = plan
  override_data {
    target = data.aws_security_group.eks_nodes
    values = { id = "sg-0123456789abcdef0", vpc_id = "vpc-0fffffffffffffff0" }
  }
  expect_failures = [terraform_data.network_contract]
}

run "multi_az_leaves_placement_to_rds" {
  command = plan
  variables { multi_az = true }
  assert {
    condition     = aws_db_instance.this.multi_az && output.handoff.multi_az
    error_message = "Opting into Multi-AZ must reach both the DB and its handoff."
  }
  assert {
    condition     = length(aws_db_subnet_group.this.subnet_ids) == 2 && !aws_db_instance.this.apply_immediately
    error_message = "Multi-AZ must use both data subnets and keep the maintenance schedule."
  }
}
