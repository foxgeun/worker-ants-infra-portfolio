locals {
  name    = "${var.project_name}-${var.environment}"
  network = data.terraform_remote_state.network.outputs.handoff
  eks     = data.terraform_remote_state.eks.outputs.handoff
}

data "terraform_remote_state" "network" {
  backend = "s3"
  config = {
    bucket = var.state_bucket
    key    = var.network_state_key
    region = "ap-northeast-2"
  }
}

data "terraform_remote_state" "eks" {
  backend = "s3"
  config = {
    bucket = var.state_bucket
    key    = var.eks_state_key
    region = "ap-northeast-2"
  }
}

data "aws_eks_cluster" "existing" {
  name = local.eks.cluster_name
}

data "aws_ami" "ubuntu" {
  owners = ["099720109477"]
  filter {
    name   = "image-id"
    values = [var.ami_id]
  }
  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"]
  }
  filter {
    name   = "architecture"
    values = ["x86_64"]
  }
}

resource "terraform_data" "contract" {
  input = { network = local.network.name, eks = local.eks.cluster_name }
  lifecycle {
    precondition {
      condition     = local.network.name == local.name && local.eks.cluster_name == local.name && local.network.region == "ap-northeast-2" && local.eks.region == "ap-northeast-2"
      error_message = "Management host must use this project's Seoul network and EKS state."
    }
    precondition {
      condition     = data.aws_eks_cluster.existing.vpc_config[0].vpc_id == local.network.vpc_id && data.aws_eks_cluster.existing.vpc_config[0].endpoint_private_access
      error_message = "The existing EKS cluster must have a private endpoint in this VPC."
    }
    precondition {
      condition     = join(".", slice(split(".", var.kubectl_version), 0, 2)) == data.aws_eks_cluster.existing.version
      error_message = "kubectl_version must match the existing EKS major/minor; select a reviewed patch version before bootstrapping the bastion."
    }
  }
}

resource "aws_security_group" "management" {
  name = "${local.name}-management"
  # Keep the legacy immutable description to avoid replacing the live group.
  # Actual SSH sources are controlled by ssh_allowed_cidrs below.
  description = "SSH management host; individual operator IPs only"
  vpc_id      = local.network.vpc_id
  tags        = { Name = "${local.name}-management" }
}

resource "aws_vpc_security_group_ingress_rule" "ssh" {
  for_each          = toset(var.ssh_allowed_cidrs)
  security_group_id = aws_security_group.management.id
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = 22
  to_port           = 22
  description       = "SSH from configured team IPv4 sources"
}

resource "aws_vpc_security_group_egress_rule" "outbound" {
  security_group_id = aws_security_group.management.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
  description       = "Package downloads, AWS APIs and private cluster access"
}

resource "aws_vpc_security_group_ingress_rule" "eks_api" {
  security_group_id            = data.aws_eks_cluster.existing.vpc_config[0].cluster_security_group_id
  referenced_security_group_id = aws_security_group.management.id
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  description                  = "Private EKS API from management host"
}

resource "aws_key_pair" "operator" {
  key_name   = "${local.name}-management-operator"
  public_key = trimspace(var.ssh_public_key)
}

# -------------------------------------------------------------------------
# IAM 설정: 이미 AWS에 존재하는 'bastion-eks-profile'을 불러와서 사용 (충돌 방지)
# -------------------------------------------------------------------------

# 1. 수동으로 생성해 둔 IAM 역할 및 인스턴스 프로파일 조회
data "aws_iam_instance_profile" "management" {
  name = "bastion-eks-profile"
}

data "aws_iam_role" "management" {
  name = data.aws_iam_instance_profile.management.role_name # 자동으로 bastion-eks-access-role을 찾아줌!
}

