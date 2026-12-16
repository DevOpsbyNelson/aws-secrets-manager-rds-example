#!/bin/bash
# Non-interactive deploy entry point (used by CI): plan, apply or destroy one environment.
# Usage: ENVIRONMENT=staging ACTION=apply ./scripts/deploy.sh
#
#   ENVIRONMENT  development | staging | production (required)
#   ACTION       plan (default) | apply | destroy
#   ENV_FILE     KEY=value file with the *_REMOTE_STORAGE_* settings (default: infrastructure/.env)
#   TFVARS_FILE  optional .tfvars or .tfvars.json file with variable overrides

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/common.sh"

ACTION="${ACTION:-plan}"
case "$ACTION" in
  plan) TF_ARGS=(plan -input=false) ;;
  apply | destroy) TF_ARGS=("$ACTION" -input=false -auto-approve) ;;
  *)
    echo "ERROR: unsupported ACTION '$ACTION' (expected plan | apply | destroy)" >&2
    exit 1
    ;;
esac

if [ -n "${TFVARS_FILE:-}" ]; then
  if [ ! -f "$TFVARS_FILE" ]; then
    echo "ERROR: TFVARS_FILE '$TFVARS_FILE' does not exist" >&2
    exit 1
  fi
  TF_ARGS+=("-var-file=$TFVARS_FILE")
fi

# A database left tainted or outside the state by an earlier failed or cancelled run must be
# kept, not replaced or recreated.
if [ "$ACTION" != "destroy" ]; then
  bash "$SCRIPT_DIR/terraform-init.sh"
  bash "$SCRIPT_DIR/recover-db-state.sh"
fi

exec bash "$SCRIPT_DIR/terraform-run.sh" "${TF_ARGS[@]}"
