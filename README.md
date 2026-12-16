# Actions

Gjenbrukbare GitHub actions som kan brukes av produktteam.

## Utvikling

### Hvordan actions er låst

Actions låses på to måter i dette repoet, og hver måte beskytter noe
forskjellig.

**Lockfilen** (`.github/workflows/actions.lock`) gjelder workflowene i
`.github/workflows/`. For hver workflow lister lockfilen alle actions
som kjører når workflowen kjører, med en eksakt commit for hver. Hvis
en workflow kaller en action fra dette repoet, for eksempel
`$/opa/lint`, er også actionene som `opa/lint` bruker med i lockfilen,
som `open-policy-agent/setup-regal`. Fordi lockfilen låser commiten,
holder det å bruke versjonstagger i workflowene, for eksempel
`actions/checkout@v7.0.1`.

**SHA-referanser i `action.yml`** gjelder når andre repoer bruker
actionene herfra, for eksempel `kartverket/actions/opa/lint@<sha>`. Andre
repoer leser ikke lockfilen i dette repoet, så det er `uses:`-linjen i
`action.yml` som bestemmer hvilken commit som kjører. Bruk derfor full
commit-SHA med versjonen som kommentar:

```yaml
uses: open-policy-agent/setup-opa@b2b258e089860efaadaaf71bf6e3aecb4a3eeff1 # v2.4.0
```

En action som ingen workflow i dette repoet kaller, for eksempel
`manifests/diff`, er ikke med i lockfilen. For en slik action er
SHA-en i `action.yml` den eneste låsen.

### Oppdatere lockfilen

Lockfilen genereres med kommandoen under og skal ikke redigeres for
hånd. Kjør kommandoen hver gang du legger til, fjerner eller endrer en
`uses:`-referanse, enten i en workflow eller i en `action.yml`-fil, og
commit lockfilen sammen med endringen:

```sh
gh actions-lock
```

Dependabot oppdaterer actions i både workflowene og
`action.yml`-filene. Når Dependabot oppdaterer en action i en workflow,
oppdaterer Dependabot også lockfilen i samme PR.

### `$/` i stedet for `./`

Workflowene refererer til actionene i dette repoet med `$/`, for
eksempel `uses: $/opa/lint`. Med `$/` kjører GitHub actionen fra samme
commit som workflowen, slik at testene kjører mot endringene i PR-en.

Med `./` kjører GitHub det som ligger i arbeidskatalogen til runneren.
Da kan ikke `gh actions-lock` se hvilke actions actionen bruker
internt, og lockfilen kan ikke låse dem. Når lockfilen håndheves,
feiler jobben på steget som bruker actionen.
