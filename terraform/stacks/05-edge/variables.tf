variable "account_id" {
  description = "AWS account ID permitted for this stack."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "account_id must be a 12-digit AWS account ID."
  }
}

variable "project_name" {
  description = "Project prefix used in edge resource names."
  type        = string
  default     = "infra-project"
  nullable    = false

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{2,23}$", var.project_name))
    error_message = "project_name must be 3-24 lowercase letters, digits, or hyphens."
  }
}

variable "environment" {
  description = "Deployment environment used in edge resource names."
  type        = string
  default     = "dev"
  nullable    = false

  validation {
    condition     = contains(["dev", "staging", "prod"], var.environment)
    error_message = "environment must be one of dev, staging, or prod."
  }
}

variable "state_bucket" {
  description = "S3 bucket containing network and EKS state and configured as this stack's backend."
  type        = string
  nullable    = false

  validation {
    condition     = length(trimspace(var.state_bucket)) > 0
    error_message = "state_bucket must be supplied."
  }
}

variable "network_state_key" {
  description = "S3 key for the network stack state."
  type        = string
  default     = "infra-project/dev/network.tfstate"
  nullable    = false
}

variable "eks_state_key" {
  description = "S3 key for the EKS stack state."
  type        = string
  default     = "infra-project/dev/eks.tfstate"
  nullable    = false
}

variable "route53_zone_id" {
  description = "Existing public Route53 hosted zone ID. This stack never creates a hosted zone or purchases a domain."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^Z[A-Z0-9]+$", var.route53_zone_id))
    error_message = "route53_zone_id must be a Route53 hosted zone ID beginning with Z."
  }
}

variable "application_domain" {
  description = "Existing application FQDN served by CloudFront, for example app.example.com."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$", var.application_domain))
    error_message = "application_domain must be a lowercase DNS FQDN."
  }
}

variable "origin_domain" {
  description = "Existing dedicated FQDN CloudFront uses as its ALB origin, for example origin.example.com."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$", var.origin_domain)) && var.origin_domain != var.application_domain
    error_message = "origin_domain must be a lowercase DNS FQDN distinct from application_domain."
  }
}

variable "static_bucket_name" {
  description = "Optional globally unique static-asset bucket name. Null derives project-environment-account-static."
  type        = string
  default     = null
  nullable    = true

  validation {
    condition     = var.static_bucket_name == null || can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", var.static_bucket_name))
    error_message = "static_bucket_name must be a 3-63 character lowercase S3 bucket name."
  }
}

variable "tags" {
  description = "Additional tags applied to edge resources."
  type        = map(string)
  default     = {}
  nullable    = false
}
