#!/usr/bin/env bash
#
# Polls the Argo CD REST API until an Application is Synced and Healthy (on the
# expected revision, when given), fails fast on Degraded / failed sync, and
# fails on timeout.
#
# Inputs (environment):
#   ARGOCD_URL          Base URL of Argo CD, e.g. https://argocd.example.no
#   APP_NAME            Name of the Application
#   ARGOCD_AUTH_TOKEN   Argo CD API token (bearer)
#   EXPECTED_REVISION   Commit SHA the app must be synced to (optional; full SHA or prefix)
#   PROJECT             Argo CD project (optional)
#   APP_NAMESPACE       Namespace of the Application resource (optional)
#   TIMEOUT             Seconds to wait before giving up (default 600)
#   INTERVAL            Seconds between polls (default 10)
#   FAIL_ON_DEGRADED    `true` (default) to fail fast on Degraded / failed sync operation
#
# Outputs are written to $GITHUB_OUTPUT: sync-status, health-status, revision,
# elapsed-seconds. A summary is appended to $GITHUB_STEP_SUMMARY.
set -euo pipefail

: "${ARGOCD_URL:?ARGOCD_URL is required}"
: "${APP_NAME:?APP_NAME is required}"
: "${ARGOCD_AUTH_TOKEN:?ARGOCD_AUTH_TOKEN is required}"
EXPECTED_REVISION="${EXPECTED_REVISION:-}"
PROJECT="${PROJECT:-}"
APP_NAMESPACE="${APP_NAMESPACE:-}"
TIMEOUT="${TIMEOUT:-600}"
INTERVAL="${INTERVAL:-10}"
FAIL_ON_DEGRADED="${FAIL_ON_DEGRADED:-true}"
GITHUB_OUTPUT="${GITHUB_OUTPUT:-/dev/null}"
GITHUB_STEP_SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"

