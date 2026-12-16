# wait-for-sync

Venter til en applikasjon i Argo CD er `Synced` og `Healthy` (på riktig
commit), slik at workflowen trygt kan gå videre til neste miljø.

Actionen poller Argo CD sitt REST-API. Den trenger ingen lagret Argo-secret:
jobbens GitHub OIDC-token veksles inn hos Argo CD sin innebygde Dex i et
kortlevd token (se «Tilgang til Argo CD»). Den feiler hvis applikasjonen blir
`Degraded`, synkroniseringen feiler, eller tidsgrensen nås.

## Bruk

Typisk brukt rett etter `apps-repo/update-image`, slik at neste miljø først
oppdateres når forrige miljø er grønt:

```yaml
jobs:
  deploy-dev:
    runs-on: ubuntu-latest
    permissions:
      contents: read
      id-token: write # påkrevd: brukes til Octo STS og til innlogging i Argo CD
    steps:
      - id: update
        uses: kartverket/actions/apps-repo/update-image@<sha>
        with:
          apps-repo: kartverket/my-team-apps
          identity: my-app
          image: ghcr.io/${{ github.repository }}
          digest: ${{ needs.build.outputs.digest }}
          files: |
            env/atgcp1-dev/my-app-main/app.yaml
          # mode: push (default). Se «Begrensninger».

      - uses: kartverket/actions/apps-repo/wait-for-sync@<sha>
        with:
          argocd-url: https://argocd.example.no
          app-name: my-app-dev
          expected-revision: ${{ steps.update.outputs.commit-sha }}
          tailscale-oauth-client-id: ${{ secrets.TS_OAUTH_CLIENT_ID }}
          tailscale-oauth-secret: ${{ secrets.TS_OAUTH_SECRET }}

  deploy-prod:
    needs: deploy-dev # kjører først når dev er Synced og Healthy
    # ...
```

## Hva regnes som «grønt lys»?

Actionen lykkes når **alle** disse er oppfylt:

- `sync.status` er `Synced`
- `health.status` er `Healthy`
- det pågår ingen sync-operasjon (`operationState.phase` er ikke `Running`)
- synket revisjon (`status.sync.revision`) er lik `expected-revision`
  (full SHA eller prefiks på minst 7 tegn). Uten `expected-revision` hoppes
  dette over og det logges en advarsel. Da kan actionen se en gammel
  `Synced`/`Healthy`-tilstand før Argo CD har oppdaget den nye committen.

Actionen feiler **umiddelbart** (med `fail-on-degraded: 'true'`, som er
default) hvis:

- applikasjonen er `Synced` på forventet revisjon, men `Degraded`
- siste sync-operasjon for forventet revisjon har fase `Failed` eller `Error`

Tilstand fra eldre revisjoner (f.eks. en gammel mislykket sync) ignoreres så
lenge `expected-revision` er satt. Ellers feiler actionen når `timeout` nås,
og feilmeldingen viser sist observerte tilstand (og eventuelle
`ComparisonError`-meldinger fra Argo CD).

Midlertidige feil mot Argo CD og GitHub (nettverk, HTTP 5xx) prøves på nytt.
HTTP 403/404 fra Argo CD feiler med en gang. Ved 401 (utløpt token) hentes et
nytt token én gang før actionen gir opp.

## Tilgang til Argo CD

### Innlogging med GitHub OIDC

Actionen bruker ikke statiske tokens. Slik foregår innloggingen:

1. Actionen henter et OIDC-token fra GitHub med audience `oidc-audience`
   (default `argocd-github-actions`). Jobben må ha
   `permissions: id-token: write`.
2. Tokenet veksles inn hos Argo CD sin innebygde Dex på
   `<argocd-url>/api/dex/token` (OAuth 2.0 token exchange, RFC 8693), via
   connectoren `dex-connector-id` (default `github-actions`) og Argo CD sin
   innebygde klient `argo-cd-cli`.
3. Dex-tokenet brukes som bearer-token mot Argo CD API-et. Navn og grupper
   tokenet fikk logges, slik at det er lett å feilsøke RBAC.

Alle tokens maskeres i loggen og sendes til `curl` via stdin, aldri som
argumenter.

### Oppsett i Argo CD

Dette gjøres én gang i Argo CD, ikke per team.

`argocd-cm`: legg til en connector i `dex.config` ved siden av eksisterende
connectorer. Den lager gruppen `github:<org>` fra `repository_owner`-claimet i
GitHub-tokenet:

```yaml
  - type: oidc
    id: github-actions
    name: GitHub Actions
    config:
      issuer: https://token.actions.githubusercontent.com
      clientID: argocd-github-actions   # = oidc-audience i actionen
      clientSecret: unused
      scopes: [openid]
      userNameKey: sub
      insecureEnableGroups: true
      claimModifications:
        newGroupFromClaims:
          - claims: [repository_owner]
            prefix: github
            delimiter: ":"
```

