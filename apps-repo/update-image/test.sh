#!/usr/bin/env bash
#
# Local test for the update-image scripts. Needs only bash, git and perl:
#   ./test.sh
#
# It builds a throwaway "apps-repo" from ./testdata, serves it from a local
# bare git repository, and runs replace-image.sh / update.sh against it. The
# pull-request mode and Octo STS need GitHub and are not covered here.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

failures=0
pass() { echo "  ok   - $1"; }
fail() { echo "  FAIL - $1"; failures=$((failures + 1)); }
assert_contains() { # file needle description
  if grep -qF -- "$2" "$1"; then pass "$3"; else fail "$3 (missing: $2)"; fi
}
assert_not_contains() { # file needle description
  if grep -qF -- "$2" "$1"; then fail "$3 (found: $2)"; else pass "$3"; fi
}
assert_eq() { # actual expected description
  if [[ "$1" == "$2" ]]; then pass "$3"; else fail "$3 (expected '$2', got '$1')"; fi
}

digest="sha256:$(printf 'a%.0s' {1..64})"

# --- Set up a fake apps-repo -------------------------------------------------
seed="$tmp/seed"
cp -R "$here/testdata/apps-repo" "$seed"
git -C "$seed" init --quiet --initial-branch=main
git -C "$seed" -c user.name=t -c user.email=t@t add -A
git -C "$seed" -c user.name=t -c user.email=t@t commit --quiet -m "seed"
remote="$tmp/remote.git"
git clone --quiet --bare "$seed" "$remote"

run_update() { # extra env assignments are passed as arguments
  env GITHUB_OUTPUT="$tmp/output" WORK_DIR="$tmp/work" APPS_REPO_URL="file://$remote" \
    APPS_REPO_BRANCH=main "$@" bash "$here/update.sh"
}

echo "replace-image.sh"
work="$tmp/replace"
cp -R "$here/testdata/apps-repo" "$work"
out="$(ROOT_DIR="$work" FILES="env/*/*/*.yaml" IMAGE_NAME=ghcr.io/kartverket/my-app \
  IMAGE_TAG=v2 IMAGE_DIGEST="$digest" bash "$here/replace-image.sh")"
assert_eq "$(sed -n 1p <<< "$out")" "ghcr.io/kartverket/my-app:v2@$digest" "writes image:tag@digest"
assert_eq "$(sed '1d' <<< "$out")" "env/atgcp1-dev/my-app-main/app.yaml" "reports only files that matched"
assert_contains "$work/env/atgcp1-dev/my-app-main/app.yaml" "image: ghcr.io/kartverket/my-app:v2@$digest" "replaces tag and old digest"
assert_contains "$work/env/atgcp1-dev/my-app-main/app.yaml" "# keep this comment, formatting must be preserved" "keeps comments"
assert_eq "$(diff "$here/testdata/apps-repo/env/atgcp1-dev/other-main/app.yaml" "$work/env/atgcp1-dev/other-main/app.yaml" && echo same)" "same" "leaves look-alike images untouched"

out="$(ROOT_DIR="$work" FILES="env/atgcp1-prod/my-app-main/app.jsonnet" IMAGE_NAME=ghcr.io/kartverket/my-app \
  IMAGE_TAG=v2 bash "$here/replace-image.sh")"
assert_contains "$work/env/atgcp1-prod/my-app-main/app.jsonnet" "image: 'ghcr.io/kartverket/my-app:v2'," "updates jsonnet with tag only"

ROOT_DIR="$work" FILES="env/atgcp1-prod/my-app-main/app.jsonnet" IMAGE_NAME=ghcr.io/kartverket/my-app \
  IMAGE_DIGEST="$digest" bash "$here/replace-image.sh" > /dev/null
assert_contains "$work/env/atgcp1-prod/my-app-main/app.jsonnet" "image: 'ghcr.io/kartverket/my-app@$digest'," "updates jsonnet with digest only"

if ((BASH_VERSINFO[0] >= 4)); then
  glob_work="$tmp/globstar"
  cp -R "$here/testdata/apps-repo" "$glob_work"
  out="$(ROOT_DIR="$glob_work" FILES="env/**/*.jsonnet" IMAGE_NAME=ghcr.io/kartverket/my-app \
    IMAGE_TAG=v5 bash "$here/replace-image.sh")"
  assert_eq "$(sed '1d' <<< "$out")" "env/atgcp1-prod/my-app-main/app.jsonnet" "supports ** globs (bash 4+)"
fi

if ROOT_DIR="$work" FILES="env/*/*/*.yaml" IMAGE_NAME=ghcr.io/kartverket/my-app 2> /dev/null > /dev/null \
  bash "$here/replace-image.sh"; then fail "requires tag or digest"; else pass "requires tag or digest"; fi
if ROOT_DIR="$work" FILES="env/*/*/*.yaml" IMAGE_NAME=ghcr.io/kartverket/my-app IMAGE_DIGEST=sha256:abc 2> /dev/null > /dev/null \
  bash "$here/replace-image.sh"; then fail "rejects invalid digest"; else pass "rejects invalid digest"; fi
if ROOT_DIR="$work" FILES="../outside.yaml" IMAGE_NAME=ghcr.io/kartverket/my-app IMAGE_TAG=v2 2> /dev/null > /dev/null \
  bash "$here/replace-image.sh"; then fail "rejects paths outside the repo"; else pass "rejects paths outside the repo"; fi

