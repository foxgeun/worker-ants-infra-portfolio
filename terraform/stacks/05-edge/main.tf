locals {
  region            = "ap-northeast-2"
  name              = "${var.project_name}-${var.environment}"
  static_bucket     = coalesce(var.static_bucket_name, "${local.name}-${var.account_id}-static")
  hosted_zone_name  = trimsuffix(data.aws_route53_zone.hosted.name, ".")
  application_fqdn  = lower(var.application_domain)
  origin_fqdn       = lower(var.origin_domain)
  public_subnet_ids = try([for zone_key in ["a", "c"] : local.network_handoff.zones[zone_key].public_subnet_id], [])

  tags = merge({
    Project     = var.project_name
    Environment = var.environment
    ManagedBy   = "Terraform"
  }, var.tags)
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

data "terraform_remote_state" "eks" {
  backend = "s3"

  config = {
    bucket  = var.state_bucket
    key     = var.eks_state_key
    region  = local.region
    encrypt = true
  }
}

data "aws_route53_zone" "hosted" {
  zone_id = var.route53_zone_id
}

data "aws_ec2_managed_prefix_list" "cloudfront_origin_facing" {
  name = "com.amazonaws.global.cloudfront.origin-facing"
}

locals {
  network_handoff = try(data.terraform_remote_state.network.outputs.handoff, null)
  eks_handoff     = try(data.terraform_remote_state.eks.outputs.handoff, null)

  # AWS publishes fixed IDs for these managed policies. Pinning them avoids
  # account-level lookups and keeps this root usable with mocked/offline plans.
  cloudfront_caching_disabled_policy_id  = "4135ea2d-6df8-44a3-9df3-4b5a84be39ad"
  cloudfront_caching_optimized_policy_id = "658327ea-f89d-4fab-a63d-7e88639e58f6"
  cloudfront_all_viewer_policy_id        = "216adef6-5c7f-47e4-b989-5492eafa07d3"
}

resource "terraform_data" "upstream_contract" {
  input = {
    network = local.network_handoff
    eks     = local.eks_handoff
  }

  lifecycle {
    precondition {
      condition     = try(local.network_handoff.name == local.name && local.network_handoff.region == local.region, false)
      error_message = "The network handoff name and region must match ${local.name} and ${local.region}."
    }

    precondition {
      condition     = try(length(local.public_subnet_ids) == 2 && length(toset(local.public_subnet_ids)) == 2 && alltrue([for subnet_id in local.public_subnet_ids : length(subnet_id) > 0]), false)
      error_message = "The network handoff must expose distinct nonempty public_subnet_id values for zones a and c."
    }

    precondition {
      condition     = try(local.eks_handoff.region == local.region && length(local.eks_handoff.node_security_group_id) > 0, false)
      error_message = "The EKS handoff must be from ap-northeast-2 and expose node_security_group_id."
    }
  }
}

resource "terraform_data" "domain_contract" {
  input = {
    application_domain = local.application_fqdn
    origin_domain      = local.origin_fqdn
    hosted_zone_name   = local.hosted_zone_name
  }

  lifecycle {
    precondition {
      condition     = endswith(local.application_fqdn, ".${local.hosted_zone_name}") && endswith(local.origin_fqdn, ".${local.hosted_zone_name}")
      error_message = "application_domain and origin_domain must both be subdomains of the selected Route53 hosted zone."
    }
  }
}

resource "aws_acm_certificate" "alb" {
  domain_name               = local.origin_fqdn
  subject_alternative_names = [local.application_fqdn]
  validation_method         = "DNS"

  lifecycle {
    create_before_destroy = true
  }

  depends_on = [terraform_data.domain_contract]
}

resource "aws_acm_certificate" "cloudfront" {
  provider          = aws.us_east_1
  domain_name       = local.application_fqdn
  validation_method = "DNS"

  lifecycle {
    create_before_destroy = true
  }

  depends_on = [terraform_data.domain_contract]
}

locals {
  certificate_validation_options = merge(
    {
      for option in aws_acm_certificate.alb.domain_validation_options : option.domain_name => {
        name  = option.resource_record_name
        type  = option.resource_record_type
        value = option.resource_record_value
      }
    },
    {
      for option in aws_acm_certificate.cloudfront.domain_validation_options : option.domain_name => {
        name  = option.resource_record_name
        type  = option.resource_record_type
        value = option.resource_record_value
      }
    },
  )
}

resource "aws_route53_record" "certificate_validation" {
  # Keys are the two requested domains, known during planning. ACM returns the
  # CNAME values only after it has requested each certificate.
  for_each = toset([local.application_fqdn, local.origin_fqdn])

  zone_id         = var.route53_zone_id
  name            = local.certificate_validation_options[each.value].name
  type            = local.certificate_validation_options[each.value].type
  records         = [local.certificate_validation_options[each.value].value]
  ttl             = 60
  allow_overwrite = true
}

resource "aws_acm_certificate_validation" "alb" {
  certificate_arn         = aws_acm_certificate.alb.arn
  validation_record_fqdns = [for record in aws_route53_record.certificate_validation : record.fqdn]
}

resource "aws_acm_certificate_validation" "cloudfront" {
  provider                = aws.us_east_1
  certificate_arn         = aws_acm_certificate.cloudfront.arn
  validation_record_fqdns = [for record in aws_route53_record.certificate_validation : record.fqdn]
}

resource "aws_security_group" "alb" {
  name                   = "${local.name}-edge-alb"
  description            = "CloudFront-only HTTPS entry and Istio target egress"
  vpc_id                 = local.network_handoff.vpc_id
  revoke_rules_on_delete = true

  ingress {
    description     = "HTTPS from CloudFront origin-facing servers"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    prefix_list_ids = [data.aws_ec2_managed_prefix_list.cloudfront_origin_facing.id]
  }

  egress {
    description     = "Istio ingress application port on EKS nodes"
    from_port       = 8080
    to_port         = 8080
    protocol        = "tcp"
    security_groups = [local.eks_handoff.node_security_group_id]
  }

  egress {
    description     = "Istio ingress readiness port on EKS nodes"
    from_port       = 15021
    to_port         = 15021
    protocol        = "tcp"
    security_groups = [local.eks_handoff.node_security_group_id]
  }

  lifecycle {
    create_before_destroy = true
  }

  depends_on = [terraform_data.upstream_contract]
}

resource "aws_vpc_security_group_ingress_rule" "nodes_from_alb" {
  for_each = toset(["8080", "15021"])

  security_group_id            = local.eks_handoff.node_security_group_id
  referenced_security_group_id = aws_security_group.alb.id
  description                  = "ALB ${each.value} access to Istio ingress"
  from_port                    = tonumber(each.value)
  to_port                      = tonumber(each.value)
  ip_protocol                  = "tcp"
}

resource "aws_lb" "app" {
  name               = "${substr(local.name, 0, 20)}-${substr(sha1(local.name), 0, 6)}-alb"
  internal           = false
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb.id]
  subnets            = local.public_subnet_ids
  ip_address_type    = "ipv4"

  enable_deletion_protection = false
  drop_invalid_header_fields = true

  depends_on = [terraform_data.upstream_contract]
}

