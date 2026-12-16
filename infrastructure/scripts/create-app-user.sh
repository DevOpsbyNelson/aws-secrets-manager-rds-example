#!/bin/bash
# One-time, per stage: create the app user in PostgreSQL with the password from its secret,
# so the rotation function can take over. Afterwards set app_user_rotation_enabled = true and apply.
#
# Usage: ENVIRONMENT=development ./scripts/create-app-user.sh
#
# Needs network access to the database (it is private): run it from a host in the VPC, an AWS
# CloudShell VPC environment, or through an SSM port forward and DB_HOST=localhost.
#
#   DB_HOST / DB_PORT  override the endpoint (e.g. localhost for a tunnel)
# Requires: tofu (or TF_BIN), aws, jq, psql.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/common.sh"

for cmd in aws jq psql "$TF_BIN"; do
  command -v "$cmd" >/dev/null || { echo "ERROR: $cmd is required" >&2; exit 1; }
done

bash "$SCRIPT_DIR/terraform-init.sh" >/dev/null
cd "$INFRA_DIR"

output() { "$TF_BIN" output -raw "$1"; }

APP_SECRET_ARN="$(output app_user_secret_arn)"
MASTER_SECRET_ARN="$(output master_user_secret_arn)"
DB_NAME="$(output db_name)"
HOST="${DB_HOST:-$(output db_address)}"
PORT="${DB_PORT:-$(output db_port)}"

if [ -z "$APP_SECRET_ARN" ] || [ "$APP_SECRET_ARN" = "null" ]; then
  echo "ERROR: this stage has no app user (app_username is null)." >&2
  exit 1
fi

secret() { aws secretsmanager get-secret-value --secret-id "$1" --query SecretString --output text; }
APP_SECRET="$(secret "$APP_SECRET_ARN")"
MASTER_SECRET="$(secret "$MASTER_SECRET_ARN")"

APP_USER="$(jq -r .username <<<"$APP_SECRET")"
if [[ "$APP_USER" == *_clone ]]; then
  echo "The secret already points at $APP_USER: rotation is running, nothing to do."
  exit 0
fi

echo "Creating PostgreSQL user $APP_USER on $HOST:$PORT/$DB_NAME ($ENVIRONMENT)..."

# Passwords go through stdin and PGPASSWORD, never the command line.
# The generated passwords contain no quotes or backslashes, so psql's \set takes them as is.
PGPASSWORD="$(jq -r .password <<<"$MASTER_SECRET")" psql \
  "host=$HOST port=$PORT dbname=$DB_NAME user=$(jq -r .username <<<"$MASTER_SECRET") sslmode=require" \
  --no-psqlrc --quiet <<SQL
\set ON_ERROR_STOP on
\set app_user '$APP_USER'
\set app_password '$(jq -r .password <<<"$APP_SECRET")'
\set db_name '$DB_NAME'

-- Create the user, or reset its password to the secret's value when it already exists.
SELECT format('CREATE ROLE %I WITH LOGIN PASSWORD %L', :'app_user', :'app_password')
 WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'app_user') \gexec
SELECT format('ALTER ROLE %I WITH LOGIN PASSWORD %L', :'app_user', :'app_password')
 WHERE EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'app_user') \gexec

-- Privileges go to this role; the rotation function grants the role to <user>_clone,
-- so both alternating users always have the same rights. Adjust to what your app needs.
GRANT CONNECT ON DATABASE :"db_name" TO :"app_user";
GRANT USAGE, CREATE ON SCHEMA public TO :"app_user";
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO :"app_user";
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO :"app_user";
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO :"app_user";
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO :"app_user";
SQL

echo "Done. Now turn rotation on for $ENVIRONMENT:"
echo "  ENVIRONMENT=$ENVIRONMENT TF_VAR_app_user_rotation_enabled=true ./scripts/terraform-run.sh apply"
echo "(in CI: add \"app_user_rotation_enabled\": true to the environment's TFVARS_JSON secret)"