echo "update.sh (push mode)"
: > "$tmp/output"
run_update FILES="env/atgcp1-dev/my-app-main/app.yaml" IMAGE_NAME=ghcr.io/kartverket/my-app \
  IMAGE_TAG=v3 IMAGE_DIGEST="$digest" > /dev/null
assert_contains "$tmp/output" "changed=true" "reports changed=true"
assert_contains "$tmp/output" "image-ref=ghcr.io/kartverket/my-app:v3@$digest" "reports image-ref"
assert_contains <(git -C "$remote" show main:env/atgcp1-dev/my-app-main/app.yaml) "my-app:v3@$digest" "commit is pushed to the remote"
assert_eq "$(git -C "$remote" rev-list --count main)" "2" "creates exactly one commit"
assert_eq "$(git -C "$remote" log -1 --format=%an)" "github-actions[bot]" "uses the default commit author"

echo "update.sh (idempotency)"
: > "$tmp/output"
run_update FILES="env/atgcp1-dev/my-app-main/app.yaml" IMAGE_NAME=ghcr.io/kartverket/my-app \
  IMAGE_TAG=v3 IMAGE_DIGEST="$digest" > /dev/null
assert_contains "$tmp/output" "changed=false" "reports changed=false when already up to date"
assert_eq "$(git -C "$remote" rev-list --count main)" "2" "does not create an empty commit"

echo "replace-image.sh (ArgoKit v2 jsonnet)"
ak_src="$here/testdata/apps-repo-argokit-v2"
ak="$tmp/argokit"
cp -R "$ak_src" "$ak"
out="$(ROOT_DIR="$ak" FILES="env/*/*/application.jsonnet" IMAGE_NAME=ghcr.io/kartverket/my-app \
  IMAGE_TAG=v2 IMAGE_DIGEST="$digest" bash "$here/replace-image.sh")"
assert_eq "$(sed '1d' <<< "$out" | sort | tr '\n' ' ')" \
  "env/atgcp1-dev/my-app-main/application.jsonnet env/atgcp1-prod/my-app-main/application.jsonnet " \
  "updates application.new(...) in every environment"
assert_contains "$ak/env/atgcp1-dev/my-app-main/application.jsonnet" "  'ghcr.io/kartverket/my-app:v2@$digest'," "positional image argument is updated"
assert_contains "$ak/env/atgcp1-dev/my-app-main/application.jsonnet" "// keep this comment, formatting must be preserved" "keeps comments"
assert_contains "$ak/env/atgcp1-dev/my-app-main/application.jsonnet" "local worker = 'ghcr.io/kartverket/my-app-worker:v9';" "leaves look-alike images untouched"
assert_contains "$ak/env/atgcp1-prod/my-app-main/application.jsonnet" "local image = 'ghcr.io/kartverket/my-app:v2@$digest';" "image kept in a local is updated"
assert_contains "$ak/env/atgcp1-prod/my-app-main/application.jsonnet" "image=image," "named argument referencing the local is untouched"
assert_eq "$(diff "$ak_src/env/atgcp1-dev/split-tag-main/application.jsonnet" "$ak/env/atgcp1-dev/split-tag-main/application.jsonnet" && echo same)" "same" "does not rewrite 'name:' + version concatenation"

echo "update.sh (ArgoKit v2, push mode)"
ak_seed="$tmp/argokit-seed"
cp -R "$ak_src" "$ak_seed"
git -C "$ak_seed" init --quiet --initial-branch=main
git -C "$ak_seed" -c user.name=t -c user.email=t@t add -A
git -C "$ak_seed" -c user.name=t -c user.email=t@t commit --quiet -m "seed"
ak_remote="$tmp/argokit-remote.git"
git clone --quiet --bare "$ak_seed" "$ak_remote"
: > "$tmp/output"
env GITHUB_OUTPUT="$tmp/output" WORK_DIR="$tmp/ak-work" APPS_REPO_URL="file://$ak_remote" APPS_REPO_BRANCH=main \
  FILES="env/atgcp1-dev/my-app-main/application.jsonnet" IMAGE_NAME=ghcr.io/kartverket/my-app IMAGE_TAG=v6 \
  bash "$here/update.sh" > /dev/null
assert_contains "$tmp/output" "updated-files=env/atgcp1-dev/my-app-main/application.jsonnet" "reports the updated application.jsonnet"
assert_contains <(git -C "$ak_remote" show main:env/atgcp1-dev/my-app-main/application.jsonnet) "'ghcr.io/kartverket/my-app:v6'," "commit is pushed to the remote"

echo "update.sh (no match)"
if run_update FILES="env/atgcp1-dev/other-main/app.yaml" IMAGE_NAME=ghcr.io/kartverket/my-app IMAGE_TAG=v4 > /dev/null 2>&1; then
  fail "fails when nothing matches"
else
  pass "fails when nothing matches"
fi
: > "$tmp/output"
run_update FILES="env/atgcp1-dev/other-main/app.yaml" IMAGE_NAME=ghcr.io/kartverket/my-app IMAGE_TAG=v4 \
  FAIL_ON_NO_MATCH=false > /dev/null 2>&1
assert_contains "$tmp/output" "changed=false" "only warns with fail-on-no-match=false"

echo
if ((failures > 0)); then
  echo "$failures test(s) failed"
  exit 1
fi
echo "All tests passed"
