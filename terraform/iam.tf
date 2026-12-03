# EC2가 이 역할을 사용할 수 있도록 허용하는 신뢰 정책
data "aws_iam_policy_document" "ec2_assume_role" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

# IAM Role 생성
resource "aws_iam_role" "bastion_role" {
  name               = "bastion-eks-access-role"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume_role.json
}

# EKS 관련 권한 부여 (개발/테스트 환경이므로 편의상 Admin 권한이나 EKS 관리 권한을 부여)
resource "aws_iam_role_policy_attachment" "bastion_eks_admin" {
  role = aws_iam_role.bastion_role.name
  # 실무에서는 최소 권한을 주지만, 빠른 프로젝트 진행을 위해 EKS 관련 전체 권한을 줍니다.
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

# EC2 인스턴스에 붙이기 위한 Instance Profile 생성
resource "aws_iam_instance_profile" "bastion_profile" {
  name = "bastion-eks-profile"
  role = aws_iam_role.bastion_role.name
}
