# IAM service-account role compatibility copy

Source: [terraform-aws-modules/terraform-aws-iam v5.60.0](https://github.com/terraform-aws-modules/terraform-aws-iam/tree/v5.60.0/modules/iam-role-for-service-accounts-eks), Apache-2.0 (see `LICENSE`).

This directory contains the upstream module's five Terraform files. Local compatibility changes, 2026-10-15:

- `main.tf`: replace deprecated `data.aws_region.current.name` with `data.aws_region.current.region`.
- `versions.tf`: require AWS provider `>= 6.0`, matching the caller's `~> 6.0` constraint.

Variables, outputs, IAM policy statements, resource names and resource addresses are unchanged. The caller retains the `load_balancer_controller_irsa_role` module name so existing state does not need to move. Using a checked-in copy makes the compatibility fix survive `terraform init` and a fresh checkout; do not patch `.terraform/modules` directly.

AWS provider reference: [v6 upgrade guide](https://github.com/hashicorp/terraform-provider-aws/blob/main/website/docs/guides/version-6-upgrade.html.markdown).

A future IAM module major-version upgrade needs its own plan review. It should not be mixed with fixing the destroy workflow.
