# The master password lives in a Secrets Manager secret that RDS creates and owns
# (manage_master_user_password = true on the instance). Secrets Manager rotates it natively:
# no Lambda function is needed, and RDS updates the database password in the same step.
#
# Applications should read the secret at connect time (or cache it briefly) instead of storing
# the password, because it changes on every rotation.
resource "aws_secretsmanager_secret_rotation" "master" {
  count = var.master_password_rotation_days != null ? 1 : 0

  secret_id = aws_db_instance.this.master_user_secret[0].secret_arn

  # Don't rotate during apply; the first rotation happens on the schedule.
  rotate_immediately = false

  rotation_rules {
    automatically_after_days = var.master_password_rotation_days
  }
}
