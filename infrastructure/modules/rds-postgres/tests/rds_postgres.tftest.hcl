# Unit tests for the rds-postgres module. The AWS provider is mocked: no credentials needed,
# nothing is created. Run from modules/rds-postgres/: tofu init && tofu test

mock_provider "aws" {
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

  mock_resource "aws_db_instance" {
    defaults = {
      master_user_secret = [{
        secret_arn    = "arn:aws:secretsmanager:us-east-1:123456789012:secret:rds!db-1234-abcdef"
        secret_status = "active"
        kms_key_id    = "alias/aws/secretsmanager"
      }]
    }
  }

  mock_resource "aws_serverlessapplicationrepository_cloudformation_stack" {
    defaults = {
      outputs = {
        RotationLambdaARN = "arn:aws:lambda:us-east-1:123456789012:function:app-test-postgres-rotation"
      }
    }
  }

  mock_data "aws_region" {
    defaults = {
      region = "us-east-1"
    }
  }

  mock_data "aws_partition" {
    defaults = {
      partition  = "aws"
      dns_suffix = "amazonaws.com"
    }
  }

  # Every mocked subnet reports the same AZ; the override below gives subnet-bbbb another one.
  mock_data "aws_subnet" {
    defaults = {
      availability_zone = "us-east-1a"
    }
  }
}

override_data {
  target = data.aws_subnet.selected["subnet-bbbb"]
  values = {
    availability_zone = "us-east-1b"
  }
}

variables {
  name       = "app-test"
  vpc_id     = "vpc-0123456789abcdef0"
  subnet_ids = ["subnet-aaaa", "subnet-bbbb"]
}

run "secure_defaults" {
  command = plan

  assert {
    condition     = aws_db_instance.this.manage_master_user_password == true
    error_message = "The master password must be managed by RDS in Secrets Manager."
  }

  assert {
    condition     = aws_db_instance.this.iam_database_authentication_enabled
    error_message = "IAM database authentication must be enabled."
  }

  assert {
    condition     = aws_db_instance.this.storage_encrypted && !aws_db_instance.this.publicly_accessible
    error_message = "Storage must be encrypted and the instance private by default."
  }

  assert {
    condition     = aws_db_instance.this.deletion_protection && !aws_db_instance.this.skip_final_snapshot
    error_message = "By default the instance is protected and keeps a final snapshot."
  }

  assert {
    condition     = aws_db_instance.this.final_snapshot_identifier == "${var.name}-postgres-final"
    error_message = "Without a suffix the final snapshot is <name>-postgres-final."
  }

  assert {
    condition     = anytrue([for p in aws_db_parameter_group.this.parameter : p.name == "rds.force_ssl" && p.value == "1"])
    error_message = "SSL must be enforced."
  }

  assert {
    condition     = aws_db_parameter_group.this.family == "postgres17"
    error_message = "Parameter group family must follow the engine major version."
  }
}

run "daily_backup_between_0130_and_0330_utc" {
  command = plan

  assert {
    condition     = aws_db_instance.this.backup_window == "01:30-03:30"
    error_message = "The daily backup must run between 01:30 and 03:30 UTC."
  }

  assert {
    condition     = aws_db_instance.this.maintenance_window == "sun:05:30-sun:06:30"
    error_message = "Maintenance must not overlap the backup window."
  }

  assert {
    condition     = aws_db_instance.this.backup_retention_period >= 1
    error_message = "Automated backups must be enabled (retention >= 1 day)."
  }
}

run "rotates_master_password_every_7_days" {
  assert {
    condition     = aws_secretsmanager_secret_rotation.master[0].rotation_rules[0].automatically_after_days == 7
    error_message = "The master password must rotate every 7 days by default."
  }

  assert {
    condition     = aws_secretsmanager_secret_rotation.master[0].secret_id == aws_db_instance.this.master_user_secret[0].secret_arn
    error_message = "Rotation must target the RDS-managed master secret."
  }

  assert {
    condition     = aws_secretsmanager_secret_rotation.master[0].rotate_immediately == false
    error_message = "Apply must not trigger a rotation."
  }

  assert {
    condition     = output.master_password_rotation_days == 7
    error_message = "The rotation interval must be reported."
  }
}

run "custom_rotation_interval" {
  variables {
    master_password_rotation_days = 30
  }

  assert {
    condition     = aws_secretsmanager_secret_rotation.master[0].rotation_rules[0].automatically_after_days == 30
    error_message = "The rotation interval must follow the variable."
  }
}

run "rotation_can_be_left_unmanaged" {
  command = plan

  variables {
    master_password_rotation_days = null
  }

  assert {
    condition     = length(aws_secretsmanager_secret_rotation.master) == 0
    error_message = "No rotation resource when master_password_rotation_days is null."
  }
}