`argocd-rbac-cm`: gi gruppen lesetilgang til applikasjoner (`scopes` må
inneholde `groups`, som er default):

```csv
p, role:ci-readonly, applications, get, */*, allow
g, github:kartverket, role:ci-readonly
```

Dette gir alle workflows i `kartverket`-organisasjonen lesetilgang til alle
applikasjoner i alle prosjekter, men ingen skrivetilgang. Actionen gjør ingen
sync eller refresh.

> Argo CD svarer med `403` også når applikasjonen ikke finnes. Sjekk `app-name`
> og `project` hvis du får det, og se på identiteten (`groups`) som logges.

### Tailscale

Hvis Argo CD bare er tilgjengelig via Tailscale, sett
`tailscale-oauth-client-id` og `tailscale-oauth-secret` (f.eks. fra
organisasjons-secrets). Actionen kobler da runneren til tailnettet med
[`tailscale/github-action`](https://github.com/tailscale/github-action) før den
snakker med Argo CD. Runneren får taggen i `tailscale-tags` (default `tag:github-runner`).
Taggen må være tillatt for OAuth-klienten i Tailscale ACL-ene, og ACL-ene må
gi taggen tilgang til Argo CD. Både Argo CD API-et og Dex nås gjennom
Tailscale.

Hvis tailnettet allerede er satt opp tidligere i jobben, la begge
Tailscale-inputene stå tomme.

## Begrensninger

- Bare `mode: push` fra `update-image` støttes, siden `commit-sha` da er
  committen på målbranchen. I `pull-request`-modus er `commit-sha` en commit på
  PR-branchen, og Argo CD vil aldri synke til den revisjonen.
- Applikasjoner med flere kilder (multi-source) støttes ikke. Det er bare
  `status.sync.revision` som sjekkes.
- Actionen poller bare. Den trigger ikke refresh eller sync i Argo CD, så den
  er avhengig av at Argo CD oppdager committen selv (polling-intervallet, eller
  webhook).
- Krever `bash`, `curl` og `jq` på runneren (finnes på `ubuntu-latest`).

## Inputs

| Input | Påkrevd | Default | Beskrivelse |
| --- | --- | --- | --- |
| `argocd-url` | ja | | URL til Argo CD, f.eks. `https://argocd.example.no` |
| `app-name` | ja | | Navn på Argo CD-applikasjonen |
| `oidc-audience` | nei | `argocd-github-actions` | Audience for GitHub OIDC-tokenet. Må være lik `clientID` i Dex-connectoren |
| `dex-connector-id` | nei | `github-actions` | Id til Dex-connectoren som stoler på GitHub Actions |
| `expected-revision` | nei | | Commit-SHA applikasjonen skal være synket til |
| `project` | nei | | Argo CD-prosjekt |
| `app-namespace` | nei | | Namespace til Application-ressursen |
| `timeout` | nei | `600` | Maks ventetid i sekunder |
| `interval` | nei | `10` | Sekunder mellom hver polling |
| `fail-on-degraded` | nei | `true` | Feil med en gang ved `Degraded` / feilet sync. Ved `false` ventes det til tidsgrensen |
| `tailscale-oauth-client-id` | nei | | Tailscale OAuth client id. Kobler til Tailscale når satt |
| `tailscale-oauth-secret` | hvis client id er satt | | Tailscale OAuth secret |
| `tailscale-tags` | nei | `tag:github-runner` | Tagger runneren får i tailnettet |

## Outputs

| Output | Beskrivelse |
| --- | --- |
| `sync-status` | Sist observerte sync-status, f.eks. `Synced` |
| `health-status` | Sist observerte health-status, f.eks. `Healthy` |
| `revision` | Sist observerte synkede revisjon |
| `elapsed-seconds` | Hvor lenge actionen ventet |

Outputs settes også når actionen feiler. I tillegg skrives en oppsummering til
jobbens *step summary*.

## Feilsøking

| Feilmelding | Sannsynlig årsak |
| --- | --- |
| `No GitHub OIDC token available` | Jobben mangler `permissions: id-token: write` |
| `Dex token exchange failed (HTTP 400 …)` | Feil `dex-connector-id`, `oidc-audience` ≠ `clientID` i connectoren, eller token exchange er ikke tillatt i Dex. Se loggene til `argocd-dex-server` |
| `Argo CD rejected the Dex token (HTTP 401)` | Argo CD godtar ikke tokenet fra Dex. Se loggene til `argocd-server` |
| `HTTP 403 … (identity: …)` | Gruppen i identiteten mangler i `argocd-rbac-cm`, eller applikasjonen finnes ikke |
| `Could not read … (HTTP 000)` | Argo CD nås ikke. Sjekk Tailscale-oppsettet og `argocd-url` |

## Filer

- `action.yml` – composite-action (validering, valgfri Tailscale, kjører `wait.sh`)
- `wait.sh` – innlogging via GitHub OIDC og Dex, og pollingløkken mot Argo CD API-et
