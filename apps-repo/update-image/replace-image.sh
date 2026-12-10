#!/usr/bin/env bash
#
# Rewrites image references in manifest files (YAML, Jsonnet, ...).
#
# Every reference to IMAGE_NAME, with or without a `:tag` and/or `@sha256:...`
# suffix, is replaced with the new reference. The edit is a plain text
# substitution, so comments, ordering and formatting of the files are kept and
# the git diff stays minimal. The same code path handles both YAML and Jsonnet.
#
# Inputs (environment):
#   ROOT_DIR     Directory the file patterns are resolved against
#   FILES        Newline separated file paths / globs, relative to ROOT_DIR
#   IMAGE_NAME   Image name without tag/digest, e.g. ghcr.io/kartverket/my-app
#   IMAGE_TAG    New tag (optional)
#   IMAGE_DIGEST New digest, sha256:<hex> (optional)
#
# At least one of IMAGE_TAG / IMAGE_DIGEST is required. The new reference is
# `name:tag`, `name@digest` or `name:tag@digest`.
#
# Output: prints the new reference on the first line of stdout, then one
# `<file>` line per file that contained a matching reference.
set -euo pipefail

: "${ROOT_DIR:?ROOT_DIR is required}"
: "${FILES:?FILES is required}"
: "${IMAGE_NAME:?IMAGE_NAME is required}"
IMAGE_TAG="${IMAGE_TAG:-}"
IMAGE_DIGEST="${IMAGE_DIGEST:-}"

if [[ -z "$IMAGE_TAG" && -z "$IMAGE_DIGEST" ]]; then
  echo "::error::At least one of 'tag' or 'digest' must be provided" >&2
  exit 1
fi

# Validate the image parts. They end up in files that are applied to a cluster
# by Argo CD, so be strict about what is allowed.
if [[ ! "$IMAGE_NAME" =~ ^[a-zA-Z0-9][a-zA-Z0-9._:/-]*$ || "$IMAGE_NAME" == *@* ]]; then
  echo "::error::Invalid image name '$IMAGE_NAME' (do not include a tag or digest)" >&2
  exit 1
fi
if [[ -n "$IMAGE_TAG" && ! "$IMAGE_TAG" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]]; then
  echo "::error::Invalid tag '$IMAGE_TAG'" >&2
  exit 1
fi
if [[ -n "$IMAGE_DIGEST" && ! "$IMAGE_DIGEST" =~ ^sha256:[a-f0-9]{64}$ ]]; then
  echo "::error::Invalid digest '$IMAGE_DIGEST' (expected sha256:<64 hex characters>)" >&2
  exit 1
fi

new_ref="$IMAGE_NAME"
[[ -n "$IMAGE_TAG" ]] && new_ref+=":$IMAGE_TAG"
[[ -n "$IMAGE_DIGEST" ]] && new_ref+="@$IMAGE_DIGEST"

cd "$ROOT_DIR"
shopt -s nullglob
# `**` needs bash 4+ (always the case on GitHub's Linux runners). On older bash
# (e.g. macOS' 3.2) it silently behaves like `*`.
shopt -s globstar 2> /dev/null || true

updated=()
while IFS= read -r pattern; do
  # trim whitespace, skip blank lines
  pattern="${pattern#"${pattern%%[![:space:]]*}"}"
  pattern="${pattern%"${pattern##*[![:space:]]}"}"
  [[ -z "$pattern" ]] && continue

  # Stay inside the checked out apps-repo
  if [[ "$pattern" == /* || "$pattern" == ".." || "$pattern" == ../* || "$pattern" == */../* || "$pattern" == */.. ]]; then
    echo "::error::File pattern must be relative and stay inside the apps-repo: '$pattern'" >&2
    exit 1
  fi

  matched=false
  # shellcheck disable=SC2206 # glob expansion is intentional
  for file in $pattern; do
    [[ -f "$file" && ! -L "$file" ]] || continue
    [[ "$file" == .git/* ]] && continue
    matched=true

    # Replace `<image>[:tag][@sha256:digest]`. The lookbehind/lookahead make
    # sure we do not match a longer image name that merely starts or ends
    # with ours (e.g. `my-app` vs `my-app-worker` or `other/my-app`).
    count=$(NEW_REF="$new_ref" perl -0777 -e '
      my $image = quotemeta($ENV{IMAGE_NAME});
      my $new   = $ENV{NEW_REF};
      my $file  = $ARGV[0];
      open(my $in, "<", $file) or die "cannot read $file: $!";
      my $content = do { local $/; <$in> };
      close($in);
      my $re = qr/(?<![\w.\/-])$image(?::[A-Za-z0-9_][A-Za-z0-9_.-]{0,127})?(?:\@sha256:[a-f0-9]{64})?(?![\w.\/:\@-])/;
      my $n = ($content =~ s/$re/$new/g) || 0;
      if ($n > 0) {
        open(my $out, ">", $file) or die "cannot write $file: $!";
        print $out $content;
        close($out);
      }
      print $n;
    ' "$file")

    if [[ "$count" -gt 0 ]]; then
      updated+=("$file")
    fi
  done

  if [[ "$matched" == false ]]; then
    echo "::warning::File pattern did not match any file: '$pattern'" >&2
  fi
done <<< "$FILES"

echo "$new_ref"
if [[ ${#updated[@]} -gt 0 ]]; then
  printf '%s\n' "${updated[@]}"
fi
