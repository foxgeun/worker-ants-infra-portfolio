locals {
  region = "ap-northeast-2"
  name   = "${var.project_name}-${var.environment}"
  tags = {
    Project     = var.project_name
    Environment = var.environment
    ManagedBy   = "Terraform"
    Lifecycle   = "disposable-dev"
  }
  network = data.terraform_remote_state.network.outputs.handoff
  eks     = data.terraform_remote_state.eks.outputs.handoff
}

provider "aws" {
  region              = local.region
  allowed_account_ids = [var.account_id]
  default_tags { tags = local.tags }
}

# Create after network/EKS; destroy before EKS/network. Dev data is disposable.
data "terraform_remote_state" "network" {
  backend = "s3"
  config = {
    bucket  = var.state_bucket
    key     = var.network_state_key
    region  = local.region
    encrypt = true
  }
}

data "terraform_remote_state" "eks" {
  backend = "s3"
  config = {
    bucket  = var.state_bucket
    key     = var.eks_state_key
    region  = local.region
    encrypt = true
  }
}

data "aws_security_group" "eks_nodes" {
  id = local.eks.node_security_group_id
}

resource "terraform_data" "network_contract" {
  input = local.network
  lifecycle {
    precondition {
      condition     = local.eks.cluster_name == local.name && local.eks.region == local.region && data.aws_security_group.eks_nodes.vpc_id == local.network.vpc_id
      error_message = "EKS and its node security group must belong to the current Seoul project VPC."
    }
    precondition {
      condition     = local.network.name == local.name && local.network.region == local.region
      error_message = "The database must use the matching project's Seoul network."
    }
    precondition {
      condition = alltrue([for key in ["a", "c"] :
        can(regex("^subnet-", local.network.zones[key].data_subnet_id)) &&
        can(cidrnetmask(local.network.zones[key].app_cidr)) &&
        try(tonumber(split("/", local.network.zones[key].app_cidr)[1]) >= 24, false)
      ])
      error_message = "Both private data subnets and narrow App subnet CIDRs are required."
    }
  }
}

resource "aws_db_subnet_group" "this" {
  name        = "${local.name}-postgresql"
  description = "Development PostgreSQL in private data subnets"
  subnet_ids  = [for key in ["a", "c"] : local.network.zones[key].data_subnet_id]
  depends_on  = [terraform_data.network_contract]
}

resource "aws_security_group" "this" {
  name        = "${local.name}-postgresql"
  description = "PostgreSQL from EKS nodes only"
  vpc_id      = local.network.vpc_id
  # No outbound connections are required by this PostgreSQL workload.
  egress     = []
  depends_on = [terraform_data.network_contract]
}

resource "aws_vpc_security_group_ingress_rule" "application" {
  security_group_id            = aws_security_group.this.id
  description                  = "PostgreSQL from current EKS node SG; TLS and SQL auth required"
  referenced_security_group_id = data.aws_security_group.eks_nodes.id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}

resource "aws_db_parameter_group" "this" {
  name   = "${local.name}-postgresql17"
  family = "postgres17"
  parameter {
    name         = "rds.force_ssl"
    value        = "1"
    apply_method = "pending-reboot"
  }
  lifecycle { create_before_destroy = true }
}

resource "aws_db_instance" "this" {
  identifier             = "${local.name}-postgresql"
  engine                 = "postgres"
  engine_version         = var.engine_version
  instance_class         = var.instance_class
  allocated_storage      = var.allocated_storage
  storage_type           = "gp3"
  storage_encrypted      = true
  db_name                = var.database_name
  username               = "postgres"
  password_wo            = var.db_password
  password_wo_version    = var.db_password_version
  port                   = 5432
  multi_az               = var.multi_az
  availability_zone      = var.multi_az ? null : local.network.zones[var.availability_zone_key].az
  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [aws_security_group.this.id]
  parameter_group_name   = aws_db_parameter_group.this.name
  publicly_accessible    = false
  # Protect the running dev DB; explicit deletion still clears RDS backups.
  # 0 -> 7 requires downtime, so keep apply_immediately=false below.
  backup_retention_period         = 7
  backup_window                   = "18:00-18:30"
  maintenance_window              = "sun:19:00-sun:19:30"
  deletion_protection             = false
  skip_final_snapshot             = true
  delete_automated_backups        = true
  copy_tags_to_snapshot           = true
  auto_minor_version_upgrade      = true
  allow_major_version_upgrade     = false
  apply_immediately               = false
  performance_insights_enabled    = false
  monitoring_interval             = 0
  enabled_cloudwatch_logs_exports = ["postgresql"]
  depends_on                      = [aws_vpc_security_group_ingress_rule.application, aws_cloudwatch_log_group.postgresql]
}

resource "aws_cloudwatch_log_group" "postgresql" {
  name              = "/aws/rds/instance/${local.name}-postgresql/postgresql"
  retention_in_days = 7
}
