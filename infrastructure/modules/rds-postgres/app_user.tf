# Application user with its own Secrets Manager secret, rotated by AWS's
# "PostgreSQL alternating users" (multi-user) rotation function.
#
# On each rotation the function logs in with the master secret and alternates between
# <app_username> and <app_username>_clone: it sets a new password on the user that is NOT in use,
# then marks that version AWSCURRENT. Connections using the previous credentials keep working
# until the next rotation, so apps never see a failed login during rotation.
#
# The user must exist before rotation is turned on (the function copies its grants to the clone):
# db_bootstrap.tf creates it during the same apply.

locals {
  app_user_enabled     = var.app_username != null
  app_rotation_enabled = local.app_user_enabled && var.app_user_rotation_enabled
  rotation_name        = "${var.name}-postgres-rotation"
}

data "aws_region" "current" {}
data "aws_partition" "current" {}

# --- Secret ----------------------------------------------------------------------

# Ephemeral: the initial password is generated at apply time and written straight into
# Secrets Manager (write-only attribute). It is never stored in the state.
ephemeral "random_password" "app_user" {
  count = local.app_user_enabled ? 1 : 0

  length = 32
  # No quotes, backslash, slash, @ or space: they break connection strings and the bootstrap script.
  override_special = "!#$%&*()-_=+[]{}<>:?"
}

resource "aws_secretsmanager_secret" "app_user" {
  count = local.app_user_enabled ? 1 : 0

  name                    = "${var.name}-postgres-${var.app_username}"
  description             = "Credentials of PostgreSQL user ${var.app_username} on ${var.name}; rotated by ${local.rotation_name}."
  recovery_window_in_days = var.secret_recovery_window_days
  kms_key_id              = aws_kms_key.this.arn
}

resource "aws_secretsmanager_secret_version" "app_user" {
  count = local.app_user_enabled ? 1 : 0

  secret_id = aws_secretsmanager_secret.app_user[0].id

  # Format expected by the rotation function; masterarn points at the RDS-managed master secret.
  secret_string_wo = jsonencode({
    engine    = "postgres"
    host      = aws_db_instance.this.address
    port      = aws_db_instance.this.port
    dbname    = var.db_name
    username  = var.app_username
    password  = ephemeral.random_password.app_user[0].result
    masterarn = aws_db_instance.this.master_user_secret[0].secret_arn
  })
  # Bump to write a fresh initial secret (e.g. after replacing the instance). Rotation writes
  # later versions itself; OpenTofu never reads them back.
  secret_string_wo_version = var.app_user_secret_version
}

# --- Rotation function (AWS Serverless Application Repository) -----------------------

resource "aws_security_group" "rotation_lambda" {
  #checkov:skip=CKV2_AWS_5:Attached to the rotation Lambda through the SAR stack's vpcSecurityGroupIds parameter, which Checkov cannot follow.
  count = local.app_user_enabled ? 1 : 0

  name        = "${local.rotation_name}-lambda"
  description = "Secrets Manager rotation function for ${var.name} PostgreSQL"
  vpc_id      = var.vpc_id
}

