variable "account_id" {
  description = "Approved AWS account; provider refuses any other account."
  type        = string
  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "account_id must contain exactly 12 digits."
  }
}

variable "project_name" {
  type    = string
  default = "worker-ants"
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,35}[a-z0-9]$", var.project_name))
    error_message = "Use 3-37 lowercase letters, digits or hyphens, without a trailing hyphen."
  }
}

variable "environment" {
  description = "The 14-day expiration policy is approved for dev only."
  type        = string
  default     = "dev"
  validation {
    condition     = var.environment == "dev"
    error_message = "This stack is for dev only; production retention requires a separate review."
  }
}
