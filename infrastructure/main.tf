# --- Network ------------------------------------------------------------------------
# Without vpc_id each stage gets its own private VPC (modules/network), so a deploy needs no
# pre-existing network. With vpc_id the database goes into that VPC instead.

locals {
  create_vpc = var.vpc_id == null
}

module "network" {
  source = "./modules/network"
  count  = local.create_vpc ? 1 : 0

  name                     = "${local.name_prefix}-postgres"
  cidr_block               = var.vpc_cidr_block
  az_count                 = var.vpc_az_count
  flow_logs_retention_days = var.flow_logs_retention_days
  kms_deletion_window_days = local.stage_settings.deletion_protection ? 30 : 7
}

data "aws_subnets" "existing" {
  count = local.create_vpc || length(var.subnet_ids) > 0 ? 0 : 1

  filter {
    name   = "vpc-id"
    values = [var.vpc_id]
  }
}

locals {
  vpc_id = local.create_vpc ? module.network[0].vpc_id : var.vpc_id
  subnet_ids = (
    local.create_vpc ? module.network[0].subnet_ids :
    length(var.subnet_ids) > 0 ? var.subnet_ids : data.aws_subnets.existing[0].ids
  )
}

module "postgres" {
  source = "./modules/rds-postgres"

  name       = local.name_prefix
  vpc_id     = local.vpc_id
  subnet_ids = local.subnet_ids
  # The created VPC has exactly one subnet per zone, so the endpoint can use them all as they are.
  endpoint_subnet_ids = local.create_vpc ? module.network[0].subnet_ids : null

  allowed_cidr_blocks        = var.allowed_cidr_blocks
  allowed_security_group_ids = var.allowed_security_group_ids

  db_name        = var.db_name
  username       = var.db_username
  engine_version = var.engine_version

  master_password_rotation_days = var.master_password_rotation_days

  app_username                       = var.app_username
  app_user_rotation_enabled          = var.app_user_rotation_enabled
  app_user_rotation_days             = var.app_user_rotation_days
  create_secretsmanager_vpc_endpoint = var.create_secretsmanager_vpc_endpoint
  # Protected stages keep a deleted secret restorable; others free the name at once for re-creation.
  secret_recovery_window_days = local.stage_settings.deletion_protection ? 30 : 0

  backup_window      = var.backup_window
  maintenance_window = var.maintenance_window

  instance_class               = local.stage_settings.instance_class
  allocated_storage            = local.stage_settings.allocated_storage
  max_allocated_storage        = local.stage_settings.max_allocated_storage
  multi_az                     = local.stage_settings.multi_az
  backup_retention_period      = local.stage_settings.backup_retention_period
  deletion_protection          = local.stage_settings.deletion_protection && !var.deletion_protection_override
  skip_final_snapshot          = local.stage_settings.skip_final_snapshot
  final_snapshot_suffix        = var.final_snapshot_suffix
  performance_insights_enabled = local.stage_settings.performance_insights_enabled
  monitoring_interval          = local.stage_settings.monitoring_interval
  kms_deletion_window_days     = local.stage_settings.deletion_protection ? 30 : 7
}
