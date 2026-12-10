# Oppdater image i apps-repo


Oppdaterer image-referansen i teamets **apps-repo** etter at applikasjonsrepoet
har bygget et nytt image, slik at den nye versjonen rulles ut av Argo CD uten
manuelle steg.

```
app-repo: bygg og push image ──► denne actionen ──► apps-repo (commit eller PR) ──► Argo CD ──► cluster
```

Actionen kloner apps-repoet, erstatter alle referanser til `image` i de angitte
filene (`files`) med ny tag og/eller digest, og pusher resultatet (eller åpner
en pull request). Den jobber på selve teksten i filene, så **YAML** (f.eks.
`spec.image` i en Skiperator `Application`) og **Jsonnet** håndteres på samme
måte, og kommentarer og formatering bevares.

- `ghcr.io/org/app`, `ghcr.io/org/app:tag` og `ghcr.io/org/app@sha256:…` blir
  alle gjenkjent og erstattet. Lignende navn som `ghcr.io/org/app-worker`
  blir ikke rørt.
- Hvis apps-repoet allerede refererer til det nye imaget, committes ingenting
  (`changed=false`), så det er trygt å kjøre en workflow på nytt.
- Samtidige oppdateringer i et delt apps-repo håndteres ved å prøve på nytt fra
  siste tilstand på branchen.

## Bruk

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
      id-token: write # kreves for Octo STS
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
          identity: my-app            # Octo STS trust policy, se under
          image: ghcr.io/${{ github.repository }}
          tag: ${{ github.sha }}
          digest: ${{ steps.build.outputs.digest }}
          files: |
            env/atgcp1-dev/my-app-main/app.yaml
```

Med både `tag` og `digest` blir referansen `image:tag@digest`. Bruk kun
`digest` for `image@digest`, eller kun `tag` for `image:tag`. Det anbefales å
låse til digest, siden tagger kan endres.

### Flere miljøer

`files` tar flere linjer og glob-mønstre (relative til roten av apps-repoet).
Bruk ett steg per miljø hvis miljøene promoteres separat, for eksempel dev ved
hver merge og prod etter godkjenning.

```yaml
files: |
  env/atgcp1-dev/my-app-main/app.yaml
  env/*/my-app-main/app.jsonnet
```

`**` støttes på Linux-runnere (bash 4+).

### ArgoKit v2

Apps-repoer som genererer manifester med [ArgoKit v2](https://github.com/kartverket/argokit)
(Jsonnet) fungerer uten ekstra konfigurasjon: pek `files` mot
`application.jsonnet`-filene. Imaget er en streng i
`application.new(name, image, port)`, og blir skrevet om på stedet:

```jsonnet
application.new(
  'my-app',
  'ghcr.io/kartverket/my-app:abc123@sha256:…',  // <- oppdateres
  8080
)
```

Det samme gjelder et image som ligger i en `local` (`local image = 'ghcr.io/…:tag';`).

> Referansen må være **én streng** som inneholder hele imaget
> (`name:tag`, eventuelt `@digest`). Hvis den bygges opp av deler, for eksempel
> `'ghcr.io/org/app:' + version`, kan den ikke skrives om. Actionen feiler med
> «No file … contained a reference» hvis den ikke finner noe å oppdatere
> (`fail-on-no-match`), så dette blir ikke stille ignorert. Hold hele
> referansen i én streng og la denne actionen endre den.

Se `testdata/apps-repo-argokit-v2` for eksempler på hva som støttes og ikke.

### Pull request i stedet for direkte push

Bruk `mode: pull-request` hvis apps-repoet har branch protection, eller hvis
endringer skal gjennomgås. Actionen pusher `update-image/<image>-<tag>` og
åpner (eller gjenbruker) en pull request mot `branch`.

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

## Autentisering (Octo STS)

Actionen bruker [Octo STS](https://github.com/octo-sts/app) til å veksle
workflowens OIDC-token mot et kortlevd token for apps-repoet. Du trenger ingen
langlevde hemmeligheter eller PAT. Forutsetninger:

1. Octo STS GitHub App er installert på apps-repoet.
2. Jobben som kaller actionen har `permissions: id-token: write`.
3. Apps-repoet inneholder en trust policy
   `.github/chainguard/<identity>.sts.yaml` som gir app-repoet ditt tilgang:

```yaml
# kartverket/my-team-apps/.github/chainguard/my-app.sts.yaml
issuer: https://token.actions.githubusercontent.com
subject: repo:kartverket/my-app:ref:refs/heads/main
permissions:
  contents: write
  pull_requests: write # kun for mode: pull-request
```

Inputen `identity` er filnavnet uten `.sts.yaml`. Avgrens `subject` så smalt som
mulig (bestemt repo og branch).

Hvis du heller vil bruke eget token, sett `token` i stedet for `identity`. Det
trenger `contents: write` (og `pull_requests: write` for pull-request-modus) på
apps-repoet.

> Hvis apps-repoet krever pull requests på `main`, blir direkte push avvist.
> Bruk `mode: pull-request` i så fall.

## Inputs

| Input | Påkrevd | Default | Beskrivelse |
| --- | --- | --- | --- |
| `apps-repo` | ja | | Apps-repo som `owner/repo` |
| `image` | ja | | Image-navn uten tag/digest |
| `tag` | én av `tag`/`digest` | | Ny tag |
| `digest` | én av `tag`/`digest` | | Ny digest, `sha256:<hex>` |
| `files` | ja | | Filer/glob-mønstre, ett per linje, relative til roten av apps-repoet |
| `branch` | nei | `main` | Branch som oppdateres, eller basebranch for PR |
| `mode` | nei | `push` | `push` eller `pull-request` |
| `identity` | hvis ikke `token` | | Navn på Octo STS trust policy |
| `token` | hvis ikke `identity` | | Eget token; hopper over Octo STS |
| `commit-message` | nei | `Update <image> to <tag/digest>` | Commit-melding og PR-tittel |
| `pr-branch` | nei | `update-image/<image>-<tag/digest>` | Branch i `pull-request`-modus |
| `fail-on-no-match` | nei | `true` | Feil hvis ingen fil refererer til `image` |
| `commit-user-name` | nei | `github-actions[bot]` | Navn på commit-forfatter |
| `commit-user-email` | nei | `github-actions[bot]` noreply | E-post til commit-forfatter |

## Outputs

| Output | Beskrivelse |
| --- | --- |
| `changed` | `true` hvis en commit ble opprettet |
| `commit-sha` | Commit-SHA i apps-repoet |
| `pull-request-url` | URL til PR (pull-request-modus) |
| `updated-files` | Kommaseparert liste over filer som refererte til imaget |
| `image-ref` | Hele referansen som ble skrevet til apps-repoet |

## Filer

- `action.yml` – selve composite-actionen (validering av input, Octo STS, kjører `update.sh`)
- `update.sh` – kloner, oppdaterer, committer, pusher / åpner PR, med retry ved push-konflikter
- `replace-image.sh` – omskrivingen av image-referansen
- `test.sh` – lokale tester mot et midlertidig git-remote, kjøres også i CI av
  `.github/workflows/test-update-image.yml`

## Test lokalt

```sh
./test.sh
```

Krever `bash`, `git` og `perl`. Octo STS og pull-request-modus krever GitHub og
dekkes ikke av de lokale testene.
