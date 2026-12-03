variable "account_id" {
  type = string
  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "Specify the intended 12-digit AWS account ID."
  }
}
variable "project_name" {
  type    = string
  default = "worker-ants"
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{2,23}$", var.project_name))
    error_message = "Use a lowercase project name, 3-24 characters."
  }
}
variable "environment" {
  type    = string
  default = "dev"
  validation {
    condition     = var.environment == "dev"
    error_message = "Disposable RDS is restricted to dev. Production needs a separate persistent policy."
  }
}
variable "state_bucket" { type = string }
variable "network_state_key" {
  type    = string
  default = "stacks/01-network/terraform.tfstate"
}
variable "eks_state_key" {
  type    = string
  default = "stacks/02-eks/terraform.tfstate"
}
variable "db_password" {
  description = "Supply via TF_VAR_db_password or a secure prompt; never commit the value."
  type        = string
  sensitive   = true
  ephemeral   = true
  validation {
    condition     = length(var.db_password) >= 8 && length(var.db_password) <= 128 && can(regex("^[!-~]+$", var.db_password)) && !can(regex("[/@\"]", var.db_password))
    error_message = "Use 8-128 printable ASCII characters excluding space, slash, at sign and double quote."
  }
}
variable "db_password_version" {
  description = "Increment when intentionally rotating the existing password; write-only values cannot be diffed."
  type        = number
  default     = 1
  validation {
    condition     = var.db_password_version >= 1 && floor(var.db_password_version) == var.db_password_version
    error_message = "Password version must be a positive integer."
  }
}
variable "engine_version" {
  type    = string
  default = "17.11"
  validation {
    condition     = can(regex("^17\\.[0-9]+$", var.engine_version))
    error_message = "This deployment supports PostgreSQL 17 minor versions only."
  }
}
variable "instance_class" {
  type    = string
  default = "db.t4g.micro"
}
variable "database_name" {
  type    = string
  default = "app"
  validation {
    condition     = can(regex("^[a-z][a-z0-9_]{0,62}$", var.database_name))
    error_message = "Use a lowercase PostgreSQL database name."
  }
}
variable "multi_az" {
  description = "Enable RDS Multi-AZ deployment across both private data subnets."
  type        = bool
  default     = false
}

variable "availability_zone_key" {
  type    = string
  default = "c"
  validation {
    condition     = contains(["a", "c"], var.availability_zone_key)
    error_message = "Choose a or c from the existing network contract."
  }
}
variable "allocated_storage" {
  type    = number
  default = 20
  validation {
    condition     = var.allocated_storage >= 20 && var.allocated_storage <= 100 && floor(var.allocated_storage) == var.allocated_storage
    error_message = "Development gp3 storage must be an integer from 20 to 100 GiB."
  }
}
