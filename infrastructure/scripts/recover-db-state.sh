#!/bin/bash
# Brings the database's state entry back in line with AWS after an interrupted or failed apply,
# so the next apply or destroy doesn't replace, recreate or ignore a database that exists.
#
#   - Tainted but healthy: a create call failed after AWS had created the instance (e.g. the
#     provider's final read was denied). OpenTofu would destroy and recreate it: untaint it.
#   - Missing but existing: the run was cancelled while AWS was creating the instance, so it
#     never reached the state. Apply would fail with DBInstanceAlreadyExists and destroy would
#     leave it behind: import it. Only the exact identifier this stack gives the stage's
#     instance (<project_name>-<stage>-postgres) is imported.
#
# An unhealthy tainted instance stays tainted and is replaced as usual.
# Run after terraform-init.sh (backend initialized, ENVIRONMENT's workspace selected).
# Usage: ENVIRONMENT=production [TFVARS_FILE=...] ./scripts/recover-db-state.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/common.sh"

cd "$INFRA_DIR"

ADDRESS="module.postgres.aws_db_instance.this"
# Statuses of an instance that finished creating and serves connections.
HEALTHY_STATUSES=" available backing-up storage-optimization modifying configuring-enhanced-monitoring "

VAR_ARGS=()
[ -n "${TFVARS_FILE:-}" ] && VAR_ARGS=("-var-file=$TFVARS_FILE")

db_status() {
  aws rds describe-db-instances --db-instance-identifier "$1" \
    --query 'DBInstances[0].DBInstanceStatus' --output text 2>/dev/null
}

if STATE="$("$TF_BIN" state show -no-color "$ADDRESS" 2>/dev/null)"; then
  # In the state: only a tainted entry needs attention.
  head -n 1 <<<"$STATE" | grep -q "(tainted)" || exit 0

  IDENTIFIER="$(sed -n 's/^[[:space:]]*identifier[[:space:]]*= "\(.*\)"$/\1/p' <<<"$STATE" | head -n 1)"
  if [ -z "$IDENTIFIER" ] || ! STATUS="$(db_status "$IDENTIFIER")"; then
    echo "WARNING: $ADDRESS is tainted and could not be checked in AWS; leaving it to be replaced." >&2
    exit 0
  fi
  if [[ "$HEALTHY_STATUSES" == *" $STATUS "* ]]; then
    echo "::warning::$IDENTIFIER was marked tainted by an earlier failed apply but is '$STATUS' in AWS: keeping it (tofu untaint)."
    "$TF_BIN" untaint -no-color "$ADDRESS"
  else
    echo "WARNING: $IDENTIFIER is tainted and '$STATUS' in AWS; it will be replaced." >&2
  fi
  exit 0
fi

# Not in the state: is there an instance with this stage's identifier anyway?
PREFIX="$(echo 'local.name_prefix' | "$TF_BIN" console "${VAR_ARGS[@]}" 2>/dev/null | tr -d '"')"
if [ -z "$PREFIX" ]; then
  echo "WARNING: could not work out this stage's resource names; skipping the database check." >&2
  exit 0
fi
IDENTIFIER="$PREFIX-postgres"

if ! STATUS="$(db_status "$IDENTIFIER")"; then
  exit 0 # no such instance: a normal first deploy, or already gone
fi

# Wait for an instance that is still being created: it can't be modified or deleted before.
for _ in $(seq 1 90); do
  [ "$STATUS" != "creating" ] && break
  echo "  $IDENTIFIER is still being created; waiting..."
  sleep 20
  STATUS="$(db_status "$IDENTIFIER")"
done

echo "::warning::$IDENTIFIER exists in AWS ('$STATUS') but not in the state (an interrupted run created it): importing it."
"$TF_BIN" import -input=false -no-color "${VAR_ARGS[@]}" "$ADDRESS" "$IDENTIFIER"
