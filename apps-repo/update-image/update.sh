#!/usr/bin/env bash
#
# Clones the apps-repo, updates the image reference using replace-image.sh and
# either pushes the commit to the target branch or opens a pull request.
#
# Inputs (environment):
#   APPS_REPO_URL      Clone URL of the apps-repo
#   APPS_REPO_SLUG     owner/repo (needed for pull-request mode)
#   APPS_REPO_BRANCH   Branch to update / base the pull request on
#   GIT_AUTH_TOKEN     Token used for git over https (leave empty for local tests)
#   MODE               `push` (default) or `pull-request`
#   WORK_DIR           Where to clone the apps-repo
#   COMMIT_MESSAGE     Commit message / PR title (optional)
#   COMMIT_USER_NAME / COMMIT_USER_EMAIL (optional)
#   PR_BRANCH          Branch name used in pull-request mode (optional)
#   FAIL_ON_NO_MATCH   `true` (default) to fail when no file referenced the image
#   + everything replace-image.sh needs (FILES, IMAGE_NAME, IMAGE_TAG, IMAGE_DIGEST)
#
# Outputs are written to $GITHUB_OUTPUT: changed, commit-sha, pull-request-url,
# updated-files, image-ref.
set -euo pipefail

: "${APPS_REPO_URL:?APPS_REPO_URL is required}"
: "${APPS_REPO_BRANCH:?APPS_REPO_BRANCH is required}"
: "${WORK_DIR:?WORK_DIR is required}"
: "${IMAGE_NAME:?IMAGE_NAME is required}"
export IMAGE_NAME
MODE="${MODE:-push}"
GIT_AUTH_TOKEN="${GIT_AUTH_TOKEN:-}"
FAIL_ON_NO_MATCH="${FAIL_ON_NO_MATCH:-true}"
GITHUB_OUTPUT="${GITHUB_OUTPUT:-/dev/null}"
COMMIT_USER_NAME="${COMMIT_USER_NAME:-github-actions[bot]}"
COMMIT_USER_EMAIL="${COMMIT_USER_EMAIL:-41898282+github-actions[bot]@users.noreply.github.com}"
IMAGE_TAG="${IMAGE_TAG:-}"
IMAGE_DIGEST="${IMAGE_DIGEST:-}"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
max_attempts=5

if [[ "$MODE" != "push" && "$MODE" != "pull-request" ]]; then
  echo "::error::mode must be 'push' or 'pull-request', got '$MODE'" >&2
  exit 1
fi
if [[ "$MODE" == "pull-request" && -z "${APPS_REPO_SLUG:-}" ]]; then
  echo "::error::APPS_REPO_SLUG is required in pull-request mode" >&2
  exit 1
fi

# Authenticate through a per-command header instead of embedding the token in
# the URL, so the token is never written to .git/config.
git_cmd() {
  if [[ -n "$GIT_AUTH_TOKEN" ]]; then
    local basic
    basic="$(printf 'x-access-token:%s' "$GIT_AUTH_TOKEN" | base64 | tr -d '\n')"
    echo "::add-mask::$basic"
    git -c "http.extraheader=AUTHORIZATION: basic $basic" "$@"
  else
    git "$@"
  fi
}

write_outputs() {
  {
    echo "changed=$1"
    echo "commit-sha=${2:-}"
    echo "pull-request-url=${3:-}"
    echo "updated-files=${4:-}"
    echo "image-ref=${5:-}"
  } >> "$GITHUB_OUTPUT"
}

rm -rf "$WORK_DIR"
git_cmd clone --quiet --no-tags --branch "$APPS_REPO_BRANCH" "$APPS_REPO_URL" "$WORK_DIR"
cd "$WORK_DIR"
git config user.name "$COMMIT_USER_NAME"
git config user.email "$COMMIT_USER_EMAIL"

pr_branch=""
if [[ "$MODE" == "pull-request" ]]; then
  short_ref="${IMAGE_TAG:-${IMAGE_DIGEST#sha256:}}"
  short_ref="${short_ref:0:40}"
  pr_branch="${PR_BRANCH:-update-image/$(basename "$IMAGE_NAME")-${short_ref}}"
  pr_branch="$(printf '%s' "$pr_branch" | tr -c 'A-Za-z0-9._/-' '-')"
