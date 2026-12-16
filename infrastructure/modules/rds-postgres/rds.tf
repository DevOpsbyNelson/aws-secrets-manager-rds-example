locals {
  major_version = split(".", var.engine_version)[0]
}

resource "aws_db_parameter_group" "this" {
  # name_prefix lets create_before_destroy replace the group (e.g. on a major upgrade) without a name clash.
  name_prefix = "${var.name}-postgres${local.major_version}-"
  family      = "postgres${local.major_version}"
  description = "Parameters for ${var.name} PostgreSQL ${local.major_version}"

  dynamic "parameter" {
    for_each = var.parameters
    content {
      name  = parameter.key
      value = parameter.value
    }
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_db_instance" "this" {
  identifier = "${var.name}-postgres"

  engine         = "postgres"
  engine_version = var.engine_version
  instance_class = var.instance_class

  db_name  = var.db_name
  username = var.username
  port     = var.port

  # RDS generates the password and stores it in Secrets Manager; it never enters the state.
  manage_master_user_password = true

  allocated_storage     = var.allocated_storage
  max_allocated_storage = var.max_allocated_storage
  storage_type          = "gp3"
  storage_encrypted     = true

  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [aws_security_group.this.id]
  parameter_group_name   = aws_db_parameter_group.this.name
  publicly_accessible    = var.publicly_accessible
  multi_az               = var.multi_az

  backup_retention_period = var.backup_retention_period
  # Daily automated backup inside this window (UTC); kept for backup_retention_period days.
  backup_window         = var.backup_window
  maintenance_window    = var.maintenance_window
  copy_tags_to_snapshot = true

  auto_minor_version_upgrade  = true
  allow_major_version_upgrade = false

  performance_insights_enabled    = var.performance_insights_enabled
  enabled_cloudwatch_logs_exports = ["postgresql", "upgrade"]

  deletion_protection       = var.deletion_protection
  skip_final_snapshot       = var.skip_final_snapshot
  final_snapshot_identifier = var.skip_final_snapshot ? null : "${var.name}-postgres-final"
}
