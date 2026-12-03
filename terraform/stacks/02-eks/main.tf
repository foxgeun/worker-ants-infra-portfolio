locals {
  region       = "ap-northeast-2"
  cluster_name = "${var.project_name}-${var.environment}"

  tags = merge({
    Project     = var.project_name
    Environment = var.environment
    ManagedBy   = "Terraform"
  }, var.tags)
}
data "aws_vpc" "eks_vpc" {
  id = local.network_handoff.vpc_id
}


data "terraform_remote_state" "network" {
  backend = "s3"

  config = {
    bucket  = var.state_bucket
    key     = var.network_state_key
    region  = local.region
    encrypt = true
  }
}

locals {
  network_handoff     = try(data.terraform_remote_state.network.outputs.handoff, null)
  app_subnets_by_zone = try({ for zone_key in ["a", "c"] : zone_key => local.network_handoff.zones[zone_key].app_subnet_id }, {})
  app_subnet_ids      = values(local.app_subnets_by_zone)

  admin_access_entries = {
    for arn in toset(var.admin_role_arns) : "admin-${substr(sha1(arn), 0, 12)}" => {
      principal_arn = arn
      policy_associations = {
        cluster_admin = {
          policy_arn = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
          access_scope = {
            type = "cluster"
          }
        }
      }
    }
  }

  viewer_access_entries = {
    for arn in toset(var.viewer_role_arns) : "viewer-${substr(sha1(arn), 0, 12)}" => {
      principal_arn = arn
      policy_associations = {
        app_view = {
          policy_arn = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSViewPolicy"
          access_scope = {
            type       = "namespace"
            namespaces = ["app"]
          }
        }
      }
    }
  }
}

resource "terraform_data" "network_contract" {
  input = local.network_handoff

  lifecycle {
    precondition {
      condition     = try(local.network_handoff.name == local.cluster_name, false)
      error_message = "The network handoff name must match ${local.cluster_name}."
    }

    precondition {
      condition     = try(local.network_handoff.region == local.region, false)
      error_message = "The network handoff region must be ap-northeast-2."
    }

    precondition {
      condition     = try(length(local.app_subnets_by_zone) == 2 && alltrue([for subnet_id in values(local.app_subnets_by_zone) : length(subnet_id) > 0]), false)
      error_message = "The network handoff must include nonempty app_subnet_id values for zones a and c."
    }
  }
}

module "eks" {
  source                 = "terraform-aws-modules/eks/aws"
  version                = "21.25.0"
  kms_key_administrators = ["arn:aws:iam::${var.account_id}:root"]
  name                   = local.cluster_name
  kubernetes_version     = var.kubernetes_version

  # Keep EKS in Standard mode; this stack does not enable EKS Auto Mode.
  compute_config = {
    enabled = false
  }

  authentication_mode                      = "API"
  enable_cluster_creator_admin_permissions = false

  endpoint_private_access      = true
  endpoint_public_access       = var.endpoint_public_access
  endpoint_public_access_cidrs = var.endpoint_public_access ? var.admin_public_access_cidrs : []

  vpc_id     = local.network_handoff.vpc_id
  subnet_ids = local.app_subnet_ids

  enabled_log_types                      = ["api", "audit", "authenticator", "controllerManager", "scheduler"]
  create_cloudwatch_log_group            = true
  cloudwatch_log_group_retention_in_days = 14

  addons = {
    vpc-cni = {
      before_compute = true
      most_recent    = false
      addon_version  = lookup(var.addon_version_overrides, "vpc-cni", null)
      # The /24 app subnets cannot afford a full warm ENI on every node.
      # Keep a small IP buffer; these are pool targets, not Pod-count limits.
      configuration_values = jsonencode({
        env = {
          ENABLE_PREFIX_DELEGATION = "false"
          MINIMUM_IP_TARGET        = "10"
          WARM_IP_TARGET           = "3"
        }
      })
    }
    eks-pod-identity-agent = {
      before_compute = true
      most_recent    = false
      addon_version  = lookup(var.addon_version_overrides, "eks-pod-identity-agent", null)
    }
    coredns = {
      most_recent   = false
      addon_version = lookup(var.addon_version_overrides, "coredns", null)
    }
    kube-proxy = {
      most_recent   = false
      addon_version = lookup(var.addon_version_overrides, "kube-proxy", null)
    }
  }

  access_entries = merge(local.admin_access_entries, local.viewer_access_entries)

  node_security_group_tags = {
    "karpenter.sh/discovery" = local.cluster_name
  }

  # The Istio webhook Service listens on 443 but forwards to istiod:15017.
  # EKS control-plane ENIs must reach that Pod port for injection/validation.
  node_security_group_additional_rules = {
    ingress_istio_webhook = {
      description                   = "EKS control plane to Istio admission webhook"
      protocol                      = "tcp"
      from_port                     = 15017
      to_port                       = 15017
      type                          = "ingress"
      source_cluster_security_group = true
    }
    ingress_alb_nodeport = {
      description = "Allow NodePort traffic from VPC (ALB to Worker Nodes)"
      protocol    = "tcp"
      from_port   = 30000
      to_port     = 32767
      type        = "ingress"
      cidr_blocks = [data.aws_vpc.eks_vpc.cidr_block] # ✅ 이렇게 수정해 주세요.
    }
  }

