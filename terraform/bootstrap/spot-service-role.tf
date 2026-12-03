variable "create_ec2_spot_service_role" {
  description = "Create the account-wide Spot prerequisite only in an account where it does not already exist. Retained across project rebuilds."
  type        = bool
  default     = false
}

resource "aws_iam_service_linked_role" "ec2_spot" {
  count            = var.create_ec2_spot_service_role ? 1 : 0
  aws_service_name = "spot.amazonaws.com"

  lifecycle {
    prevent_destroy = true
  }
}
