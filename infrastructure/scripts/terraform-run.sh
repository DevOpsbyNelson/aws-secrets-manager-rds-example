#!/bin/bash
# Initialize the backend for ENVIRONMENT, then run an OpenTofu command in its workspace.
# Usage: ENVIRONMENT=staging ./scripts/terraform-run.sh plan|apply|destroy|output [extra args]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/common.sh"

if [ "$#" -eq 0 ]; then
  echo "Usage: ENVIRONMENT=<development|staging|production> $0 <command> [args...]" >&2
  exit 1
fi

bash "$SCRIPT_DIR/terraform-init.sh"

cd "$INFRA_DIR"

# Refuse to run if the selected workspace doesn't match the requested environment.
CURRENT_WORKSPACE="$("$TF_BIN" workspace show)"
if [ "$CURRENT_WORKSPACE" != "$ENVIRONMENT" ]; then
  echo "ERROR: workspace is '$CURRENT_WORKSPACE' but ENVIRONMENT is '$ENVIRONMENT'" >&2
  exit 1
fi

echo "Target: AWS account $(aws sts get-caller-identity --query Account --output text 2>/dev/null || echo '<unknown: check your AWS credentials>')"
echo "Running '$TF_BIN $*' for $ENVIRONMENT..."
"$TF_BIN" "$@"
