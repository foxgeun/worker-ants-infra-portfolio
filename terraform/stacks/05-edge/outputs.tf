output "handoff" {
  description = "Edge contract for the platform owner. TargetGroupBinding owns pod registration; Terraform creates no target attachments."

  value = {
    name                       = local.name
    region                     = local.region
    alb_arn                    = aws_lb.app.arn
    alb_dns_name               = aws_lb.app.dns_name
    alb_security_group_id      = aws_security_group.alb.id
    target_group_arn           = aws_lb_target_group.istio.arn
    application_domain         = local.application_fqdn
    origin_domain              = local.origin_fqdn
    cloudfront_distribution_id = aws_cloudfront_distribution.app.id
    cloudfront_domain_name     = aws_cloudfront_distribution.app.domain_name
    static_bucket_name         = aws_s3_bucket.static.bucket
    static_bucket_arn          = aws_s3_bucket.static.arn
  }
}
