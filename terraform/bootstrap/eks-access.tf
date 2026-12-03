resource "aws_iam_role" "eks_admin" {
  count                = length(var.eks_admin_principal_arns) > 0 ? 1 : 0
  name                 = "${var.project_name}-${var.environment}-eks-admin"
  description          = "Project EKS operator role; Kubernetes rights are assigned by the EKS stack"
  max_session_duration = 3600
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { AWS = sort(tolist(var.eks_admin_principal_arns)) }
    }]
  })
}

resource "aws_iam_role_policy" "eks_admin_describe" {
  count = length(var.eks_admin_principal_arns) > 0 ? 1 : 0
  name  = "describe-project-cluster"
  role  = aws_iam_role.eks_admin[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["eks:DescribeCluster"]
      Resource = "arn:aws:eks:ap-northeast-2:${var.account_id}:cluster/${var.project_name}-${var.environment}"
    }]
  })
}

output "eks_admin_role_arn" {
  description = "Role ARN consumed by 02-eks; the named IAM operator must assume this role when using kubectl."
  value       = try(aws_iam_role.eks_admin[0].arn, null)
}

# 1. 팀원 IAM 계정을 EKS 액세스 항목에 등록
resource "aws_eks_access_entry" "team_access" {
  for_each = toset(var.team_iam_arns)

  cluster_name  = "worker-ants-dev" # 사용하는 클러스터 이름 변수가 있다면 그걸(var.cluster_name 등) 쓰셔도 됩니다.
  principal_arn = each.value
  type          = "STANDARD"
}

# 2. 등록된 팀원에게 클러스터 관리자 권한 부여
resource "aws_eks_access_policy_association" "team_policy" {
  for_each = toset(var.team_iam_arns)

  cluster_name  = "worker-ants-dev"
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
  principal_arn = each.value

  access_scope {
    type = "cluster"
  }

  depends_on = [aws_eks_access_entry.team_access]
}
