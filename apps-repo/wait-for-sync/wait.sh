#!/usr/bin/env bash
#
# Polls the Argo CD REST API until an Application is Synced and Healthy (on the
# expected revision, when given), fails fast on Degraded / failed sync, and
# fails on timeout.
#
# Authentication: the workflow's GitHub OIDC token is exchanged with Argo CD's
# bundled Dex (RFC 8693 token exchange, `<argocd-url>/api/dex/token`) for a
# short-lived Dex token, which is used as the bearer token for the Argo CD API.
#
# Inputs (environment):
#   ARGOCD_URL          Base URL of Argo CD, e.g. https://argocd.example.no
#   APP_NAME            Name of the Application
#   OIDC_AUDIENCE       Audience of the GitHub OIDC token; must equal `clientID`
#                       of the Dex connector (default argocd-github-actions)
#   DEX_CONNECTOR_ID    Id of the Dex connector that trusts GitHub (default github-actions)
#   DEX_CLIENT_ID       Dex client used for the exchange (default argo-cd-cli)
#   ACTIONS_ID_TOKEN_REQUEST_URL / ACTIONS_ID_TOKEN_REQUEST_TOKEN
#                       Set by GitHub when the job has `permissions: id-token: write`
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
OIDC_AUDIENCE="${OIDC_AUDIENCE:-argocd-github-actions}"
DEX_CONNECTOR_ID="${DEX_CONNECTOR_ID:-github-actions}"
DEX_CLIENT_ID="${DEX_CLIENT_ID:-argo-cd-cli}"
ACTIONS_ID_TOKEN_REQUEST_URL="${ACTIONS_ID_TOKEN_REQUEST_URL:-}"
ACTIONS_ID_TOKEN_REQUEST_TOKEN="${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}"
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
if [[ -z "$ACTIONS_ID_TOKEN_REQUEST_URL" || -z "$ACTIONS_ID_TOKEN_REQUEST_TOKEN" ]]; then
  echo "::error::No GitHub OIDC token available. The calling job needs 'permissions: id-token: write'." >&2
  exit 1
fi
if [[ -z "$EXPECTED_REVISION" ]]; then
  echo "::warning::expected-revision is not set; not verifying which commit the app is synced to"
fi

base_url="${ARGOCD_URL%/}"
url="${base_url}/api/v1/applications/${APP_NAME}"
body_file="$(mktemp)"
trap 'rm -f "$body_file"' EXIT
argocd_token=""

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

# Prints the (non-secret) claims of a JWT that matter for Argo CD RBAC.
jwt_identity() {
  jq -Rr 'split(".")[1] | gsub("-";"+") | gsub("_";"/")
          | (. + ("=" * ((4 - length % 4) % 4))) | @base64d | fromjson
          | "name=\(.name // "-") groups=\((.groups // []) | join(","))"' <<<"$1" 2>/dev/null || echo "(could not decode token)"
}

# Runs curl, retrying network errors and HTTP 5xx a few times. Secrets go in
# through stdin (`--config -`) so they never show up in the process list.
# Usage: curl_retry <stdin config> <curl args...>. Sets $http_code; the body is
# written to $body_file.
curl_retry() {
  local config="$1" attempt
  shift
  for attempt in 1 2 3 4; do
    http_code="$(curl -sS --max-time 30 -o "$body_file" -w '%{http_code}' --config - "$@" <<<"$config" 2>/dev/null)" || http_code=000
    [[ "$http_code" != 000 && "$http_code" != 5* ]] && return 0
    echo "  HTTP $http_code, retrying ($attempt)"
    sleep $((attempt * 2))
  done
}

# Value of an OAuth error response, for error messages.
oauth_error() {
  jq -r '[.error, .error_description] | map(select(. != null)) | join(": ")' "$body_file" 2>/dev/null || true
}

# Gets a GitHub OIDC token and exchanges it with Dex for an Argo CD token.
# Sets $argocd_token.
get_argocd_token() {
  local gh_token
  echo "Requesting GitHub OIDC token (audience '$OIDC_AUDIENCE')"
  curl_retry "header = \"Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN\"" \
    -G --data-urlencode "audience=$OIDC_AUDIENCE" "$ACTIONS_ID_TOKEN_REQUEST_URL"
  gh_token="$(jq -r '.value // empty' "$body_file" 2>/dev/null || true)"
  if [[ "$http_code" != 200 || -z "$gh_token" ]]; then
    local hint=""
    [[ "$http_code" == 401 || "$http_code" == 403 ]] && hint=" Does the job have 'permissions: id-token: write'?"
    finish 1 "Could not get a GitHub OIDC token (HTTP $http_code).$hint"
  fi
  echo "::add-mask::$gh_token"

  echo "Exchanging it with Dex (connector '$DEX_CONNECTOR_ID')"
  # The subject token is sent in the request body via stdin, not as an argument.
  curl_retry "user = \"$DEX_CLIENT_ID:\"
data-urlencode = \"subject_token=$gh_token\"" \
    --data-urlencode "grant_type=urn:ietf:params:oauth:grant-type:token-exchange" \
    --data-urlencode "connector_id=$DEX_CONNECTOR_ID" \
    --data-urlencode "scope=openid groups email" \
    --data-urlencode "requested_token_type=urn:ietf:params:oauth:token-type:id_token" \
    --data-urlencode "subject_token_type=urn:ietf:params:oauth:token-type:id_token" \
    "$base_url/api/dex/token"
  if [[ "$http_code" != 200 ]]; then
    local err
    err="$(oauth_error)"
    finish 1 "Dex token exchange failed (HTTP $http_code${err:+, $err}). Check that the Dex connector '$DEX_CONNECTOR_ID' exists, that its clientID equals oidc-audience '$OIDC_AUDIENCE', and the argocd-dex-server logs."
  fi
  # Dex returns the requested token in access_token (RFC 8693); id_token if present.
  argocd_token="$(jq -r '.id_token // .access_token // empty' "$body_file" 2>/dev/null || true)"
  if [[ -z "$argocd_token" ]]; then
    finish 1 "Dex token exchange returned no token"
  fi
  echo "::add-mask::$argocd_token"
  echo "Authenticated to Argo CD as $(jwt_identity "$argocd_token")"
}

# Fetches the Application into $body_file. Sets $http_code (000 on network error).
fetch() {
  local args=(-sS --max-time 30 -G -o "$body_file" -w '%{http_code}' --config -)
  [[ -n "$PROJECT" ]] && args+=(--data-urlencode "project=$PROJECT")
  [[ -n "$APP_NAMESPACE" ]] && args+=(--data-urlencode "appNamespace=$APP_NAMESPACE")
  # The token is passed through stdin so it never shows up in the process list.
  http_code="$(curl "${args[@]}" "$url" <<<"header = \"Authorization: Bearer $argocd_token\"" 2>/dev/null)" || http_code=000
}

get_argocd_token
refreshed=false
transient_errors=0
while true; do
  fetch
  # The Dex token may expire during a long wait: get a new one once.
  if [[ "$http_code" == 401 && "$refreshed" == false ]]; then
    echo "Argo CD returned 401, getting a new token"
    refreshed=true
    get_argocd_token
    fetch
  fi
  case "$http_code" in
    200)
      transient_errors=0
      ;;
    401)
      finish 1 "Argo CD rejected the Dex token (HTTP 401) for '$APP_NAME'."
      ;;
    403)
      finish 1 "Argo CD returned HTTP 403 for '$APP_NAME' (identity: $(jwt_identity "$argocd_token")). The identity lacks 'get' on the application in argocd-rbac-cm, or the application does not exist (Argo CD answers 403 for both)."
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
