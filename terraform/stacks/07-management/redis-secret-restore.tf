# Redis endpoints are discovered after recreation instead of retaining a stale
# hostname in SSM. The bastion can only describe these two project resources.
resource "aws_iam_role_policy" "redis_secret_restore" {
  name = "${local.name}-redis-secret-restore"
  role = data.aws_iam_role.management.name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "DescribeRateLimitRedis"
        Effect   = "Allow"
        Action   = ["elasticache:DescribeCacheClusters"]
        Resource = "arn:aws:elasticache:ap-northeast-2:${var.account_id}:cluster:${local.name}-redis"
      },
      {
        Sid      = "DescribeRateLimitRedisVpc"
        Effect   = "Allow"
        Action   = ["elasticache:DescribeCacheSubnetGroups"]
        Resource = "arn:aws:elasticache:ap-northeast-2:${var.account_id}:subnetgroup:${local.name}-redis-subnet-group"
      }
    ]
  })
}