  eks_managed_node_groups = {
    for zone_key, subnet_id in local.app_subnets_by_zone : "system-${zone_key}" => {
      name           = "${local.cluster_name}-system-${zone_key}"
      subnet_ids     = [subnet_id]
      ami_type       = "AL2023_x86_64_STANDARD"
      capacity_type  = "ON_DEMAND"
      instance_types = var.system_node_instance_types
      min_size       = 1
      desired_size   = 1
      max_size       = 2
      labels         = { workload = "system" }

      # No taints: tainting the only bootstrap nodes can deadlock cluster add-ons.
      # Application workloads must target a Karpenter NodePool rather than this group.
      create_launch_template   = true
      iam_role_use_name_prefix = false
      metadata_options = {
        http_endpoint = "enabled"
        http_tokens   = "required"
      }
    }
  }

  tags = local.tags
  # network_contract validates the known remote-state inputs during planning.
  # A module-wide depends_on defers identity data sources until apply and makes
  # the managed-node-group module's partition/account count expressions unknown.
}

module "karpenter" {
  source  = "terraform-aws-modules/eks/aws//modules/karpenter"
  version = "21.25.0"

  cluster_name = module.eks.cluster_name
  region       = local.region

  create_pod_identity_association = true
  namespace                       = "kube-system"
  service_account                 = "karpenter"

  # Names are fixed and cluster-prefixed to keep IAM resources unique per cluster.
  iam_role_name              = "${local.cluster_name}-karpenter-controller"
  iam_role_use_name_prefix   = false
  iam_policy_name            = "${local.cluster_name}-karpenter-controller"
  iam_policy_use_name_prefix = false
  # This module's generated policy exceeds the managed-policy 6,144-character
  # limit for this deployment. Role inline policies allow 10,240 characters.
  enable_inline_policy = true

  create_node_iam_role          = true
  node_iam_role_name            = "${local.cluster_name}-karpenter-node"
  node_iam_role_use_name_prefix = false
  create_access_entry           = true
  create_instance_profile       = false

  # Creates the interruption SQS queue and its EventBridge rules. The module's
  # generated controller policy remains scoped to this cluster.
  enable_spot_termination = true
  queue_name              = "${local.cluster_name}-karpenter-interruptions"
  # The module adds up to 20 characters plus a 26-character unique suffix.
  # Keep complete EventBridge rule names within its 64-character limit.
  rule_name_prefix = "${substr(local.cluster_name, 0, 10)}-${substr(sha1(local.cluster_name), 0, 6)}"

  tags = local.tags
}

# 1. 팀원 IAM 계정을 EKS 액세스 항목에 등록
resource "aws_eks_access_entry" "team_access" {
  for_each = toset(var.team_iam_arns)

  cluster_name  = module.eks.cluster_name
  principal_arn = each.value
  type          = "STANDARD"
}

# 2. 등록된 팀원에게 클러스터 관리자 권한 부여
resource "aws_eks_access_policy_association" "team_policy" {
  for_each = toset(var.team_iam_arns)

  cluster_name  = module.eks.cluster_name
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
  principal_arn = each.value

  access_scope {
    type = "cluster"
  }

  depends_on = [aws_eks_access_entry.team_access]
}

# ALB Controller용 IAM Role (IRSA) 생성
module "load_balancer_controller_irsa_role" {
  source = "../../modules/iam-role-for-service-accounts-eks"

  role_name                              = "${local.cluster_name}-alb-controller"
  attach_load_balancer_controller_policy = true

  oidc_providers = {
    ex = {
      provider_arn               = module.eks.oidc_provider_arn
      namespace_service_accounts = ["kube-system:aws-load-balancer-controller"]
    }
  }

  tags = local.tags
}

# 현재 AWS 계정 정보를 가져오기 위한 Data Source 선언 (추가 필요)
data "aws_caller_identity" "current" {}

# 산출물 전달을 위한 출력(Output) 추가
output "alb_controller_iam_role_arn" {
  description = "ALB Controller IAM Role ARN (EKS 파트 전달용)"
  value       = module.load_balancer_controller_irsa_role.iam_role_arn
}

# 1. 베스천 Role 출입증 등록 (Access Entry)
resource "aws_eks_access_entry" "bastion_access" {
  # 수정됨: aws_eks_cluster.this.name -> module.eks.cluster_name
  cluster_name  = module.eks.cluster_name
  principal_arn = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/bastion-eks-access-role"
  type          = "STANDARD"
}

# 2. 출입증에 최고 관리자(Cluster Admin) 권한 부여
resource "aws_eks_access_policy_association" "bastion_admin" {
  # 수정됨: aws_eks_cluster.this.name -> module.eks.cluster_name
  cluster_name  = module.eks.cluster_name
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
  principal_arn = aws_eks_access_entry.bastion_access.principal_arn

  access_scope {
    type = "cluster"
  }
}




resource "helm_release" "external_dns" {
  count      = var.enable_external_dns ? 1 : 0
  name       = "external-dns"
  repository = "https://kubernetes-sigs.github.io/external-dns/"
  chart      = "external-dns"
  version    = "1.23.0"
  namespace  = "kube-system"
  # On a rebuild, run-all restores the retained Secret after the bastion exists.
  # Do not deadlock infrastructure creation while waiting for that later step.
  wait = false

  values = [
    yamlencode({
      provider      = "cloudflare"
      policy        = "sync"
      logLevel      = "debug"
      domainFilters = ["ondoshop.site"]
      txtOwnerId    = "default"
      # A separate label keeps ownership TXT records inside the apex domain.
      txtPrefix = "%%{record_type}."
      env = [
        {
          name = "CF_API_TOKEN"
          valueFrom = {
            secretKeyRef = {
              name = "cloudflare-api-token"
              key  = "api-token"
            }
          }
        }
      ]
      extraArgs = [
        "--cloudflare-proxied"
      ]
    })
  ]
}
