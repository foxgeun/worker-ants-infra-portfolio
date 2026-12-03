variable "account_id" {
  type = string
  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "Supply the expected 12-digit AWS account ID."
  }
}

variable "management_eip_allocation_id" {
  description = "Existing Elastic IP allocation owned by account_id, retained independently of this stack."
  type        = string
  validation {
    condition     = can(regex("^eipalloc-[0-9a-f]{17}$", var.management_eip_allocation_id))
    error_message = "Supply the verified retained Elastic IP allocation in the selected account."
  }
}

variable "project_name" {
  type    = string
  default = "commerce"
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{2,23}$", var.project_name))
    error_message = "Use a project prefix of 3-24 lowercase letters, digits or hyphens."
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

variable "state_bucket" {
  type = string
}

variable "network_state_key" {
  type    = string
  default = "commerce/dev/network.tfstate"
}

variable "eks_state_key" {
  type    = string
  default = "commerce/dev/eks.tfstate"
}

variable "ami_id" {
  description = "Pinned Canonical Ubuntu 24.04 amd64 AMI in Seoul."
  type        = string
  validation {
    condition     = can(regex("^ami-[0-9a-f]{17}$", var.ami_id))
    error_message = "Supply a pinned AMI ID."
  }
}

variable "ssh_public_key" {
  description = "Operator public key only. Keep its private key outside Terraform and the server."
  type        = string
  validation {
    condition     = can(regex("^(ssh-rsa|ssh-ed25519) [A-Za-z0-9+/=]+( .*)?$", trimspace(var.ssh_public_key)))
    error_message = "Supply an OpenSSH public key, never a private key."
  }
}

variable "ssh_allowed_cidrs" {
  description = "SSH source IPv4 /32 addresses, or explicitly configured 0.0.0.0/0 for team access from any IPv4 address."
  type        = set(string)
  validation {
    condition = length(var.ssh_allowed_cidrs) > 0 && alltrue([
      for cidr in var.ssh_allowed_cidrs : can(cidrnetmask(cidr)) && (can(regex("/32$", cidr)) || cidr == "0.0.0.0/0")
    ])
    error_message = "SSH requires at least one valid IPv4 /32 or the explicitly selected 0.0.0.0/0."
  }
}

variable "aws_cli_sha256" {
  description = "Reviewed SHA256 of the official AWS CLI 2.36.48 Linux x86_64 ZIP."
  type        = string
  validation {
    condition     = can(regex("^[0-9a-f]{64}$", var.aws_cli_sha256))
    error_message = "Supply the verified 64-character SHA256 for the pinned AWS CLI archive."
  }
}

variable "install_kafka_on_boot" {
  description = "Preserve legacy Kafka bootstrap for normal deployments; base infrastructure restore disables it."
  type        = bool
  default     = true
  nullable    = false
}

variable "kubectl_version" {
  description = "Pinned upstream kubectl patch version, without v; must match the existing EKS major/minor."
  type        = string
  default     = "1.31.14"
  nullable    = false
  validation {
    condition     = can(regex("^1\\.[0-9]+\\.[0-9]+$", var.kubectl_version))
    error_message = "Supply a Kubernetes patch version such as 1.31.14, without a v prefix."
  }
}
