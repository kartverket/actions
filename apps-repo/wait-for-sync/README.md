# wait-for-sync

Venter til en applikasjon i Argo CD er `Synced` og `Healthy` (på riktig
commit), slik at workflowen trygt kan gå videre til neste miljø.

Actionen poller Argo CD sitt REST-API med et API-token. Den feiler hvis
applikasjonen blir `Degraded`, synkroniseringen feiler, eller tidsgrensen nås.

## Bruk

Typisk brukt rett etter `apps-repo/update-image`, slik at neste miljø først
oppdateres når forrige miljø er grønt:

```yaml
jobs:
  deploy-dev:
    runs-on: ubuntu-latest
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
          token: ${{ secrets.ARGOCD_TOKEN }}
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

Midlertidige feil mot Argo CD (nettverk, HTTP 5xx) prøves på nytt til tidsgrensen
er nådd. HTTP 401/403/404 feiler med en gang.

## Tilgang til Argo CD

### API-token

Opprett et token for en konto eller et prosjekt-role i Argo CD som kun har
`get` på applikasjonene som skal overvåkes, og legg det inn som en secret
(f.eks. `ARGOCD_TOKEN`). Actionen leser bare, og gjør ingen sync eller refresh.

Eksempel på RBAC-policy i Argo CD:

```csv
p, role:ci-readonly, applications, get, <project>/*, allow
g, ci, role:ci-readonly
```

> Argo CD svarer med `403` også når applikasjonen ikke finnes, så sjekk
> `app-name` og `project` hvis du får det.

### Tailscale

Hvis Argo CD bare er tilgjengelig via Tailscale, sett
`tailscale-oauth-client-id` og `tailscale-oauth-secret` (f.eks. fra
organisasjons-secrets). Actionen kobler da runneren til tailnettet med
[`tailscale/github-action`](https://github.com/tailscale/github-action) før den
snakker med Argo CD. Runneren får taggen i `tailscale-tags` (default `tag:ci`).
Taggen må være tillatt for OAuth-klienten i Tailscale ACL-ene, og ACL-ene må
gi taggen tilgang til Argo CD. Jobben trenger ikke ekstra `permissions`.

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
| `token` | ja | | Argo CD API-token (bruk en secret) |
| `expected-revision` | nei | | Commit-SHA applikasjonen skal være synket til |
| `project` | nei | | Argo CD-prosjekt |
| `app-namespace` | nei | | Namespace til Application-ressursen |
| `timeout` | nei | `600` | Maks ventetid i sekunder |
| `interval` | nei | `10` | Sekunder mellom hver polling |
| `fail-on-degraded` | nei | `true` | Feil med en gang ved `Degraded` / feilet sync. Ved `false` ventes det til tidsgrensen |
| `tailscale-oauth-client-id` | nei | | Tailscale OAuth client id. Kobler til Tailscale når satt |
| `tailscale-oauth-secret` | hvis client id er satt | | Tailscale OAuth secret |
| `tailscale-tags` | nei | `tag:ci` | Tagger runneren får i tailnettet |

## Outputs

| Output | Beskrivelse |
| --- | --- |
| `sync-status` | Sist observerte sync-status, f.eks. `Synced` |
| `health-status` | Sist observerte health-status, f.eks. `Healthy` |
| `revision` | Sist observerte synkede revisjon |
| `elapsed-seconds` | Hvor lenge actionen ventet |

Outputs settes også når actionen feiler. I tillegg skrives en oppsummering til
jobbens *step summary*.

## Filer

- `action.yml` – composite-action (validering, valgfri Tailscale, kjører `wait.sh`)
- `wait.sh` – pollingløkken mot Argo CD API-et
