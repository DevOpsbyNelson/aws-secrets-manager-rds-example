# Private network for one stage's database, used when no vpc_id is given.
#
# The subnets are isolated: no internet gateway and no NAT gateway, only the VPC's local route.
# The database is reachable inside the VPC only; the rotation function reaches Secrets Manager
# through the interface endpoint the rds-postgres module creates.

# A closed list of zones (<region>a, <region>b, ...): a zone AWS adds later never changes which
# zones the subnets use, so the subnets (and the database's subnet group) are never replaced.
data "aws_availability_zones" "available" {
  state = "available"

  filter {
    name   = "zone-name"
    values = [for s in var.availability_zone_suffixes : "${data.aws_region.current.region}${s}"]
  }

  # Only regular zones: Local and Wavelength zones don't support RDS subnet groups.
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

locals {
  # Capped at the zones available so the precondition below can report a shortage clearly.
  azs = slice(data.aws_availability_zones.available.names, 0, min(var.az_count, length(data.aws_availability_zones.available.names)))
}

resource "aws_vpc" "this" {
  cidr_block = var.cidr_block

  # Required for the Secrets Manager endpoint's private DNS name.
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "${var.name}-vpc"
  }

  lifecycle {
    precondition {
      condition     = length(data.aws_availability_zones.available.names) >= var.az_count
      error_message = "The region has ${length(data.aws_availability_zones.available.names)} available zones; az_count is ${var.az_count}."
    }
  }
}

resource "aws_subnet" "private" {
  count = length(local.azs)

  vpc_id                  = aws_vpc.this.id
  availability_zone       = local.azs[count.index]
  cidr_block              = cidrsubnet(var.cidr_block, var.subnet_newbits, count.index)
  map_public_ip_on_launch = false

  tags = {
    Name = "${var.name}-private-${local.azs[count.index]}"
    Tier = "private"
  }
}

# The default security group allows all traffic between its members: remove every rule so
# nothing can use it by accident. Every resource gets its own security group.
resource "aws_default_security_group" "this" {
  vpc_id = aws_vpc.this.id

  tags = {
    Name = "${var.name}-default-deny"
  }
}
