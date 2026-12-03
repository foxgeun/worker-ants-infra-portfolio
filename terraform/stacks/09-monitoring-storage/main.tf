locals {
  region     = "ap-northeast-2"
  name       = "${var.project_name}-${var.environment}"
  oidc_url   = trimprefix(data.aws_eks_cluster.this.identity[0].oidc[0].issuer, "https://")
  workloads  = toset(["loki", "tempo"])
  bucket_arn = { for name in local.workloads : name => "arn:aws:s3:::${var.project_name}-${name}-data-${var.environment}-${var.account_id}" }
}

provider "aws" {
  region              = local.region
  allowed_account_ids = [var.account_id]
  default_tags {
    tags = {
      Project     = var.project_name
      Environment = var.environment
      ManagedBy   = "Terraform"
      Component   = "monitoring-storage"
    }
  }
}

data "aws_eks_cluster" "this" {
  name = local.name
}

# The existing EKS stack owns the OIDC provider; do not create a second owner.
data "aws_iam_openid_connect_provider" "this" {
  arn = "arn:aws:iam::${var.account_id}:oidc-provider/${local.oidc_url}"
}

# Network owns this endpoint and its associations. This stack only checks them.
data "aws_vpc_endpoint" "s3" {
  vpc_id       = data.aws_eks_cluster.this.vpc_config[0].vpc_id
  service_name = "com.amazonaws.${local.region}.s3"
  filter {
    name   = "vpc-endpoint-type"
    values = ["Gateway"]
  }
}

data "aws_route_table" "app" {
  for_each = toset(["a", "c"])
  vpc_id   = data.aws_eks_cluster.this.vpc_config[0].vpc_id
  tags     = { Name = "${local.name}-rt-private-app-${each.key}" }
}

resource "terraform_data" "contract" {
  input = {
    cluster_arn    = data.aws_eks_cluster.this.arn
    oidc_arn       = data.aws_iam_openid_connect_provider.this.arn
    s3_endpoint_id = data.aws_vpc_endpoint.s3.id
  }
  lifecycle {
    precondition {
      condition     = data.aws_eks_cluster.this.arn == "arn:aws:eks:${local.region}:${var.account_id}:cluster/${local.name}" && data.aws_eks_cluster.this.status == "ACTIVE"
      error_message = "The matching Seoul EKS cluster must be ACTIVE in the approved account."
    }
    precondition {
      condition     = contains(data.aws_iam_openid_connect_provider.this.client_id_list, "sts.amazonaws.com")
      error_message = "The existing EKS OIDC provider must accept the STS audience."
    }
    precondition {
      condition = data.aws_vpc_endpoint.s3.state == "available" && data.aws_vpc_endpoint.s3.vpc_endpoint_type == "Gateway" && alltrue([
        for rt in data.aws_route_table.app : contains(data.aws_vpc_endpoint.s3.route_table_ids, rt.id)
      ])
      error_message = "The existing S3 Gateway endpoint must be available and attached to both private App route tables."
    }
  }
}

resource "aws_s3_bucket" "this" {
  for_each      = local.workloads
  bucket        = "${var.project_name}-${each.key}-data-${var.environment}-${var.account_id}"
  force_destroy = false
  depends_on    = [terraform_data.contract]
}

resource "aws_s3_bucket_public_access_block" "this" {
  for_each                = local.workloads
  bucket                  = aws_s3_bucket.this[each.key].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "this" {
  for_each = local.workloads
  bucket   = aws_s3_bucket.this[each.key].id
  rule { object_ownership = "BucketOwnerEnforced" }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "this" {
  for_each = local.workloads
  bucket   = aws_s3_bucket.this[each.key].id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "AES256" }
  }
}

# Versioning stays disabled for these new, disposable observability buckets.
resource "aws_s3_bucket_lifecycle_configuration" "this" {
  for_each = local.workloads
  bucket   = aws_s3_bucket.this[each.key].id
  rule {
    id     = "expire-dev-observability-14-days"
    status = "Enabled"
    filter {}
    expiration { days = 14 }
    abort_incomplete_multipart_upload { days_after_initiation = 7 }
  }
}

resource "aws_s3_bucket_policy" "tls" {
  for_each = local.workloads
  bucket   = aws_s3_bucket.this[each.key].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyInsecureTransport"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [local.bucket_arn[each.key], "${local.bucket_arn[each.key]}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
  depends_on = [aws_s3_bucket_public_access_block.this]
}

resource "aws_iam_policy" "this" {
  for_each    = local.workloads
  name        = "${local.name}-${each.key}-s3"
  description = "${each.key} access to its dedicated dev observability bucket"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = "s3:ListBucket", Resource = local.bucket_arn[each.key] },
      { Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"], Resource = "${local.bucket_arn[each.key]}/*" }
    ]
  })
  depends_on = [terraform_data.contract]
}

resource "aws_iam_role" "this" {
  for_each    = local.workloads
  name        = "${local.name}-${each.key}-s3"
  description = "IRSA for monitoring/lgtm-${each.key} in ${local.name}"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRoleWithWebIdentity"
      Principal = { Federated = data.aws_iam_openid_connect_provider.this.arn }
      Condition = { StringEquals = {
        "${local.oidc_url}:aud" = "sts.amazonaws.com"
        "${local.oidc_url}:sub" = "system:serviceaccount:monitoring:lgtm-${each.key}"
      } }
    }]
  })
  depends_on = [terraform_data.contract]
}

resource "aws_iam_role_policy_attachment" "this" {
  for_each   = local.workloads
  role       = aws_iam_role.this[each.key].name
  policy_arn = aws_iam_policy.this[each.key].arn
}


# Grafana가 CloudWatch를 읽을 수 있도록 허용하는 IAM Role
resource "aws_iam_role" "grafana_cloudwatch" {
  name        = "${local.name}-grafana-cloudwatch"
  description = "IRSA for Grafana to read CloudWatch metrics"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRoleWithWebIdentity"
      Principal = { Federated = data.aws_iam_openid_connect_provider.this.arn }
      Condition = {
        StringEquals = {
          "${local.oidc_url}:aud" = "sts.amazonaws.com"
          "${local.oidc_url}:sub" = "system:serviceaccount:monitoring:lgtm-metrics-grafana"
        }
      }
    }]
  })
  depends_on = [terraform_data.contract]
}

# 생성한 Role에 AWS 관리형 CloudWatch 읽기 권한 정책 연결
resource "aws_iam_role_policy_attachment" "grafana_cloudwatch_attach" {
  role       = aws_iam_role.grafana_cloudwatch.name
  policy_arn = "arn:aws:iam::aws:policy/CloudWatchReadOnlyAccess"
}
