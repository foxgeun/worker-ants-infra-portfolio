variable "name" {
  description = "Shared cluster/resource prefix. Keep this equal to the EKS cluster name."
  type        = string
  default     = "infra-project-dev"
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{2,35}$", var.name))
    error_message = "Use a lowercase resource prefix of 3-36 characters."
  }
}

variable "vpc_cidr" {
  description = "An IPv4 /16. Subnet indices reproduce the supplied architecture."
  type        = string
  default     = "10.0.0.0/16"
  validation {
    condition     = can(cidrnetmask(var.vpc_cidr)) && can(regex("/16$", var.vpc_cidr))
    error_message = "vpc_cidr must be an IPv4 /16."
  }
}

variable "tags" {
  type    = map(string)
  default = {}
}

variable "subnet_cidrs" {
  description = "Optional existing IPv4 CIDRs keyed by a/c; null uses the diagram's /24 defaults."
  type        = map(object({ public = string, app = string, data = string }))
  default     = null
  validation {
    condition = var.subnet_cidrs == null ? true : (
      toset(keys(var.subnet_cidrs)) == toset(["a", "c"]) &&
      alltrue(flatten([for zone in values(var.subnet_cidrs) : [for cidr in values(zone) : can(cidrnetmask(cidr))]]))
    )
    error_message = "subnet_cidrs must contain a and c, each with valid IPv4 public, app and data CIDRs."
  }
}