run "access_rules" {
  command = plan

  variables {
    allowed_cidr_blocks        = ["10.0.0.0/16"]
    allowed_security_group_ids = ["sg-0aaaaaaaaaaaaaaaa"]
  }

  assert {
    condition     = aws_vpc_security_group_ingress_rule.cidr["10.0.0.0/16"].from_port == 5432
    error_message = "CIDR access must be on the database port."
  }

  assert {
    condition     = aws_vpc_security_group_ingress_rule.security_group["sg-0aaaaaaaaaaaaaaaa"].referenced_security_group_id == "sg-0aaaaaaaaaaaaaaaa"
    error_message = "Security group access must reference the given group."
  }
}

run "rejects_bad_rotation_interval" {
  command = plan

  variables {
    master_password_rotation_days = 0
  }

  expect_failures = [var.master_password_rotation_days]
}

run "rejects_single_subnet" {
  command = plan

  variables {
    subnet_ids = ["subnet-aaaa"]
  }

  expect_failures = [var.subnet_ids]
}

# --- Application user ----------------------------------------------------------

run "no_app_user_by_default" {
  command = plan

  assert {
    condition     = length(aws_secretsmanager_secret.app_user) == 0 && length(aws_serverlessapplicationrepository_cloudformation_stack.rotation) == 0
    error_message = "Without app_username nothing app-user related is created."
  }
}

run "app_user_secret_and_rotation_function" {
  command = plan

  variables {
    app_username = "app_user"
  }

  assert {
    condition     = aws_secretsmanager_secret.app_user[0].name == "app-test-postgres-app_user"
    error_message = "The app user gets its own secret."
  }

  assert {
    condition     = aws_secretsmanager_secret_version.app_user[0].secret_string_wo_version == 1
    error_message = "The initial secret is written once through the write-only attribute."
  }

  assert {
    condition     = endswith(aws_serverlessapplicationrepository_cloudformation_stack.rotation[0].application_id, "SecretsManagerRDSPostgreSQLRotationMultiUser")
    error_message = "Rotation must use AWS's alternating-users (multi-user) function."
  }

  assert {
    condition     = aws_serverlessapplicationrepository_cloudformation_stack.rotation[0].parameters["masterSecretArn"] == "arn:aws:secretsmanager:us-east-1:123456789012:secret:rds!db-1234-abcdef"
    error_message = "The function must use the RDS-managed master secret."
  }

  assert {
    condition     = aws_serverlessapplicationrepository_cloudformation_stack.rotation[0].parameters["vpcSubnetIds"] == "subnet-aaaa,subnet-bbbb"
    error_message = "The function must run in the database subnets."
  }

  assert {
    condition     = aws_vpc_security_group_ingress_rule.db_from_rotation_lambda[0].from_port == 5432
    error_message = "The function must be allowed to reach PostgreSQL."
  }

  assert {
    condition     = aws_vpc_endpoint.secretsmanager[0].service_name == "com.amazonaws.us-east-1.secretsmanager" && aws_vpc_endpoint.secretsmanager[0].private_dns_enabled
    error_message = "A private Secrets Manager endpoint must be created for the function."
  }

  assert {
    condition     = length(aws_vpc_endpoint.secretsmanager[0].subnet_ids) == 2
    error_message = "The endpoint gets one subnet per availability zone."
  }

  assert {
    condition     = length(aws_secretsmanager_secret_rotation.app_user) == 1 && length(aws_lambda_invocation.db_bootstrap) == 1
    error_message = "By default the user is created during apply and its rotation turned on."
  }
}

run "app_user_rotates_every_7_days" {
  command = plan

  variables {
    app_username              = "app_user"
    app_user_rotation_enabled = true
  }

  assert {
    condition     = aws_secretsmanager_secret_rotation.app_user[0].rotation_rules[0].automatically_after_days == 7
    error_message = "The app user's password must rotate every 7 days by default."
  }

  assert {
    condition     = aws_secretsmanager_secret_rotation.app_user[0].rotation_lambda_arn == "arn:aws:lambda:us-east-1:123456789012:function:app-test-postgres-rotation"
    error_message = "Rotation must use the deployed function."
  }

  assert {
    condition     = aws_secretsmanager_secret_rotation.app_user[0].rotate_immediately == false
    error_message = "Apply must not trigger a rotation."
  }

  assert {
    condition     = aws_secretsmanager_secret_rotation.master[0].rotation_rules[0].automatically_after_days == 7
    error_message = "The master password keeps rotating every 7 days too."
  }
}

