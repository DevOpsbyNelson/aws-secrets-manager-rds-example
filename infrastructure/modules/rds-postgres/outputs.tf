output "endpoint" {
  description = "Connection endpoint (host:port)."
  value       = aws_db_instance.this.endpoint
}

output "address" {
  description = "Hostname of the instance."
  value       = aws_db_instance.this.address
}

output "port" {
  description = "Database port."
  value       = aws_db_instance.this.port
}

output "db_name" {
  description = "Name of the initial database."
  value       = aws_db_instance.this.db_name
}

output "username" {
  description = "Master username."
  value       = aws_db_instance.this.username
}

output "master_user_secret_arn" {
  description = "ARN of the Secrets Manager secret holding the master credentials."
  value       = try(aws_db_instance.this.master_user_secret[0].secret_arn, null)
}

output "master_password_rotation_days" {
  description = "Rotation interval of the master password in days (null = not managed here)."
  value       = one(aws_secretsmanager_secret_rotation.master[*].rotation_rules[0].automatically_after_days)
}

output "app_user_secret_arn" {
  description = "ARN of the app user's secret (null when there is no app user)."
  value       = one(aws_secretsmanager_secret.app_user[*].arn)
}

output "app_user_rotation_days" {
  description = "Rotation interval of the app user's password (null while rotation is off)."
  value       = one(aws_secretsmanager_secret_rotation.app_user[*].rotation_rules[0].automatically_after_days)
}

output "rotation_function_arn" {
  description = "ARN of the rotation Lambda function."
  value       = one(aws_serverlessapplicationrepository_cloudformation_stack.rotation[*].outputs["RotationLambdaARN"])
}

output "kms_key_arn" {
  description = "Customer-managed KMS key for storage, Performance Insights and both secrets."
  value       = aws_kms_key.this.arn
}

output "instance_identifier" {
  description = "Identifier of the DB instance."
  value       = aws_db_instance.this.identifier
}

output "instance_arn" {
  description = "ARN of the DB instance."
  value       = aws_db_instance.this.arn
}

output "security_group_id" {
  description = "Security group attached to the instance."
  value       = aws_security_group.this.id
}

output "deletion_protection" {
  description = "Whether deletion protection is on."
  value       = aws_db_instance.this.deletion_protection
}

output "final_snapshot_identifier" {
  description = "Name of the snapshot taken when the instance is deleted (null when skipped)."
  value       = aws_db_instance.this.final_snapshot_identifier
}