resource "aws_vpc_security_group_egress_rule" "rotation_lambda" {
  count = local.app_user_enabled ? 1 : 0

  security_group_id = aws_security_group.rotation_lambda[0].id
  description       = "PostgreSQL and the Secrets Manager endpoint"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

resource "aws_vpc_security_group_ingress_rule" "db_from_rotation_lambda" {
  count = local.app_user_enabled ? 1 : 0

  security_group_id            = aws_security_group.this.id
  description                  = "PostgreSQL from the rotation function"
  referenced_security_group_id = aws_security_group.rotation_lambda[0].id
  from_port                    = var.port
  to_port                      = var.port
  ip_protocol                  = "tcp"
}

resource "aws_serverlessapplicationrepository_cloudformation_stack" "rotation" {
  count = local.app_user_enabled ? 1 : 0

  # CloudFormation names the stack "serverlessrepo-<name>".
  name             = local.rotation_name
  application_id   = "arn:aws:serverlessrepo:us-east-1:297356227824:applications/SecretsManagerRDSPostgreSQLRotationMultiUser"
  semantic_version = var.rotation_function_version
  capabilities     = ["CAPABILITY_IAM", "CAPABILITY_RESOURCE_POLICY"]

  parameters = {
    functionName          = local.rotation_name
    endpoint              = "https://secretsmanager.${data.aws_region.current.region}.${data.aws_partition.current.dns_suffix}"
    vpcSubnetIds          = join(",", var.subnet_ids)
    vpcSecurityGroupIds   = aws_security_group.rotation_lambda[0].id
    masterSecretArn       = aws_db_instance.this.master_user_secret[0].secret_arn
    masterSecretKmsKeyArn = aws_kms_key.this.arn # the function decrypts the master secret...
    kmsKeyArn             = aws_kms_key.this.arn # ...and reads/writes the app user secret
    excludeCharacters     = "/@\"'\\ "
  }
}

# --- Private path from the function to Secrets Manager -------------------------------
# The function runs in the VPC without a public IP. This interface endpoint lets it reach
# Secrets Manager without a NAT gateway. Turn it off if the VPC already has one.

# Looked up only when the caller doesn't say which subnets to use (subnets created in the same
# apply have no IDs at plan time, so they can't be looked up).
data "aws_subnet" "selected" {
  for_each = local.app_user_enabled && var.create_secretsmanager_vpc_endpoint && var.endpoint_subnet_ids == null ? toset(var.subnet_ids) : toset([])

  id = each.value
}

locals {
  # Interface endpoints accept one subnet per availability zone.
  endpoint_subnet_ids = var.endpoint_subnet_ids != null ? var.endpoint_subnet_ids : [
    for az, ids in { for s in data.aws_subnet.selected : s.availability_zone => s.id... } : ids[0]
  ]
}

resource "aws_security_group" "secretsmanager_endpoint" {
  count = local.app_user_enabled && var.create_secretsmanager_vpc_endpoint ? 1 : 0

  name        = "${var.name}-secretsmanager-endpoint"
  description = "HTTPS from the ${var.name} rotation function to Secrets Manager"
  vpc_id      = var.vpc_id
}

resource "aws_vpc_security_group_ingress_rule" "secretsmanager_endpoint" {
  count = local.app_user_enabled && var.create_secretsmanager_vpc_endpoint ? 1 : 0

  security_group_id            = aws_security_group.secretsmanager_endpoint[0].id
  description                  = "HTTPS from the rotation function"
  referenced_security_group_id = aws_security_group.rotation_lambda[0].id
  from_port                    = 443
  to_port                      = 443
  ip_protocol                  = "tcp"
}

resource "aws_vpc_endpoint" "secretsmanager" {
  count = local.app_user_enabled && var.create_secretsmanager_vpc_endpoint ? 1 : 0

  vpc_id              = var.vpc_id
  service_name        = "com.amazonaws.${data.aws_region.current.region}.secretsmanager"
  vpc_endpoint_type   = "Interface"
  private_dns_enabled = true
  subnet_ids          = local.endpoint_subnet_ids
  security_group_ids  = [aws_security_group.secretsmanager_endpoint[0].id]

  tags = {
    Name = "${var.name}-secretsmanager"
  }
}

# --- Schedule ---------------------------------------------------------------------

resource "aws_secretsmanager_secret_rotation" "app_user" {
  count = local.app_rotation_enabled ? 1 : 0

  secret_id           = aws_secretsmanager_secret.app_user[0].id
  rotation_lambda_arn = aws_serverlessapplicationrepository_cloudformation_stack.rotation[0].outputs["RotationLambdaARN"]

  # Enabling rotation only test-runs the function; the first real rotation follows the schedule.
  rotate_immediately = false

  rotation_rules {
    automatically_after_days = var.app_user_rotation_days
  }

  depends_on = [
    aws_secretsmanager_secret_version.app_user,
    aws_vpc_security_group_ingress_rule.db_from_rotation_lambda,
    aws_vpc_endpoint.secretsmanager,
    aws_lambda_invocation.db_bootstrap, # the user must exist before rotation is turned on
  ]
}