fi

run_url=""
if [[ -n "${GITHUB_SERVER_URL:-}" && -n "${GITHUB_REPOSITORY:-}" && -n "${GITHUB_RUN_ID:-}" ]]; then
  run_url="${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}"
fi

for ((attempt = 1; attempt <= max_attempts; attempt++)); do
  # Start every attempt from the latest state of the base branch. Many apps
  # share one apps-repo, so someone else may have pushed since we cloned.
  if ((attempt > 1)); then
    echo "Push was rejected, retrying from the latest $APPS_REPO_BRANCH (attempt $attempt of $max_attempts)"
    sleep $((attempt * 2))
    git_cmd fetch --quiet origin "$APPS_REPO_BRANCH"
  fi
  if [[ -n "$pr_branch" ]]; then
    git checkout --quiet -B "$pr_branch" "origin/$APPS_REPO_BRANCH"
  else
    git reset --quiet --hard "origin/$APPS_REPO_BRANCH"
  fi

  result="$(ROOT_DIR="$PWD" bash "$script_dir/replace-image.sh")"
  new_ref="$(sed -n '1p' <<< "$result")"
  updated=()
  while IFS= read -r line; do
    [[ -n "$line" ]] && updated+=("$line")
  done < <(sed '1d' <<< "$result")

  if [[ ${#updated[@]} -eq 0 ]]; then
    if [[ "$FAIL_ON_NO_MATCH" == "true" ]]; then
      echo "::error::No file matching 'files' contained a reference to '$IMAGE_NAME'" >&2
      exit 1
    fi
    echo "::warning::No file contained a reference to '$IMAGE_NAME', nothing to do"
    write_outputs false "" "" "" "$new_ref"
    exit 0
  fi

  git add -- "${updated[@]}"
  if git diff --cached --quiet; then
    echo "Already up to date: $new_ref"
    write_outputs false "$(git rev-parse HEAD)" "" "$(IFS=,; echo "${updated[*]}")" "$new_ref"
    exit 0
  fi

  message="${COMMIT_MESSAGE:-Update $(basename "$IMAGE_NAME") to ${IMAGE_TAG:-${IMAGE_DIGEST:0:19}}}"
  body="Image: $new_ref"
  [[ -n "${GITHUB_REPOSITORY:-}" ]] && body+=$'\n'"Source: ${GITHUB_REPOSITORY}@${GITHUB_SHA:-unknown}"
  [[ -n "$run_url" ]] && body+=$'\n'"Run: $run_url"
  git commit --quiet -m "$message" -m "$body"

  if [[ -n "$pr_branch" ]]; then
    # The branch is owned by this automation, so overwriting it is fine.
    push_ok=true
    git_cmd push --quiet --force origin "$pr_branch" || push_ok=false
  else
    push_ok=true
    git_cmd push --quiet origin "HEAD:refs/heads/$APPS_REPO_BRANCH" || push_ok=false
  fi

  if [[ "$push_ok" == true ]]; then
    break
  fi
  if ((attempt == max_attempts)); then
    echo "::error::Could not push to the apps-repo after $max_attempts attempts" >&2
    exit 1
  fi
done

commit_sha="$(git rev-parse HEAD)"
pr_url=""
if [[ -n "$pr_branch" ]]; then
  export GH_TOKEN="$GIT_AUTH_TOKEN"
  pr_url="$(gh pr list --repo "$APPS_REPO_SLUG" --head "$pr_branch" --base "$APPS_REPO_BRANCH" --state open --json url --jq '.[0].url // empty')"
  if [[ -z "$pr_url" ]]; then
    pr_url="$(gh pr create --repo "$APPS_REPO_SLUG" --head "$pr_branch" --base "$APPS_REPO_BRANCH" --title "$message" --body "$body")"
  fi
  echo "Pull request: $pr_url"
else
  echo "Pushed $commit_sha to $APPS_REPO_BRANCH"
fi

write_outputs true "$commit_sha" "$pr_url" "$(IFS=,; echo "${updated[*]}")" "$new_ref"
