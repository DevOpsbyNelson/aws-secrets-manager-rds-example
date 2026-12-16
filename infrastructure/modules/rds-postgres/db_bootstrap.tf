# Creates the app user in PostgreSQL during apply, so its password rotation can be turned on in
# the same run with nothing done by hand.
#
# The database is private, so the work runs in a small Lambda function inside the VPC (with the
# rotation function's security group, which may reach the database and the Secrets Manager
# endpoint). OpenTofu invokes it once per instance, after the app user secret is written and
# before rotation is turned on. It reads both secrets itself: no password passes through OpenTofu.
# Source: functions/db_bootstrap (Python standard library only, no build step).

locals {
  bootstrap_enabled = local.app_user_enabled
  bootstrap_name    = "${var.name}-postgres-db-bootstrap"
  bootstrap_log_arn = "arn:${data.aws_partition.current.partition}:logs:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:log-group:/aws/lambda/${local.bootstrap_name}"
}

data "archive_file" "db_bootstrap" {
  count = local.bootstrap_enabled ? 1 : 0

  type        = "zip"
  source_dir  = "${path.module}/functions/db_bootstrap"
  excludes    = ["tests", "tests/**", "__pycache__", "__pycache__/**"]
  output_path = "${path.root}/.build/${local.bootstrap_name}.zip"
}

# Encrypted with the database's KMS key (its key policy lets CloudWatch Logs use it for this group).
resource "aws_cloudwatch_log_group" "db_bootstrap" {
  count = local.bootstrap_enabled ? 1 : 0

  name              = "/aws/lambda/${local.bootstrap_name}"
  retention_in_days = var.log_retention_days
  kms_key_id        = aws_kms_key.this.arn
}

resource "aws_iam_role" "db_bootstrap" {
  count = local.bootstrap_enabled ? 1 : 0

  name        = local.bootstrap_name
  description = "Runs ${local.bootstrap_name}: creates the app user of ${var.name} PostgreSQL."

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = {
        StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id }
      }
    }]
  })
}

# Network interfaces in the VPC (AWS's managed policy for VPC functions).
resource "aws_iam_role_policy_attachment" "db_bootstrap_vpc" {
  count = local.bootstrap_enabled ? 1 : 0

  role       = aws_iam_role.db_bootstrap[0].name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

resource "aws_iam_role_policy" "db_bootstrap" {
  count = local.bootstrap_enabled ? 1 : 0

  name = "read-secrets-write-logs"
  role = aws_iam_role.db_bootstrap[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "ReadDatabaseSecrets"
        Effect = "Allow"
        Action = ["secretsmanager:GetSecretValue"]
        Resource = [
          aws_db_instance.this.master_user_secret[0].secret_arn,
          aws_secretsmanager_secret.app_user[0].arn,
        ]
      },
      {
        # Both secrets are encrypted with the database's key.
        Sid      = "DecryptSecrets"
        Effect   = "Allow"
        Action   = ["kms:Decrypt"]
        Resource = [aws_kms_key.this.arn]
      },
      {
        Sid      = "WriteLogs"
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = ["${aws_cloudwatch_log_group.db_bootstrap[0].arn}:*"]
      },
    ]
  })
}

resource "aws_lambda_function" "db_bootstrap" {
  #checkov:skip=CKV_AWS_115:Invoked once per instance by OpenTofu; a reserved concurrency would only take capacity from the account's unreserved pool.
  #checkov:skip=CKV_AWS_116:Invoked synchronously by OpenTofu, which reports a failure itself; there is no asynchronous event to keep.
  #checkov:skip=CKV_AWS_272:The code is deployed from this repository by the reviewed pipeline; code signing would need a signing profile for one internal function.
  count = local.bootstrap_enabled ? 1 : 0

  function_name    = local.bootstrap_name
  description      = "Creates the PostgreSQL app user of ${var.name} from its Secrets Manager secret."
  role             = aws_iam_role.db_bootstrap[0].arn
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "db_bootstrap.handler"
  filename         = data.archive_file.db_bootstrap[0].output_path
  source_code_hash = data.archive_file.db_bootstrap[0].output_base64sha256
  timeout          = 60
  memory_size      = 128

  vpc_config {
    subnet_ids         = var.subnet_ids
    security_group_ids = [aws_security_group.rotation_lambda[0].id]
  }

  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.db_bootstrap[0].name
  }

  tracing_config {
    mode = "PassThrough"
  }

  depends_on = [
    aws_iam_role_policy.db_bootstrap,
    aws_iam_role_policy_attachment.db_bootstrap_vpc,
  ]
}

# Runs the function during apply. Runs again only when the instance is replaced, the user name or
# the initial secret version changes, or the function's code changes (it is idempotent, and does
# nothing once rotation has switched the secret to <user>_clone).
resource "aws_lambda_invocation" "db_bootstrap" {
  count = local.bootstrap_enabled ? 1 : 0

  function_name = aws_lambda_function.db_bootstrap[0].function_name
  input = jsonencode({
    master_secret_arn = aws_db_instance.this.master_user_secret[0].secret_arn
    app_secret_arn    = aws_secretsmanager_secret.app_user[0].arn
  })

  triggers = {
    instance       = aws_db_instance.this.resource_id
    username       = var.app_username
    secret_version = var.app_user_secret_version
    code           = data.archive_file.db_bootstrap[0].output_base64sha256
  }

  depends_on = [
    aws_secretsmanager_secret_version.app_user,
    aws_vpc_security_group_ingress_rule.db_from_rotation_lambda,
    aws_vpc_security_group_egress_rule.rotation_lambda,
    aws_vpc_endpoint.secretsmanager,
  ]
}
