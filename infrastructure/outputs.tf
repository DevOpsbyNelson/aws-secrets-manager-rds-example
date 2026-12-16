output "stage" {
  description = "Deployment stage (workspace) these outputs belong to."
  value       = local.stage
}

output "db_endpoint" {
  description = "Connection endpoint (host:port)."
  value       = module.postgres.endpoint
}

output "db_address" {
  description = "Hostname of the instance."
  value       = module.postgres.address
}

output "db_port" {
  description = "Port."
  value       = module.postgres.port
}

output "db_name" {
  description = "Name of the initial database."
  value       = module.postgres.db_name
}

output "db_username" {
  description = "Master username."
  value       = module.postgres.username
}

output "master_user_secret_arn" {
  description = "ARN of the Secrets Manager secret holding the master credentials."
  value       = module.postgres.master_user_secret_arn
}

output "master_password_rotation_days" {
  description = "Rotation interval of the master password in days."
  value       = module.postgres.master_password_rotation_days
}

output "app_username" {
  description = "Application user (the rotation alternates with <app_username>_clone)."
  value       = var.app_username
}

output "app_user_secret_arn" {
  description = "ARN of the app user's secret. Apps should read username and password from it at connect time."
  value       = module.postgres.app_user_secret_arn
}

output "app_user_rotation_days" {
  description = "Rotation interval of the app user's password (null while rotation is off)."
  value       = module.postgres.app_user_rotation_days
}

output "rotation_function_arn" {
  description = "ARN of the rotation Lambda function."
  value       = module.postgres.rotation_function_arn
}

output "kms_key_arn" {
  description = "Customer-managed KMS key of this stage (storage, Performance Insights, both secrets)."
  value       = module.postgres.kms_key_arn
}

output "security_group_id" {
  description = "Security group attached to the instance."
  value       = module.postgres.security_group_id
}

output "vpc_id" {
  description = "VPC of the database: the one created for the stage, or var.vpc_id."
  value       = local.vpc_id
}

output "subnet_ids" {
  description = "Subnets of the DB subnet group."
  value       = local.subnet_ids
}
