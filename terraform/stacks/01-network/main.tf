module "network" {
  source       = "../../modules/network"
  name         = "${var.project_name}-${var.environment}"
  vpc_cidr     = var.vpc_cidr
  subnet_cidrs = var.subnet_cidrs
}

output "handoff" {
  description = "Subnet/route contract for EKS and the data-service owner."
  value       = module.network.handoff
}


# 베스천이 EKS 클러스터 정보를 조회(kubeconfig 생성)할 수 있도록 허용하는 정책
resource "aws_iam_policy" "bastion_eks_policy" {
  name        = "worker-ants-bastion-eks-policy"
  description = "Allow Bastion to describe EKS cluster"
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

# 생성한 정책을 베스천 IAM Role에 연결
resource "aws_iam_role_policy_attachment" "bastion_eks_attach" {
  role       = "bastion-eks-access-role"
  policy_arn = aws_iam_policy.bastion_eks_policy.arn
}
