# Retained prerequisites for a fresh account; the management stack attaches
# its own SSM/EKS/runtime-secret policies after the cluster exists.
variable "create_bastion_access" {
  type    = bool
  default = false
}

resource "aws_iam_role" "bastion" {
  count = var.create_bastion_access ? 1 : 0
  name  = "bastion-eks-access-role"
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "sts:AssumeRole", Principal = { Service = "ec2.amazonaws.com" } }]
  })
  lifecycle { prevent_destroy = true }
}

resource "aws_iam_instance_profile" "bastion" {
  count = var.create_bastion_access ? 1 : 0
  name  = "bastion-eks-profile"
  role  = aws_iam_role.bastion[0].name
  lifecycle { prevent_destroy = true }
}

resource "aws_iam_role_policy_attachment" "bastion_cache_inventory" {
  count      = var.create_bastion_access ? 1 : 0
  role       = aws_iam_role.bastion[0].name
  policy_arn = "arn:aws:iam::aws:policy/AmazonElastiCacheReadOnlyAccess"
}

output "bastion_instance_profile" {
  value = try(aws_iam_instance_profile.bastion[0].name, null)
}