run "db_bootstrap_function" {
  command = plan

  variables {
    app_username = "app_user"
  }

  assert {
    condition     = aws_lambda_function.db_bootstrap[0].function_name == "app-test-postgres-db-bootstrap" && aws_lambda_function.db_bootstrap[0].runtime == "python3.13"
    error_message = "The bootstrap function is named after the database."
  }

  assert {
    condition     = toset(aws_lambda_function.db_bootstrap[0].vpc_config[0].subnet_ids) == toset(["subnet-aaaa", "subnet-bbbb"])
    error_message = "The bootstrap function runs in the database subnets."
  }

  assert {
    condition     = jsondecode(aws_lambda_invocation.db_bootstrap[0].input).master_secret_arn == "arn:aws:secretsmanager:us-east-1:123456789012:secret:rds!db-1234-abcdef"
    error_message = "The function reads the RDS-managed master secret."
  }

  assert {
    condition     = !strcontains(aws_lambda_invocation.db_bootstrap[0].input, "password")
    error_message = "No password passes through OpenTofu: the function reads the secrets itself."
  }

  assert {
    condition     = aws_cloudwatch_log_group.db_bootstrap[0].name == "/aws/lambda/app-test-postgres-db-bootstrap" && aws_cloudwatch_log_group.db_bootstrap[0].retention_in_days == 365
    error_message = "The function logs to its own log group, kept a year."
  }

  assert {
    condition = (
      jsondecode(aws_kms_key.this.policy).Statement[1].Condition.ArnEquals["kms:EncryptionContext:aws:logs:arn"] ==
      "arn:aws:logs:us-east-1:123456789012:log-group:/aws/lambda/app-test-postgres-db-bootstrap"
    )
    error_message = "CloudWatch Logs may use the database key only for the bootstrap log group."
  }

  assert {
    condition     = length(jsondecode(aws_iam_role_policy.db_bootstrap[0].policy).Statement[0].Resource) == 2
    error_message = "The function may read only the master and app user secrets."
  }
}

run "rotation_can_be_turned_off" {
  command = plan

  variables {
    app_username              = "app_user"
    app_user_rotation_enabled = false
  }

  assert {
    condition     = length(aws_lambda_invocation.db_bootstrap) == 1 && length(aws_secretsmanager_secret_rotation.app_user) == 0
    error_message = "With rotation off the user is still created; only the rotation schedule is left out."
  }
}

run "existing_vpc_endpoint_can_be_reused" {
  command = plan

  variables {
    app_username                       = "app_user"
    create_secretsmanager_vpc_endpoint = false
  }

  assert {
    condition     = length(aws_vpc_endpoint.secretsmanager) == 0
    error_message = "No endpoint when create_secretsmanager_vpc_endpoint = false."
  }
}

run "rejects_bad_app_username" {
  command = plan

  variables {
    app_username = "App-User"
  }

  expect_failures = [var.app_username]
}

# --- Encryption and monitoring -------------------------------------------------

run "customer_managed_kms_key_everywhere" {
  variables {
    app_username                 = "app_user"
    performance_insights_enabled = true
  }

  assert {
    condition     = aws_kms_key.this.enable_key_rotation && aws_kms_alias.this.name == "alias/app-test-postgres"
    error_message = "The stage key must rotate yearly and have an alias."
  }

  assert {
    condition = alltrue([
      aws_db_instance.this.kms_key_id == aws_kms_key.this.arn,
      aws_db_instance.this.performance_insights_kms_key_id == aws_kms_key.this.arn,
      aws_db_instance.this.master_user_secret_kms_key_id == aws_kms_key.this.arn,
      aws_secretsmanager_secret.app_user[0].kms_key_id == aws_kms_key.this.arn,
    ])
    error_message = "Storage, Performance Insights and both secrets must use the stage's KMS key."
  }

  assert {
    condition     = aws_serverlessapplicationrepository_cloudformation_stack.rotation[0].parameters["kmsKeyArn"] == aws_kms_key.this.arn && aws_serverlessapplicationrepository_cloudformation_stack.rotation[0].parameters["masterSecretKmsKeyArn"] == aws_kms_key.this.arn
    error_message = "The rotation function must be allowed to use the stage's KMS key."
  }
}

run "enhanced_monitoring_on" {
  command = plan

  assert {
    condition     = aws_db_instance.this.monitoring_interval == 60 && length(aws_iam_role.monitoring) == 1
    error_message = "Enhanced monitoring runs every 60 seconds with its own role by default."
  }

  assert {
    condition     = endswith(aws_iam_role_policy_attachment.monitoring[0].policy_arn, ":policy/service-role/AmazonRDSEnhancedMonitoringRole")
    error_message = "The monitoring role uses AWS's RDS enhanced monitoring policy."
  }
}

run "enhanced_monitoring_off" {
  command = plan

  variables {
    monitoring_interval = 0
  }

  assert {
    condition     = aws_db_instance.this.monitoring_interval == 0 && length(aws_iam_role.monitoring) == 0
    error_message = "monitoring_interval = 0 turns enhanced monitoring off and creates no role."
  }
}
