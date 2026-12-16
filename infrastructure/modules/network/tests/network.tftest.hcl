# Unit tests for the per-stage private network. The AWS provider is mocked.
# Run from infrastructure/modules/network: tofu init && tofu test

mock_provider "aws" {
  mock_data "aws_availability_zones" {
    defaults = {
      names = ["us-east-1a", "us-east-1b", "us-east-1c"]
    }
  }

  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "123456789012"
    }
  }

  mock_data "aws_partition" {
    defaults = {
      partition = "aws"
    }
  }

  mock_data "aws_region" {
    defaults = {
      region = "us-east-1"
    }
  }

  mock_resource "aws_kms_key" {
    defaults = {
      arn    = "arn:aws:kms:us-east-1:123456789012:key/11111111-2222-3333-4444-555555555555"
      key_id = "11111111-2222-3333-4444-555555555555"
    }
  }

  mock_resource "aws_cloudwatch_log_group" {
    defaults = {
      arn = "arn:aws:logs:us-east-1:123456789012:log-group:/aws/vpc-flow-logs/acme-development-postgres"
    }
  }

  mock_resource "aws_iam_role" {
    defaults = {
      arn = "arn:aws:iam::123456789012:role/acme-development-postgres-flow-logs"
    }
  }
}

variables {
  name = "acme-development-postgres"
}

run "private_subnets_in_separate_zones" {
  command = plan

  assert {
    condition     = length(aws_subnet.private) == 2 && length(distinct(aws_subnet.private[*].availability_zone)) == 2
    error_message = "One subnet in each of 2 zones by default."
  }

  assert {
    condition     = aws_subnet.private[0].cidr_block == "10.40.0.0/20" && aws_subnet.private[1].cidr_block == "10.40.16.0/20"
    error_message = "Subnets are carved from the VPC CIDR without overlapping."
  }

  assert {
    condition     = alltrue([for s in aws_subnet.private : s.map_public_ip_on_launch == false])
    error_message = "Subnets must not assign public IPs."
  }

  assert {
    condition     = aws_vpc.this.enable_dns_support && aws_vpc.this.enable_dns_hostnames
    error_message = "DNS must be on for the Secrets Manager endpoint's private DNS name."
  }
}

run "no_route_to_the_internet" {
  command = plan

  assert {
    condition     = length(aws_default_security_group.this.ingress) == 0 && length(aws_default_security_group.this.egress) == 0
    error_message = "The default security group must have no rules."
  }
}

run "flow_logs_are_encrypted_and_kept" {
  command = plan

  assert {
    condition     = aws_flow_log.this.traffic_type == "ALL" && aws_flow_log.this.log_destination_type == "cloud-watch-logs"
    error_message = "All traffic is logged to CloudWatch Logs."
  }

  assert {
    condition     = aws_cloudwatch_log_group.flow_logs.name == "/aws/vpc-flow-logs/acme-development-postgres" && aws_cloudwatch_log_group.flow_logs.retention_in_days == 365
    error_message = "Flow logs are kept for a year in the stage's log group."
  }

  assert {
    condition     = aws_kms_key.flow_logs.enable_key_rotation
    error_message = "The flow logs key rotates."
  }

  assert {
    condition = (
      jsondecode(aws_kms_key.flow_logs.policy).Statement[1].Condition.ArnEquals["kms:EncryptionContext:aws:logs:arn"] ==
      "arn:aws:logs:us-east-1:123456789012:log-group:/aws/vpc-flow-logs/acme-development-postgres"
    )
    error_message = "CloudWatch Logs may use the key only for this log group."
  }

  assert {
    condition     = aws_iam_role.flow_logs.name == "acme-development-postgres-flow-logs"
    error_message = "The flow logs role name must match what the deploy role may manage."
  }
}

run "three_zones" {
  command = plan

  variables {
    az_count = 3
  }

  assert {
    condition     = length(aws_subnet.private) == 3
    error_message = "az_count sets the number of subnets."
  }
}

run "too_many_zones_for_the_region" {
  command = plan

  variables {
    az_count = 4
  }

  expect_failures = [aws_vpc.this]
}

run "rejects_a_single_zone" {
  command = plan

  variables {
    az_count = 1
  }

  expect_failures = [var.az_count]
}