if [[ ! "$ARGOCD_URL" =~ ^https?://[^[:space:]]+$ ]]; then
  echo "::error::argocd-url must start with http:// or https://" >&2
  exit 1
fi
if [[ ! "$TIMEOUT" =~ ^[0-9]+$ || ! "$INTERVAL" =~ ^[0-9]+$ || "$INTERVAL" -eq 0 ]]; then
  echo "::error::timeout must be a number and interval a positive number (seconds)" >&2
  exit 1
fi
if [[ -n "$EXPECTED_REVISION" && ! "$EXPECTED_REVISION" =~ ^[0-9a-fA-F]{7,40}$ ]]; then
  echo "::error::expected-revision must be a git commit SHA (7-40 hex characters)" >&2
  exit 1
fi
if [[ -z "$EXPECTED_REVISION" ]]; then
  echo "::warning::expected-revision is not set; not verifying which commit the app is synced to"
fi

echo "::add-mask::$ARGOCD_AUTH_TOKEN"

url="${ARGOCD_URL%/}/api/v1/applications/${APP_NAME}"
body_file="$(mktemp)"
trap 'rm -f "$body_file"' EXIT

sync_status="" health_status="" revision=""
start=$SECONDS

# Does the given revision match the expected one (SHA or prefix of one)?
# Always true when no expected revision is set.
rev_matches() {
  [[ -z "$EXPECTED_REVISION" ]] && return 0
  local rev expected
  rev="$(tr '[:upper:]' '[:lower:]' <<<"$1")"
  expected="$(tr '[:upper:]' '[:lower:]' <<<"$EXPECTED_REVISION")"
  [[ -n "$rev" && ( "$rev" == "$expected"* || "$expected" == "$rev"* ) ]]
}

finish() { # <exit code> <message>
  local code="$1" msg="$2" elapsed=$((SECONDS - start))
  {
    echo "sync-status=$sync_status"
    echo "health-status=$health_status"
    echo "revision=$revision"
    echo "elapsed-seconds=$elapsed"
  } >>"$GITHUB_OUTPUT"
  {
    echo "### Argo CD: \`$APP_NAME\`"
    echo
    echo "| | |"
    echo "| --- | --- |"
    echo "| Result | $msg |"
    echo "| Sync | ${sync_status:--} |"
    echo "| Health | ${health_status:--} |"
    echo "| Revision | \`${revision:--}\` |"
    echo "| Expected revision | \`${EXPECTED_REVISION:--}\` |"
    echo "| Waited | ${elapsed}s |"
  } >>"$GITHUB_STEP_SUMMARY"
  if [[ "$code" -eq 0 ]]; then
    echo "$msg"
  else
    echo "::error::$msg"
  fi
  exit "$code"
}

# Fetches the Application into $body_file. Sets $http_code (000 on network error).
fetch() {
  local args=(-sS --max-time 30 -G -o "$body_file" -w '%{http_code}' --config -)
  [[ -n "$PROJECT" ]] && args+=(--data-urlencode "project=$PROJECT")
  [[ -n "$APP_NAMESPACE" ]] && args+=(--data-urlencode "appNamespace=$APP_NAMESPACE")
  # The token is passed through stdin so it never shows up in the process list.
  http_code="$(curl "${args[@]}" "$url" <<<"header = \"Authorization: Bearer $ARGOCD_AUTH_TOKEN\"" 2>/dev/null)" || http_code=000
}

transient_errors=0
while true; do
  fetch
  case "$http_code" in
    200)
      transient_errors=0
      ;;
    401 | 403)
      finish 1 "Argo CD returned HTTP $http_code for '$APP_NAME'. The token is invalid or lacks 'get' permission on the application (Argo CD also answers 403 for applications that do not exist)."
      ;;
    404)
      finish 1 "Argo CD returned HTTP 404 for '$APP_NAME'. Check argocd-url, app-name, project and app-namespace."
      ;;
    *)
      transient_errors=$((transient_errors + 1))
      echo "Could not read '$APP_NAME' from Argo CD (HTTP $http_code), will retry ($transient_errors)"
      ;;
  esac

  if [[ "$http_code" == "200" ]]; then
    if ! jq -e '.status' "$body_file" >/dev/null 2>&1; then
      finish 1 "Unexpected response from Argo CD for '$APP_NAME' (not an Application). Is argocd-url pointing to the Argo CD server?"
    fi
    sync_status="$(jq -r '.status.sync.status // ""' "$body_file")"
    health_status="$(jq -r '.status.health.status // ""' "$body_file")"
    revision="$(jq -r '.status.sync.revision // ""' "$body_file")"
    op_phase="$(jq -r '.status.operationState.phase // ""' "$body_file")"
    op_revision="$(jq -r '.status.operationState.syncResult.revision // ""' "$body_file")"
    op_message="$(jq -r '.status.operationState.message // ""' "$body_file")"
    errors="$(jq -r '[.status.conditions[]? | select(.type | endswith("Error")) | .message] | join("; ")' "$body_file")"

    elapsed=$((SECONDS - start))
    echo "[${elapsed}s] sync=${sync_status:--} health=${health_status:--} operation=${op_phase:--} revision=${revision:0:12}${errors:+ errors: $errors}"

    # Fail fast, but only on state belonging to the expected revision. An old
    # failed sync or a Degraded app from before the new commit is not our concern.
    if [[ "$FAIL_ON_DEGRADED" == "true" ]]; then
      if [[ "$op_phase" == "Failed" || "$op_phase" == "Error" ]] && rev_matches "$op_revision"; then
        finish 1 "Sync of '$APP_NAME' ended with phase $op_phase: ${op_message:-no message}"
      fi
      if [[ "$health_status" == "Degraded" && "$sync_status" == "Synced" ]] && rev_matches "$revision"; then
        finish 1 "'$APP_NAME' is Synced but Degraded"
      fi
    fi

    if [[ "$sync_status" == "Synced" && "$health_status" == "Healthy" && "$op_phase" != "Running" ]] && rev_matches "$revision"; then
      finish 0 "'$APP_NAME' is Synced and Healthy${revision:+ at ${revision:0:12}}"
    fi
  fi

  if ((SECONDS - start + INTERVAL > TIMEOUT)); then
    detail="sync=${sync_status:--}, health=${health_status:--}, revision=${revision:--}"
    [[ -n "$EXPECTED_REVISION" ]] && detail+=", expected revision=$EXPECTED_REVISION"
    [[ -n "${errors:-}" ]] && detail+=", errors: $errors"
    finish 1 "Timed out after ${TIMEOUT}s waiting for '$APP_NAME' ($detail)"
  fi
  sleep "$INTERVAL"
done
