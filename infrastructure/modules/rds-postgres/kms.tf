# One customer-managed KMS key per database: storage, Performance Insights, the RDS-managed
# master secret and the app user secret. Rotated yearly by KMS.
#
# Changing kms_key_id on an existing instance replaces it (data loss without a snapshot restore).

data "aws_caller_identity" "current" {}

resource "aws_kms_key" "this" {
  description             = "${var.name} PostgreSQL: storage, Performance Insights and credentials secrets"
  enable_key_rotation     = true
  deletion_window_in_days = var.kms_deletion_window_days

  # KMS's default key policy, written out: the account's IAM policies decide who may use the key
  # (the deploy role, RDS and Secrets Manager through it, the rotation and bootstrap functions'
  # roles). CloudWatch Logs may also use it, only for the bootstrap function's log group.
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "EnableIamPolicies"
        Effect    = "Allow"
        Principal = { AWS = "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        Sid       = "CloudWatchLogs"
        Effect    = "Allow"
        Principal = { Service = "logs.${data.aws_region.current.region}.amazonaws.com" }
        Action    = ["kms:Encrypt*", "kms:Decrypt*", "kms:ReEncrypt*", "kms:GenerateDataKey*", "kms:Describe*"]
        Resource  = "*"
        Condition = {
          ArnEquals = { "kms:EncryptionContext:aws:logs:arn" = local.bootstrap_log_arn }
        }
      },
    ]
  })
}

resource "aws_kms_alias" "this" {
  name          = "alias/${var.name}-postgres"
  target_key_id = aws_kms_key.this.key_id
}