resource "aws_lb_target_group" "istio" {
  name        = "${substr(local.name, 0, 20)}-${substr(sha1(local.name), 0, 6)}-tg"
  port        = 8080
  protocol    = "HTTP"
  target_type = "ip"
  vpc_id      = local.network_handoff.vpc_id

  health_check {
    enabled             = true
    protocol            = "HTTP"
    port                = "15021"
    path                = "/healthz/ready"
    healthy_threshold   = 2
    unhealthy_threshold = 2
    timeout             = 5
    interval            = 15
    matcher             = "200-399"
  }

  depends_on = [terraform_data.upstream_contract]
}

resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.app.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = aws_acm_certificate_validation.alb.certificate_arn

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.istio.arn
  }
}

resource "aws_s3_bucket" "static" {
  bucket = local.static_bucket
}

resource "aws_s3_bucket_versioning" "static" {
  bucket = aws_s3_bucket.static.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_public_access_block" "static" {
  bucket                  = aws_s3_bucket.static.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "static" {
  bucket = aws_s3_bucket.static.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "static" {
  bucket = aws_s3_bucket.static.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_cloudfront_origin_access_control" "static" {
  name                              = "${local.name}-static"
  description                       = "SigV4 access from CloudFront to the private static bucket"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

resource "aws_cloudfront_distribution" "app" {
  enabled             = true
  is_ipv6_enabled     = true
  comment             = "${local.name} application and static assets"
  price_class         = "PriceClass_All"
  aliases             = [local.application_fqdn]
  default_root_object = ""

  origin {
    domain_name = local.origin_fqdn
    origin_id   = "alb-https"

    custom_origin_config {
      http_port              = 80
      https_port             = 443
      origin_protocol_policy = "https-only"
      origin_ssl_protocols   = ["TLSv1.2"]
    }
  }

  origin {
    domain_name              = aws_s3_bucket.static.bucket_regional_domain_name
    origin_id                = "static-s3"
    origin_access_control_id = aws_cloudfront_origin_access_control.static.id
  }

  default_cache_behavior {
    target_origin_id           = "alb-https"
    viewer_protocol_policy     = "redirect-to-https"
    allowed_methods            = ["GET", "HEAD", "OPTIONS", "PUT", "PATCH", "POST", "DELETE"]
    cached_methods             = ["GET", "HEAD", "OPTIONS"]
    compress                   = true
    cache_policy_id            = local.cloudfront_caching_disabled_policy_id
    origin_request_policy_id   = local.cloudfront_all_viewer_policy_id
    response_headers_policy_id = null
  }

  ordered_cache_behavior {
    path_pattern           = "/assets/*"
    target_origin_id       = "static-s3"
    viewer_protocol_policy = "redirect-to-https"
    allowed_methods        = ["GET", "HEAD", "OPTIONS"]
    cached_methods         = ["GET", "HEAD", "OPTIONS"]
    compress               = true
    cache_policy_id        = local.cloudfront_caching_optimized_policy_id
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    acm_certificate_arn      = aws_acm_certificate_validation.cloudfront.certificate_arn
    ssl_support_method       = "sni-only"
    minimum_protocol_version = "TLSv1.2_2021"
  }

  depends_on = [aws_acm_certificate_validation.cloudfront]
}

data "aws_iam_policy_document" "static_bucket" {
  statement {
    sid    = "AllowCloudFrontReadOnly"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["cloudfront.amazonaws.com"]
    }

    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.static.arn}/*"]

    condition {
      test     = "StringEquals"
      variable = "AWS:SourceArn"
      values   = [aws_cloudfront_distribution.app.arn]
    }
  }

  statement {
    sid    = "DenyInsecureTransport"
    effect = "Deny"

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    actions = ["s3:*"]
    resources = [
      aws_s3_bucket.static.arn,
      "${aws_s3_bucket.static.arn}/*",
    ]

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "static" {
  bucket = aws_s3_bucket.static.id
  policy = data.aws_iam_policy_document.static_bucket.json

  depends_on = [aws_s3_bucket_public_access_block.static]
}

resource "aws_route53_record" "application_a" {
  zone_id = var.route53_zone_id
  name    = local.application_fqdn
  type    = "A"

  alias {
    name                   = aws_cloudfront_distribution.app.domain_name
    zone_id                = aws_cloudfront_distribution.app.hosted_zone_id
    evaluate_target_health = false
  }
}

resource "aws_route53_record" "application_aaaa" {
  zone_id = var.route53_zone_id
  name    = local.application_fqdn
  type    = "AAAA"

  alias {
    name                   = aws_cloudfront_distribution.app.domain_name
    zone_id                = aws_cloudfront_distribution.app.hosted_zone_id
    evaluate_target_health = false
  }
}

resource "aws_route53_record" "origin_a" {
  zone_id = var.route53_zone_id
  name    = local.origin_fqdn
  type    = "A"

  alias {
    name                   = aws_lb.app.dns_name
    zone_id                = aws_lb.app.zone_id
    evaluate_target_health = true
  }
}
