# Mock only AWS API effects. Exercise Terraform expressions and resource wiring.
mock_provider "aws" {}

run "two_az_network_contract" {
  command = apply

  assert {
    condition     = length(output.handoff.zones) == 2
    error_message = "The network must publish a usable handoff for both Availability Zones."
  }

  assert {
    condition = alltrue([
      for key, subnet in aws_subnet.app :
      !subnet.map_public_ip_on_launch &&
      aws_route_table_association.app[key].route_table_id == aws_route_table.app[key].id &&
      one(aws_route_table.app[key].route).nat_gateway_id == aws_nat_gateway.this[key].id &&
      aws_nat_gateway.this[key].subnet_id == aws_subnet.public[key].id &&
      subnet.availability_zone == aws_subnet.public[key].availability_zone
    ])
    error_message = "Private app subnets must egress through the NAT in their own AZ."
  }

  assert {
    condition = alltrue([
      for key, subnet in aws_subnet.data :
      !subnet.map_public_ip_on_launch &&
      length(aws_route_table.data[key].route) == 0 &&
      aws_route_table_association.data[key].route_table_id == aws_route_table.data[key].id &&
      !contains(keys(subnet.tags), "karpenter.sh/discovery")
    ])
    error_message = "Data subnets must be isolated from internet routes and Karpenter discovery."
  }

  assert {
    condition = (
      output.handoff.zones.a.app_cidr == "10.0.11.0/24" &&
      output.handoff.zones.c.app_cidr == "10.0.22.0/24" &&
      output.handoff.zones.a.data_cidr == "10.0.12.0/24" &&
      output.handoff.zones.c.data_cidr == "10.0.23.0/24"
    )
    error_message = "The handoff must preserve the diagram's non-overlapping app/data CIDRs."
  }
}

run "reject_invalid_network_size" {
  command = plan
  variables {
    vpc_cidr = "10.0.0.0/24"
  }
  expect_failures = [var.vpc_cidr]
}

run "preserves_existing_commerce_subnet_ranges" {
  command = plan
  variables {
    name     = "commerce-dev"
    vpc_cidr = "10.70.0.0/16"
    subnet_cidrs = {
      a = { public = "10.70.0.0/24", app = "10.70.16.0/20", data = "10.70.48.0/24" }
      c = { public = "10.70.1.0/24", app = "10.70.32.0/20", data = "10.70.49.0/24" }
    }
  }
  assert {
    condition = (
      output.handoff.zones.a.public_cidr == "10.70.0.0/24" &&
      output.handoff.zones.a.app_cidr == "10.70.16.0/20" &&
      output.handoff.zones.c.app_cidr == "10.70.32.0/20" &&
      output.handoff.zones.c.data_cidr == "10.70.49.0/24"
    )
    error_message = "Importing the existing VPC must preserve the existing /20 app subnets and /24 public/data subnets."
  }
}
