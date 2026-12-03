variable "account_id" {
  description = "Expected AWS account ID; prevents applying with the wrong credentials."
  type        = string
  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "account_id must contain exactly 12 digits."
  }
}

variable "project_name" {
  type    = string
  default = "infra-project"
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{2,23}$", var.project_name))
    error_message = "project_name must be 3-24 lowercase letters, digits or hyphens, starting with a letter."
  }
}

variable "environment" {
  type    = string
  default = "dev"
  validation {
    condition     = contains(["dev", "staging", "prod"], var.environment)
    error_message = "Use dev, staging or prod."
  }
}

variable "eks_admin_principal_arns" {
  description = "Existing same-account IAM users/roles allowed to assume the project EKS administrator role."
  type        = set(string)
  default     = []
  validation {
    condition = alltrue([
      for arn in var.eks_admin_principal_arns : can(regex("^arn:aws:iam::${var.account_id}:(user|role)/.+$", arn))
    ])
    error_message = "EKS operator trust must name existing IAM users/roles in account_id; root and wildcard principals are not accepted."
  }
}

variable "region" {
  description = "AWS Region"
  type        = string
  default     = "ap-northeast-2"
}

variable "team_iam_arns" {
  description = "팀원 IAM ARN 목록"
  type        = list(string)
  default     = []
}
