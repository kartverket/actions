# Update apps-repo image

Updates the image reference in your team's **apps-repo** after the application
repo has built a new image, so the new version is rolled out by Argo CD without
a manual step.

```
app repo: build & push image ──► this action ──► apps-repo (commit or PR) ──► Argo CD ──► cluster
```

The action clones the apps-repo, replaces every reference to `image` in the
given `files` with the new tag and/or digest, and pushes the result (or opens a
pull request). It works on the text of the files, so **YAML** (e.g. `spec.image`
of a Skiperator `Application`) and **Jsonnet** are handled the same way, and
comments and formatting are preserved.

- `ghcr.io/org/app`, `ghcr.io/org/app:tag` and `ghcr.io/org/app@sha256:…` are
  all recognised and replaced. Look-alikes such as `ghcr.io/org/app-worker` are
  left alone.
- If the apps-repo already references the new image, nothing is committed
  (`changed=false`), so re-running a workflow is safe.
- Concurrent updates to a shared apps-repo are handled by retrying from the
  latest branch state.

## Usage

```yaml
name: build

on:
  push:
    branches: [main]

jobs:
  build:
    runs-on: ubuntu-latest
    permissions:
      contents: read
      packages: write
      id-token: write # required for Octo STS
    steps:
      - uses: actions/checkout@<sha>

      - uses: docker/login-action@<sha>
        with:
          registry: ghcr.io
          username: ${{ github.actor }}
          password: ${{ secrets.GITHUB_TOKEN }}

      - id: build
        uses: docker/build-push-action@<sha>
        with:
          push: true
          tags: ghcr.io/${{ github.repository }}:${{ github.sha }}

      - uses: kartverket/actions/apps-repo/update-image@<sha>
        with:
          apps-repo: kartverket/my-team-apps
          identity: my-app            # Octo STS trust policy, see below
          image: ghcr.io/${{ github.repository }}
          tag: ${{ github.sha }}
          digest: ${{ steps.build.outputs.digest }}
          files: |
            env/atgcp1-dev/my-app-main/app.yaml
```

With `tag` and `digest` the reference becomes `image:tag@digest`. Use only
`digest` for `image@digest`, or only `tag` for `image:tag`. Pinning by digest is
recommended since tags are mutable.

### Several environments

`files` takes several lines and globs (relative to the apps-repo root). Use one
step per environment if environments are promoted separately, e.g. dev on every
merge and prod after approval.

```yaml
files: |
  env/atgcp1-dev/my-app-main/app.yaml
  env/*/my-app-main/app.jsonnet
```

`**` is supported on Linux runners (bash 4+).

### ArgoKit v2

Apps-repos that generate manifests with [ArgoKit v2](https://github.com/kartverket/argokit)
(Jsonnet) work without extra configuration: point `files` at the
`application.jsonnet` files. The image is a string literal in
`application.new(name, image, port)`, which is rewritten in place:

```jsonnet
application.new(
  'my-app',
  'ghcr.io/kartverket/my-app:abc123@sha256:…',  // <- updated
  8080
)
```

The same goes for an image kept in a `local` (`local image = 'ghcr.io/…:tag';`).

> The reference must be **one string literal** containing the full image
> (`name:tag`, optionally `@digest`). Building it from parts, such as
> `'ghcr.io/org/app:' + version`, cannot be rewritten. The action fails with
> "No file … contained a reference" if it finds nothing to update
> (`fail-on-no-match`), so this is not silently ignored. Keep the full reference
> in one string and let this action change it.

See `testdata/apps-repo-argokit-v2` for examples of what is and isn't supported.

### Pull request instead of direct push

Use `mode: pull-request` if the apps-repo has branch protection or changes must
be reviewed. The action pushes `update-image/<image>-<tag>` and opens (or
reuses) a pull request against `branch`.

```yaml
- uses: kartverket/actions/apps-repo/update-image@<sha>
  with:
    apps-repo: kartverket/my-team-apps
    identity: my-app
    image: ghcr.io/${{ github.repository }}
    digest: ${{ steps.build.outputs.digest }}
    files: env/atgcp1-prod/my-app-main/app.yaml
    mode: pull-request
```

## Authentication (Octo STS)

The action uses [Octo STS](https://github.com/octo-sts/app) to exchange the
workflow's OIDC token for a short-lived token for the apps-repo. No long-lived
secret or PAT is needed. Prerequisites:

1. The Octo STS GitHub App is installed on the apps-repo.
2. The calling job has `permissions: id-token: write`.
3. The apps-repo contains a trust policy
   `.github/chainguard/<identity>.sts.yaml` that allows your app repo:

```yaml
# kartverket/my-team-apps/.github/chainguard/my-app.sts.yaml
issuer: https://token.actions.githubusercontent.com
subject: repo:kartverket/my-app:ref:refs/heads/main
permissions:
  contents: write
  pull_requests: write # only for mode: pull-request
```

The `identity` input is the file name without `.sts.yaml`. Scope the `subject`
as tightly as you can (specific repo and branch).

If you would rather bring your own token, set `token` instead of `identity`.
It needs `contents: write` (and `pull_requests: write` for pull-request mode)
on the apps-repo.

> If the apps-repo requires pull requests on `main`, a direct push is rejected.
> Use `mode: pull-request` there.

## Inputs

| Input | Required | Default | Description |
| --- | --- | --- | --- |
| `apps-repo` | yes | | Apps-repo as `owner/repo` |
| `image` | yes | | Image name without tag/digest |
| `tag` | one of `tag`/`digest` | | New tag |
| `digest` | one of `tag`/`digest` | | New digest, `sha256:<hex>` |
| `files` | yes | | Newline-separated files/globs relative to the apps-repo root |
| `branch` | no | `main` | Branch to update, or PR base branch |
| `mode` | no | `push` | `push` or `pull-request` |
| `identity` | unless `token` | | Octo STS trust policy name |
| `token` | unless `identity` | | Own token; skips Octo STS |
| `commit-message` | no | `Update <image> to <tag/digest>` | Commit message and PR title |
| `pr-branch` | no | `update-image/<image>-<tag/digest>` | Branch for `pull-request` mode |
| `fail-on-no-match` | no | `true` | Fail when no file references `image` |
| `commit-user-name` | no | `github-actions[bot]` | Commit author name |
| `commit-user-email` | no | `github-actions[bot]` noreply | Commit author email |

## Outputs

| Output | Description |
| --- | --- |
| `changed` | `true` if a commit was created |
| `commit-sha` | Commit SHA in the apps-repo |
| `pull-request-url` | PR URL (pull-request mode) |
| `updated-files` | Comma-separated list of files that referenced the image |
| `image-ref` | The full reference written to the apps-repo |

## Files

- `action.yml` – the composite action (input validation, Octo STS, runs `update.sh`)
- `update.sh` – clone, update, commit, push / open PR, with retry on push races
- `replace-image.sh` – the image reference rewrite
- `test.sh` – local tests against a throwaway git remote, also run in CI by
  `.github/workflows/test-update-image.yml`

## Testing locally

```sh
./test.sh
```

Needs `bash`, `git` and `perl`. Octo STS and pull-request mode need GitHub and
are not covered by the local tests.
