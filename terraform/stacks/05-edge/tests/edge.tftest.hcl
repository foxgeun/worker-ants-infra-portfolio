mock_provider "aws" {}

variables {
  project_name = "infra-project"
  environment  = "dev"
}

mock_provider "aws" {
  alias = "us_east_1"
}

override_data {
  target = data.terraform_remote_state.network
  values = {
    outputs = {
      handoff = {
        name   = "infra-project-dev"
        region = "ap-northeast-2"
        vpc_id = "vpc-0123456789abcdef0"
        zones = {
          a = { public_subnet_id = "subnet-aaaaaaaa" }
          c = { public_subnet_id = "subnet-cccccccc" }
        }
      }
    }
  }
}

override_data {
  target = data.terraform_remote_state.eks
  values = {
    outputs = {
      handoff = {
        region                 = "ap-northeast-2"
        node_security_group_id = "sg-0123456789abcdef0"
      }
    }
  }
}

override_data {
  target = data.aws_route53_zone.hosted
  values = {
    name = "example.com."
  }
}

override_data {
  target = data.aws_ec2_managed_prefix_list.cloudfront_origin_facing
  values = {
    id = "pl-82a045eb"
  }
}

run "edge_is_https_private_cache_safe_and_two_az" {
  command = plan

  variables {
    account_id         = "123456789012"
    state_bucket       = "example-terraform-state"
    route53_zone_id    = "Z0123456789EXAMPLE"
    application_domain = "app.example.com"
    origin_domain      = "origin.example.com"
  }

  assert {
    condition     = aws_lb_listener.https.port == 443 && aws_lb_listener.https.protocol == "HTTPS" && aws_lb_listener.https.ssl_policy == "ELBSecurityPolicy-TLS13-1-2-2021-06"
    error_message = "The ALB must expose only the modern HTTPS listener."
  }

  assert {
    condition     = length(aws_lb.app.subnets) == 2 && length(toset(aws_lb.app.subnets)) == 2 && aws_lb.app.internal == false
    error_message = "The ALB must span the two distinct public subnet handoff values."
  }

  assert {
    condition     = aws_lb_target_group.istio.target_type == "ip" && aws_lb_target_group.istio.port == 8080 && aws_lb_target_group.istio.health_check[0].port == "15021" && aws_lb_target_group.istio.health_check[0].path == "/healthz/ready"
    error_message = "The target group must use Istio IP targets and its readiness endpoint."
  }

  assert {
    condition     = length(aws_security_group.alb.ingress) == 1 && alltrue([for rule in aws_security_group.alb.ingress : rule.from_port == 443 && rule.to_port == 443 && contains(rule.prefix_list_ids, "pl-82a045eb")]) && length(aws_security_group.alb.egress) == 2 && alltrue([for rule in aws_security_group.alb.egress : length(rule.security_groups) == 1 && contains(rule.security_groups, "sg-0123456789abcdef0")]) && alltrue([for rule in aws_vpc_security_group_ingress_rule.nodes_from_alb : rule.security_group_id == "sg-0123456789abcdef0" && contains([8080, 15021], rule.from_port)])
    error_message = "ALB ingress must use the CloudFront prefix list and ALB/node security-group rules must remain scoped."
  }

  assert {
    condition     = aws_cloudfront_distribution.app.default_cache_behavior[0].viewer_protocol_policy == "redirect-to-https" && toset(aws_cloudfront_distribution.app.default_cache_behavior[0].allowed_methods) == toset(["GET", "HEAD", "OPTIONS", "PUT", "PATCH", "POST", "DELETE"]) && aws_cloudfront_distribution.app.default_cache_behavior[0].cache_policy_id == "4135ea2d-6df8-44a3-9df3-4b5a84be39ad" && aws_cloudfront_distribution.app.default_cache_behavior[0].origin_request_policy_id == "216adef6-5c7f-47e4-b989-5492eafa07d3"
    error_message = "Dynamic requests must be HTTPS-only, forward all methods, and use CachingDisabled."
  }

  assert {
    condition     = aws_cloudfront_origin_access_control.static.signing_behavior == "always" && aws_cloudfront_distribution.app.ordered_cache_behavior[0].path_pattern == "/assets/*" && aws_cloudfront_distribution.app.ordered_cache_behavior[0].cache_policy_id == "658327ea-f89d-4fab-a63d-7e88639e58f6" && aws_s3_bucket_versioning.static.versioning_configuration[0].status == "Enabled" && aws_s3_bucket_public_access_block.static.block_public_policy && aws_s3_bucket_public_access_block.static.restrict_public_buckets
    error_message = "Static assets must remain private, versioned, and CloudFront OAC signed."
  }

  assert {
    condition     = aws_route53_record.application_a.alias[0].evaluate_target_health == false && aws_route53_record.origin_a.alias[0].evaluate_target_health
    error_message = "Route53 must alias the application to CloudFront and the origin to the ALB."
  }
}

run "rejects_domain_outside_hosted_zone" {
  command = plan

  variables {
    account_id         = "123456789012"
    state_bucket       = "example-terraform-state"
    route53_zone_id    = "Z0123456789EXAMPLE"
    application_domain = "app.other-example.com"
    origin_domain      = "origin.other-example.com"
  }

  expect_failures = [terraform_data.domain_contract]
}
run "supports_long_project_names" {
  command = plan
  variables {
    account_id         = "123456789012"
    state_bucket       = "example-terraform-state"
    project_name       = "abcdefghijklmnopqrstuvwx"
    environment        = "staging"
    route53_zone_id    = "Z0123456789EXAMPLE"
    application_domain = "app.example.com"
    origin_domain      = "origin.example.com"
  }
  override_data {
    target = data.terraform_remote_state.network
    values = { outputs = { handoff = {
      name  = "abcdefghijklmnopqrstuvwx-staging", region = "ap-northeast-2", vpc_id = "vpc-0123456789abcdef0"
      zones = { a = { public_subnet_id = "subnet-aaaaaaaa" }, c = { public_subnet_id = "subnet-cccccccc" } }
    } } }
  }
  assert {
    condition     = length(aws_lb.app.name) <= 32 && length(aws_lb_target_group.istio.name) <= 32
    error_message = "ELB resource names must stay within 32 characters even for the longest supported project name."
  }
}
