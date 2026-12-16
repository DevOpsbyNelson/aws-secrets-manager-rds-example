#!/bin/bash
# Rotate a database secret now and wait until the new version is AWSCURRENT.
# Never reads a secret value: progress is followed through the secret's version stages.
#
# Usage: ENVIRONMENT=production SECRET=app_user ./scripts/rotate-secret.sh
#
#   SECRET    app_user (default): the app user's secret, rotated by the alternating-users function
#             master: the RDS-managed master secret, rotated by RDS itself
#   TIMEOUT   seconds to wait for the rotation to finish (default 600)
#   SUMMARY   file to append a Markdown report to (CI: $GITHUB_STEP_SUMMARY); optional
# Requires: tofu (or TF_BIN), aws, jq.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/common.sh"

SECRET="${SECRET:-app_user}"
TIMEOUT="${TIMEOUT:-600}"
SUMMARY="${SUMMARY:-/dev/null}"

for cmd in aws jq "$TF_BIN"; do
  command -v "$cmd" >/dev/null || { echo "ERROR: $cmd is required" >&2; exit 1; }
done

bash "$SCRIPT_DIR/terraform-init.sh" >/dev/null
cd "$INFRA_DIR"

output() { "$TF_BIN" output -raw "$1" 2>/dev/null || true; }

case "$SECRET" in
  app_user)
    SECRET_ARN="$(output app_user_secret_arn)"
    FUNCTION_ARN="$(output rotation_function_arn)"
    ;;
  master)
    SECRET_ARN="$(output master_user_secret_arn)"
    FUNCTION_ARN="" # rotated by RDS, no Lambda function
    ;;
  *)
    echo "ERROR: SECRET must be app_user or master (got '$SECRET')" >&2
    exit 1
    ;;
esac

if [ -z "$SECRET_ARN" ] || [ "$SECRET_ARN" = "null" ]; then
  echo "ERROR: $ENVIRONMENT has no $SECRET secret in its state (not deployed yet?)." >&2
  exit 1
fi

describe() { aws secretsmanager describe-secret --secret-id "$SECRET_ARN" --output json; }
current_version() { jq -r '.VersionIdsToStages | to_entries[] | select(.value | index("AWSCURRENT")) | .key'; }

BEFORE="$(describe)"
if [ "$(jq -r '.RotationEnabled // false' <<<"$BEFORE")" != "true" ]; then
  echo "ERROR: rotation is not turned on for $SECRET_ARN." >&2
  exit 1
fi
OLD_VERSION="$(current_version <<<"$BEFORE")"

START_MS="$(($(date +%s) * 1000))"
echo "Rotating $SECRET secret of $ENVIRONMENT: $SECRET_ARN"
NEW_VERSION="$(aws secretsmanager rotate-secret --secret-id "$SECRET_ARN" --query VersionId --output text)"
echo "Rotation started: version $OLD_VERSION -> $NEW_VERSION"

STATUS="timeout"
DEADLINE=$(($(date +%s) + TIMEOUT))
while [ "$(date +%s)" -lt "$DEADLINE" ]; do
  sleep 10
  NOW="$(describe)"
  if [ "$(current_version <<<"$NOW")" = "$NEW_VERSION" ]; then
    STATUS="rotated"
    break
  fi
  echo "  waiting... stages: $(jq -c '.VersionIdsToStages' <<<"$NOW")"
done

AFTER="$(describe)"
{
  echo "### Rotation of the $SECRET secret ($ENVIRONMENT)"
  echo
  echo "| | |"
  echo "|---|---|"
  echo "| Secret | \`$SECRET_ARN\` |"
  echo "| Result | **$STATUS** |"
  echo "| Previous version | \`$OLD_VERSION\` |"
  echo "| New version | \`$NEW_VERSION\` |"
  echo "| Last rotated | $(jq -r '.LastRotatedDate // "-"' <<<"$AFTER") |"
  echo "| Next rotation | $(jq -r '.NextRotationDate // "-"' <<<"$AFTER") |"
  echo "| Version stages | \`$(jq -c '.VersionIdsToStages' <<<"$AFTER")\` |"
} | tee -a "$SUMMARY"

# The rotation function logs steps and ARNs, never passwords.
if [ -n "$FUNCTION_ARN" ] && [ "$FUNCTION_ARN" != "null" ]; then
  LOG_GROUP="/aws/lambda/${FUNCTION_ARN##*:function:}"
  LOGS="$(aws logs filter-log-events --log-group-name "$LOG_GROUP" --start-time "$START_MS" \
    --query 'events[].message' --output text 2>&1 | tr '\t' '\n' | sed '/^[[:space:]]*$/d' || true)"
  {
    echo
    echo "<details open><summary>Rotation function logs (<code>$LOG_GROUP</code>)</summary>"
    echo
    echo '```'
    echo "${LOGS:-(no log events yet)}"
    echo '```'
    echo "</details>"
  } | tee -a "$SUMMARY"
fi

if [ "$STATUS" != "rotated" ]; then
  echo "ERROR: version $NEW_VERSION did not become AWSCURRENT within ${TIMEOUT}s; see the logs above." >&2
  exit 1
fi
echo "Done: $NEW_VERSION is AWSCURRENT."
