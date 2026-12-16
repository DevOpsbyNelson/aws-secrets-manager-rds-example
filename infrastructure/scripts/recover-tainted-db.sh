#!/bin/bash
# Keeps a healthy database from being replaced because an earlier apply failed after creating it.
#
# When a create call fails after AWS already created the instance (e.g. a permission missing for
# the provider's final read), OpenTofu marks the instance "tainted" and the next apply plans to
# destroy and recreate it. If the instance is healthy in AWS, that would only lose data, so this
# script removes the mark. An unhealthy instance stays tainted and is replaced as usual.
#
# Run after terraform-init.sh (backend initialized, ENVIRONMENT's workspace selected).
# Usage: ENVIRONMENT=production ./scripts/recover-tainted-db.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/common.sh"

cd "$INFRA_DIR"

ADDRESS="module.postgres.aws_db_instance.this"
# Statuses of an instance that finished creating and serves connections.
HEALTHY_STATUSES=" available backing-up storage-optimization modifying configuring-enhanced-monitoring "

if ! STATE="$("$TF_BIN" state show -no-color "$ADDRESS" 2>/dev/null)"; then
  exit 0 # not in the state yet
fi
if ! head -n 1 <<<"$STATE" | grep -q "(tainted)"; then
  exit 0
fi

IDENTIFIER="$(sed -n 's/^[[:space:]]*identifier[[:space:]]*= "\(.*\)"$/\1/p' <<<"$STATE" | head -n 1)"
if [ -z "$IDENTIFIER" ]; then
  echo "WARNING: $ADDRESS is tainted but has no identifier in the state; leaving it to be replaced." >&2
  exit 0
fi

if ! STATUS="$(aws rds describe-db-instances --db-instance-identifier "$IDENTIFIER" \
  --query 'DBInstances[0].DBInstanceStatus' --output text 2>/dev/null)"; then
  echo "WARNING: $ADDRESS ($IDENTIFIER) is tainted and could not be described; leaving it to be replaced." >&2
  exit 0
fi

if [[ "$HEALTHY_STATUSES" == *" $STATUS "* ]]; then
  echo "::warning::$IDENTIFIER was marked tainted by an earlier failed apply but is '$STATUS' in AWS: keeping it (tofu untaint)."
  "$TF_BIN" untaint -no-color "$ADDRESS"
else
  echo "WARNING: $IDENTIFIER is tainted and '$STATUS' in AWS; it will be replaced." >&2
fi
