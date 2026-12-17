# Tests for the per-stage (workspace) wiring of the root configuration. The AWS provider is mocked.
# `tofu test` always runs in the default workspace, so runs select a stage through var.stage.
# Run from infrastructure/: tofu init -backend=false && tofu test

mock_provider "aws" {
  mock_data "aws_partition" {
    defaults = {
      partition  = "aws"
      dns_suffix = "amazonaws.com"
    }
  }

  mock_resource "aws_kms_key" {
    defaults = {
      arn    = "arn:aws:kms:us-east-1:123456789012:key/11111111-2222-3333-4444-555555555555"
      key_id = "11111111-2222-3333-4444-555555555555"
    }
  }

  mock_resource "aws_iam_role" {
    defaults = {
      arn = "arn:aws:iam::123456789012:role/mock"
    }
  }

  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "123456789012"
    }
  }

  mock_data "aws_availability_zones" {
    defaults = {
      names = ["us-east-1a", "us-east-1b", "us-east-1c"]
    }
  }

  mock_resource "aws_cloudwatch_log_group" {
    defaults = {
      arn = "arn:aws:logs:us-east-1:123456789012:log-group:/aws/vpc-flow-logs/mock"
    }
  }

  mock_data "aws_vpc" {
    defaults = {
      id = "vpc-0123456789abcdef0"
    }
  }

  mock_data "aws_subnets" {
    defaults = {
      ids = ["subnet-aaaa", "subnet-bbbb", "subnet-cccc"]
    }
  }

  mock_resource "aws_serverlessapplicationrepository_cloudformation_stack" {
    defaults = {
      outputs = {
        RotationLambdaARN = "arn:aws:lambda:us-east-1:123456789012:function:rotation"
      }
    }
  }

  mock_data "aws_region" {
    defaults = {
      region = "us-east-1"
    }
  }

  mock_data "aws_subnet" {
    defaults = {
      availability_zone = "us-east-1a"
    }
  }

  # RDS returns the Secrets Manager secret it created for the master password.
  mock_resource "aws_db_instance" {
    defaults = {
      master_user_secret = [{
        secret_arn    = "arn:aws:secretsmanager:us-east-1:123456789012:secret:rds!db-1234-abcdef"
        secret_status = "active"
        kms_key_id    = "alias/aws/secretsmanager"
      }]
    }
  }
}

run "default_workspace_is_rejected" {
  command = plan

  expect_failures = [terraform_data.stage_guard]
}

run "unknown_stage_is_rejected" {
  command = plan

  variables {
    stage = "qa"
  }

  expect_failures = [terraform_data.stage_guard]
}

run "development" {
  command = plan

  variables {
    stage = "development"
  }

  assert {
    condition     = module.postgres.instance_identifier == "marketplace-development-postgres"
    error_message = "Instance identifier must include project and stage."
  }

  assert {
    condition     = local.stage_settings.instance_class == "db.t4g.micro" && !local.stage_settings.multi_az
    error_message = "development must use a small single-AZ instance."
  }

  assert {
    condition     = module.postgres.deletion_protection == false
    error_message = "development must be easy to tear down."
  }

  assert {
    condition     = local.stage_settings.monitoring_interval == 0
    error_message = "Enhanced monitoring is off in development."
  }

  assert {
    condition     = output.stage == "development"
    error_message = "Outputs must report the stage."
  }
}

run "staging" {
  command = plan

  variables {
    stage = "staging"
  }

  assert {
    condition     = module.postgres.instance_identifier == "marketplace-staging-postgres"
    error_message = "Instance identifier must include project and stage."
  }

  assert {
    condition     = local.stage_settings.backup_retention_period == 7
    error_message = "staging must keep backups for 7 days."
  }
}

run "production" {
  command = plan

  variables {
    stage = "production"
  }

  assert {
    condition     = module.postgres.instance_identifier == "marketplace-production-postgres"
    error_message = "Instance identifier must include project and stage."
  }

  assert {
    condition     = local.stage_settings.multi_az && local.stage_settings.backup_retention_period == 30
    error_message = "production must be Multi-AZ with 30 days of backups."
  }

  assert {
    condition     = module.postgres.deletion_protection == true && local.stage_settings.skip_final_snapshot == false
    error_message = "production must be protected from deletion and keep a final snapshot."
  }

  assert {
    condition     = local.stage_settings.monitoring_interval == 60
    error_message = "production must have 60-second enhanced monitoring."
  }
}

run "deletion_protection_override_unlocks_production" {
  command = plan

  variables {
    stage                        = "production"
    deletion_protection_override = true
  }

  assert {
    condition     = module.postgres.deletion_protection == false
    error_message = "deletion_protection_override must let production be deleted."
  }

  assert {
    condition     = local.stage_config.deletion_protection == true
    error_message = "The override must not change the stage's own setting."
  }
}

run "final_snapshot_gets_a_unique_suffix" {
  command = plan

  variables {
    stage                 = "production"
    final_snapshot_suffix = "12345"
  }

  assert {
    condition     = module.postgres.final_snapshot_identifier == "marketplace-production-postgres-final-12345"
    error_message = "The final snapshot name must carry the suffix, so a second destroy does not collide."
  }
}

run "app_user_rotation_is_opt_in_per_stage" {
  command = plan

  variables {
    stage                     = "production"
    app_user_rotation_enabled = true
  }

  assert {
    condition     = module.postgres.app_user_rotation_days == 7
    error_message = "With rotation on, the app user's password rotates every 7 days."
  }

  assert {
    condition     = output.app_username == "app_user"
    error_message = "The default app user is app_user."
  }
}

run "project_name_is_validated" {
  command = plan

  variables {
    stage        = "development"
    project_name = "Invalid_Name"
  }

  expect_failures = [var.project_name]
}

run "creates_a_private_vpc_by_default" {
  command = plan

  variables {
    stage = "production"
  }

  assert {
    condition     = length(module.network) == 1
    error_message = "Without vpc_id each stage gets its own VPC."
  }

  assert {
    condition     = length(module.network[0].subnet_ids) == 2 && length(module.network[0].availability_zones) == 2
    error_message = "The created VPC has one private subnet in each of 2 zones."
  }

  assert {
    condition     = module.network[0].vpc_cidr_block == "10.40.0.0/16"
    error_message = "The created VPC uses vpc_cidr_block."
  }

  assert {
    condition     = length(data.aws_subnets.existing) == 0
    error_message = "No existing VPC is looked up when one is created."
  }
}

run "uses_an_existing_vpc" {
  command = plan

  variables {
    stage  = "staging"
    vpc_id = "vpc-0aaaaaaaaaaaaaaaa"
  }

  assert {
    condition     = length(module.network) == 0
    error_message = "With vpc_id no VPC is created."
  }

  assert {
    condition     = local.vpc_id == "vpc-0aaaaaaaaaaaaaaaa" && length(local.subnet_ids) == 3
    error_message = "With vpc_id the database uses that VPC and its subnets."
  }
}

run "subnet_ids_need_vpc_id" {
  command = plan

  variables {
    stage      = "development"
    subnet_ids = ["subnet-aaaa", "subnet-bbbb"]
  }

  expect_failures = [var.subnet_ids]
}
