variable "account_id" {
  type = string
  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "Use the intended twelve-digit AWS account ID."
  }
}
variable "region" {
  type    = string
  default = "ap-northeast-2"
  validation {
    condition     = var.region == "ap-northeast-2"
    error_message = "This runner is prepared for Seoul. Review a different region separately."
  }
}
variable "project_name" {
  type    = string
  default = "worker-ants"
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,18}$", var.project_name))
    error_message = "Use a short lowercase project name."
  }
}
variable "environment" {
  type    = string
  default = "dev"
  validation {
    condition     = contains(["dev", "test", "perf"], var.environment)
    error_message = "Choose dev, test or perf."
  }
}
variable "target_base_url" {
  description = "Approved public BFF HTTPS origin, with no credentials, query, fragment or path."
  type        = string
  validation {
    condition     = can(regex("^https://[A-Za-z0-9][A-Za-z0-9.-]*(:443)?$", var.target_base_url)) && !can(regex("[.]invalid(:443)?$", var.target_base_url))
    error_message = "Provide the real approved HTTPS service origin on port 443 before provisioning."
  }
}
variable "runner_enabled" {
  description = "Enable the EC2 runner and its scoped dashboard permissions. False retains the results bucket and dedicated network."
  type        = bool
  default     = false
}
variable "instance_type" {
  type    = string
  default = "c6i.large"
  validation {
    condition     = contains(["c6i.large", "c6i.xlarge", "c6i.2xlarge", "m6i.large", "m6i.xlarge"], var.instance_type)
    error_message = "Choose a reviewed non-burstable x86 instance type; watch generator CPU and dropped iterations."
  }
}
variable "prometheus_rw_url" {
  description = "Optional already-reachable authenticated/isolated receiver. ClusterIP is not reachable from this VPC. No credentials in this value."
  type        = string
  default     = null
  validation {
    condition     = var.prometheus_rw_url == null ? true : can(regex("^(https://[A-Za-z0-9][A-Za-z0-9.-]*(:443)?|http://127[.]0[.]0[.]1:[0-9]{1,5})/api/v1/write$", var.prometheus_rw_url))
    error_message = "Use a credential-free HTTPS receiver on port 443, or a separately prepared localhost tunnel."
  }
  validation {
    condition     = var.prometheus_rw_url == null ? true : alltrue([for port in regexall(":([0-9]+)/api/v1/write$", var.prometheus_rw_url) : tonumber(port[0]) >= 1 && tonumber(port[0]) <= 65535])
    error_message = "The localhost receiver port must be between 1 and 65535."
  }
}
variable "detailed_monitoring" {
  description = "Optional paid one-minute EC2 monitoring; basic metrics are five-minute resolution."
  type        = bool
  default     = false
}
variable "dashboard_viewer_group_names" {
  description = "Existing IAM groups to receive the viewer policy; empty means no automatic attachments. Group membership is managed separately."
  type        = set(string)
  default     = []
  validation {
    condition     = alltrue([for name in var.dashboard_viewer_group_names : can(regex("^[A-Za-z0-9_+=,.@-]{1,128}$", name))])
    error_message = "Provide existing IAM group names, not ARNs or profile names."
  }
}
variable "dashboard_viewer_role_names" {
  description = "Existing same-account IAM roles to receive the viewer policy; no trust policies are changed."
  type        = set(string)
  default     = []
  validation {
    condition     = alltrue([for name in var.dashboard_viewer_role_names : can(regex("^[A-Za-z0-9_+=,.@-]{1,64}$", name))])
    error_message = "Provide existing IAM role names, not ARNs or profile names."
  }
}
variable "dashboard_viewer_user_names" {
  description = "Existing IAM users to receive the viewer policy directly."
  type        = set(string)
  default     = []
  validation {
    condition     = alltrue([for name in var.dashboard_viewer_user_names : can(regex("^[A-Za-z0-9_+=,.@-]{1,64}$", name))])
    error_message = "Provide existing IAM user names, not ARNs or profile names."
  }
}
