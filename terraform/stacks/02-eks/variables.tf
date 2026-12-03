variable "account_id" {
  description = "AWS account ID permitted for this stack. The provider refuses any other account."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "account_id must be a 12-digit AWS account ID."
  }
}

variable "project_name" {
  description = "Project prefix used to form the EKS cluster name."
  type        = string
  default     = "infra-project"
  nullable    = false

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{2,23}$", var.project_name))
    error_message = "project_name must be 3-24 lowercase letters, digits, or hyphens."
  }
}

variable "environment" {
  description = "Deployment environment used to form the EKS cluster name."
  type        = string
  default     = "dev"
  nullable    = false

  validation {
    condition     = contains(["dev", "staging", "prod"], var.environment)
    error_message = "environment must be one of dev, staging, or prod."
  }
}

variable "state_bucket" {
  description = "S3 bucket that contains the network Terraform state and will contain this stack's configured backend state."
  type        = string
  nullable    = false

  validation {
    condition     = length(trimspace(var.state_bucket)) > 0
    error_message = "state_bucket must be supplied."
  }
}

variable "network_state_key" {
  description = "S3 object key for the network stack Terraform state."
  type        = string
  default     = "infra-project/dev/network.tfstate"
  nullable    = false

  validation {
    condition     = length(trimspace(var.network_state_key)) > 0
    error_message = "network_state_key must be nonempty."
  }
}

variable "kubernetes_version" {
  description = "Required EKS Kubernetes major.minor version. Select a version supported by EKS in ap-northeast-2 before apply."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+$", var.kubernetes_version))
    error_message = "kubernetes_version must use major.minor format, for example 1.35."
  }
}

variable "endpoint_public_access" {
  description = "Whether to expose the EKS public API endpoint. Set false for private-only access; private access remains enabled in all cases."
  type        = bool
  default     = true
  nullable    = false
}

variable "admin_public_access_cidrs" {
  description = "IPv4 CIDRs allowed to reach the public EKS endpoint. Required when endpoint_public_access is true; CIDRs broader than /24 and 0.0.0.0/0 are rejected."
  type        = list(string)
  default     = []
  nullable    = false

  validation {
    condition = !var.endpoint_public_access || (
      length(var.admin_public_access_cidrs) > 0 && alltrue([
        for cidr in var.admin_public_access_cidrs :
        try(
          can(cidrnetmask(cidr)) &&
          !strcontains(cidr, ":") &&
          cidr != "0.0.0.0/0" &&
          tonumber(split("/", cidr)[1]) >= 24,
          false,
        )
      ])
    )
    error_message = "When public endpoint access is enabled, admin_public_access_cidrs must contain only IPv4 CIDRs from /24 through /32; 0.0.0.0/0 and broader networks are not allowed."
  }
}

variable "admin_role_arns" {
  description = "Nonempty IAM role ARNs in account_id granted EKS cluster administrator access through EKS access entries. STS assumed-role and root ARNs are not accepted."
  type        = list(string)
  nullable    = false

  validation {
    condition = length(var.admin_role_arns) > 0 && alltrue([
      for arn in var.admin_role_arns : can(regex("^arn:aws:iam::${var.account_id}:role/.+", arn))
    ])
    error_message = "admin_role_arns must be a nonempty list of IAM ROLE ARNs in account_id. STS assumed-role, IAM user, and root ARNs are not accepted."
  }
}

variable "viewer_role_arns" {
  description = "Optional IAM role ARNs in account_id granted AmazonEKSViewPolicy only in the app namespace."
  type        = list(string)
  default     = []
  nullable    = false

  validation {
    condition = alltrue([
      for arn in var.viewer_role_arns : can(regex("^arn:aws:iam::${var.account_id}:role/.+", arn))
    ]) && length(setintersection(toset(var.admin_role_arns), toset(var.viewer_role_arns))) == 0
    error_message = "viewer_role_arns must contain only IAM ROLE ARNs in account_id and must not overlap admin_role_arns."
  }
}

variable "system_node_instance_types" {
  description = "On-Demand instance types for each one-node-per-AZ system managed node group. Review capacity and cost before apply."
  type        = list(string)
  default     = ["m6i.large"]
  nullable    = false

  validation {
    condition     = length(var.system_node_instance_types) > 0 && alltrue([for instance_type in var.system_node_instance_types : length(trimspace(instance_type)) > 0])
    error_message = "system_node_instance_types must contain at least one nonempty instance type."
  }
}

variable "addon_version_overrides" {
  description = "Optional reviewed addon-version pins keyed by vpc-cni, eks-pod-identity-agent, coredns, or kube-proxy. Unset values use the EKS default compatible addon version; most_recent remains false."
  type        = map(string)
  default     = {}
  nullable    = false

  validation {
    condition     = alltrue([for name, version in var.addon_version_overrides : contains(["vpc-cni", "eks-pod-identity-agent", "coredns", "kube-proxy"], name) && length(trimspace(version)) > 0])
    error_message = "addon_version_overrides may only set nonempty versions for vpc-cni, eks-pod-identity-agent, coredns, and kube-proxy."
  }
}

variable "tags" {
  description = "Additional tags applied to resources created by this stack."
  type        = map(string)
  default     = {}
  nullable    = false
}

variable "team_iam_arns" {
  description = "EKS에 접근할 팀원들의 IAM ARN 목록"
  type        = list(string)
  default     = []
}


variable "cloudflare_api_token" {
  description = "Deprecated compatibility input. ExternalDNS reads the pre-created cloudflare-api-token Kubernetes Secret."
  type        = string
  sensitive   = true
  default     = ""
}

variable "enable_external_dns" {
  description = "Enable only after the active DNS writer is handed over to this account."
  type        = bool
  default     = false
}
