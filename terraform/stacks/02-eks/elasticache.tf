# stacks/02-eks/elasticache.tf

# 1. ElastiCache 서브넷 그룹 (EKS와 동일한 프라이빗 서브넷 사용)
resource "aws_elasticache_subnet_group" "redis" {
  name       = "${local.cluster_name}-redis-subnet-group"
  subnet_ids = local.app_subnet_ids

  tags = local.tags
}

# 2. ElastiCache 보안 그룹 (EKS 노드에서 6379 포트 접근 허용)
resource "aws_security_group" "redis" {
  name        = "${local.cluster_name}-redis-sg"
  description = "Allow Redis(6379) inbound traffic from EKS worker nodes"
  vpc_id      = local.network_handoff.vpc_id

  ingress {
    description     = "Redis from EKS nodes"
    from_port       = 6379
    to_port         = 6379
    protocol        = "tcp"
    security_groups = [module.eks.node_security_group_id]
  }

  egress {
    description = "Allow all outbound"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = merge(local.tags, {
    Name = "${local.cluster_name}-redis-sg"
  })
}

# 3. ElastiCache Redis 클러스터 (최소 스펙 단일 노드, TLS 비활성화)
resource "aws_elasticache_cluster" "redis" {
  # Disposable development cache: destroy-all deletes its data without a snapshot.
  # PostgreSQL data follows the separate verified backup workflow.
  cluster_id           = "${local.cluster_name}-redis"
  engine               = "redis"
  node_type            = "cache.t4g.micro" # 최소 스펙 (0.5GB, 100KB 데이터에 충분)
  num_cache_nodes      = 1                 # 단일 노드
  parameter_group_name = "default.redis7"
  engine_version       = "7.1"
  port                 = 6379

  subnet_group_name  = aws_elasticache_subnet_group.redis.name
  security_group_ids = [aws_security_group.redis.id]

  tags = local.tags
}

# 4. 팀원에게 전달할 Redis 접속 주소(Endpoint) 출력
output "redis_endpoint" {
  description = "ElastiCache Redis 접속 주소 (Host)"
  value       = aws_elasticache_cluster.redis.cache_nodes[0].address
}

output "redis_port" {
  description = "ElastiCache Redis 접속 포트"
  value       = aws_elasticache_cluster.redis.port
}