# 2. SSM 관리형 정책 연결
resource "aws_iam_role_policy_attachment" "ssm" {
  role       = data.aws_iam_role.management.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# 3. EKS-Describe-Policy 생성 및 연결 (테라폼으로 관리)
resource "aws_iam_policy" "eks_describe" {
  name        = "EKS-Describe-Policy"
  description = "Policy for EKS describe permissions"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "eks:DescribeCluster",
          "eks:ListClusters"
        ]
        Resource = "*"
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "bastion_eks_describe" {
  role       = data.aws_iam_role.management.name
  policy_arn = aws_iam_policy.eks_describe.arn
}

# 4. EKS 클러스터 기본 정책 연결
resource "aws_iam_role_policy_attachment" "management_eks_admin" {
  role       = data.aws_iam_role.management.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

# -------------------------------------------------------------------------
# 베스천(Management) EC2 인스턴스 및 EKS Access Entry 설정
# -------------------------------------------------------------------------

resource "aws_instance" "management" {
  ami                         = data.aws_ami.ubuntu.id
  instance_type               = "t3.small"
  subnet_id                   = local.network.zones.a.public_subnet_id
  associate_public_ip_address = true
  vpc_security_group_ids      = [aws_security_group.management.id]
  key_name                    = aws_key_pair.operator.key_name

  # 조회한 기존 인스턴스 프로파일 연결
  iam_instance_profile = data.aws_iam_instance_profile.management.name

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
    instance_metadata_tags      = "disabled"
  }
  root_block_device {
    volume_type           = "gp3"
    volume_size           = 20
    encrypted             = true
    delete_on_termination = true
  }
  credit_specification {
    cpu_credits = "standard"
  }
  user_data = templatefile("${path.module}/install-tools.sh.tftpl", {
    aws_cli_sha256        = var.aws_cli_sha256
    install_kafka_on_boot = var.install_kafka_on_boot
    kubectl_version       = var.kubectl_version
  })
  user_data_replace_on_change = true
  tags                        = { Name = "${local.name}-management", Purpose = "Terraform-EKS-SSH-management" }

  # A first-boot template update must not replace the running team bastion.
  # New instances still use the current template; host upgrades are separate.
  lifecycle {
    ignore_changes = [user_data]
  }

  depends_on = [terraform_data.contract, aws_iam_role_policy_attachment.ssm, aws_vpc_security_group_egress_rule.outbound]
}

# 02-eks owns these exact live resources. Forget only the duplicate state
# entries; do not delete the team's existing EKS access or grant new access.
removed {
  from = aws_eks_access_entry.management_access
  lifecycle {
    destroy = false
  }
}

removed {
  from = aws_eks_access_policy_association.management_admin_policy
  lifecycle {
    destroy = false
  }
}

# -------------------------------------------------------------------------
# 배스천 IP: 인프라 삭제 후에도 보관하고 다음 복구 시 재연결
# -------------------------------------------------------------------------

# Account-specific retained allocation; transfer the approved address at cutover.
# Normal infrastructure deletion removes only its association, not the address.
data "aws_eip" "management" {
  id = var.management_eip_allocation_id
}

# 기존 state의 소유권만 제거합니다. 실제 IP나 현재 연결은 삭제하지 않습니다.
removed {
  from = aws_eip.management
  lifecycle {
    destroy = false
  }
}

# 인스턴스 연결은 관리하되, IP 할당 자체는 삭제 대상에 넣지 않습니다.
resource "aws_eip_association" "management" {
  instance_id   = aws_instance.management.id
  allocation_id = data.aws_eip.management.id
}


# 09-monitoring-storage owns the Grafana role and its policy attachment.
# These state-removal declarations never delete the live role or attachment.
# Guarded legacy lifecycle scripts still require owner verification for old duplicate state.
removed {
  from = aws_iam_role.grafana_cloudwatch_role
  lifecycle {
    destroy = false
  }
}

removed {
  from = aws_iam_role_policy_attachment.grafana_cloudwatch_policy
  lifecycle {
    destroy = false
  }
}
