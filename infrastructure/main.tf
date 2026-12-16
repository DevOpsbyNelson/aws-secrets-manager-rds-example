data "aws_vpc" "selected" {
  id      = var.vpc_id
  default = var.vpc_id == null ? true : null
}

data "aws_subnets" "selected" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.selected.id]
  }
}

module "postgres" {
  source = "./modules/rds-postgres"

  name       = local.name_prefix
  vpc_id     = data.aws_vpc.selected.id
  subnet_ids = length(var.subnet_ids) > 0 ? var.subnet_ids : data.aws_subnets.selected.ids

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
  performance_insights_enabled = local.stage_settings.performance_insights_enabled
  monitoring_interval          = local.stage_settings.monitoring_interval
  kms_deletion_window_days     = local.stage_settings.deletion_protection ? 30 : 7
}
