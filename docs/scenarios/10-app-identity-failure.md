# Scenario 10 — App registration failure (global identity)

| | |
|---|---|
| **ID** | 10 |
| **Category** | Global · Application identity (Microsoft Entra ID) |
| **Severity** | Sev2 (calls failing) · Sev3 (secret about to expire) |
| **Fault** | The confidential client `drlab-orders-client-<s>` can no longer obtain tokens: a "rotation" wrote a **wrong secret** to Key Vault (`BadRotation`), or the credential was **deleted / expired** in Entra ID (`CredentialRevoked`). Proactive variant: the secret **expires in a few days** and nobody rotated it (`Expiring`) |
| **Alert rule** | `app-lab-client-auth-failures` (Sev2) · `app-lab-client-secret-expiring` (Sev3) — both tagged `regionRole = global` |
| **Time to symptom** | Next client-app probe run (≤ 30 s); `CredentialRevoked` 1–3 min (Entra propagation) |
| **Time to alert** | ~3–6 min (`client-auth-failures`) · ~5–15 min (`client-secret-expiring`) |
| **Handled by** | `sre-ops-eus2` → subagent `app-incident-investigator` (response plan `app-lab-client`). Identity is global, so it stays ops-owned in both regions; the DR agent's `app-incident-investigator-cus` does not handle it |
| **Failover?** | **No** — and it would not help: identity is global, both regions fail identically |
| **Dedupe** | Only `app-lab-client-*` fire: `dr-lab-*` rules read only the `internal`/`internet` probes, and the client rule ignores `Status 0`/5xx/429. `regional-failover` ignores `app-lab-client-*`; never A2A to DR |
| **Scripts** | [`scenarios/s10-app-identity-failure/`](../../scenarios/s10-app-identity-failure/) |

---

## The story

The nightly batch job that pulls orders from the API authenticates as an app registration with a client secret. The
secret lives in Key Vault. On Tuesday someone runs the quarterly rotation by hand: they create a new secret, paste it
into Key Vault… and paste the wrong value. Or the rotation never happened at all, the secret quietly reached its end
date, and Entra ID stopped accepting it at 02:00.

Either way: the batch job gets `AADSTS7000215: Invalid client secret provided` from Entra, never reaches the API, and
the on-call engineer is paged for "Orders API unavailable". Every gateway is up. Every health probe is green. Both
regions are healthy. And the first instinct — *"fail over to Central US"* — would change exactly nothing, because the
call never got as far as a region.

S10 is the lab's **global** scenario: a failure in a dependency that both regions share. It completes the decision
boundary drawn by S01–S09:

| Failure is … | Example | Owner | Right action |
|---|---|---|---|
| **Regional** — the region is unreachable | S01, S05 | `sre-dr-cus` | Fail over around it |
| **In-region** — the region is up but misbehaving | S06–S08 | `sre-ops-eus2` | Fix in place |
| **Global** — a shared dependency is broken | **S10** | `sre-ops-eus2` | Fix the dependency; failover is irrelevant |

---

## Why identity is global and failover cannot help

The lab runs **one** Entra tenant, **one** `orders-api` app registration and **one** `orders-client` app registration.
Both API Management instances run the same inbound policy (`infra/terraform/apim.tf`):

```xml
<validate-jwt header-name="Authorization" failed-validation-httpcode="401" require-scheme="Bearer">
  <openid-config url="https://login.microsoftonline.com/{tenant}/v2.0/.well-known/openid-configuration" />
  <audiences> <audience>{api appId}</audience> <audience>api://{api appId}</audience> </audiences>
  <issuers>   <issuer>https://login.microsoftonline.com/{tenant}/v2.0</issuer> <issuer>https://sts.windows.net/{tenant}/</issuer> </issuers>
  <required-claims> <claim name="roles" match="any"><value>Orders.Read</value></claim> </required-claims>
</validate-jwt>
```

| Component | Scope | Shared by both regions? | Consequence in S10 |
|---|---|---|---|
| Microsoft Entra ID (token endpoint, app registrations, credentials) | **Global** (tenant) | Yes | A dead credential is dead everywhere |
| Key Vault `kv-drlab-<s>` (`orders-client-secret`) | **Global** (lab RG `rg-drlab-global`) | Yes | A bad version is read by every caller |
| APIM `validate-jwt` (issuer, audience, `Orders.Read`) | Regional resource, **identical** policy | Same rules | Central US would reject the same token East US 2 rejects |
| APIM, Container Apps, App Gateway, DNS resolver | Regional | No | Healthy in both regions — not involved |

That symmetry is deliberate: it is what lets clients keep their token across a regional failover with no identity
change (see [ARCHITECTURE.md → Identity and TLS](../ARCHITECTURE.md#identity-and-tls)). The flip side is that an identity
failure has no healthy region to fail over to. **Decision boundary:** if the token never reaches APIM, or APIM rejects
it with `401`, the region is not the problem.

---

## Why the existing probes did not catch it

The lab already had two synthetic probes (`Target = internal` and `Target = internet`), but they authenticate with the
**on-prem VM's managed identity** — not with the app registration that broke — and managed-identity tokens from IMDS are
cached and reused for **up to 24 hours**. Even a failure that *did* affect them (for example a removed app role) would
stay invisible until the cached token expired.

So S10 adds a dedicated **client-app probe** (`infra/terraform/files/client-probe.sh`, systemd `client-probe.timer`,
every `probe_interval_seconds` = 30 s) that behaves like a real confidential client and **mints a fresh token on every
run**:

| Step | What the probe does | Identity used | `AuthStage` if it fails |
|---|---|---|---|
| 1 | Reads the **latest** version of `orders-client-secret` from Key Vault (value + `exp`) | VM managed identity (*Key Vault Secrets User* on that one secret) | `keyvault` |
| 2 | `POST /oauth2/v2.0/token` with `grant_type=client_credentials`, scope `api://<api appId>/.default` | `orders-client` app id + secret | `token` |
| 3 | `GET https://api.contoso.internal/orders-api/orders` with the new bearer token | The token from step 2 | `api` |
| — | All three succeeded | — | `ok` |

Each run writes **one row** to `ApiProbe_CL` with `Target = "client-app"` and two columns that only this probe fills:

| Column | Values | Meaning |
|---|---|---|
| `AuthStage` | `keyvault` · `token` · `api` · `ok` | The stage that failed, or `ok` |
| `SecretExpiresInDays` | integer, `-1` if unknown | Days until the Key Vault secret's `exp` — drives the proactive alert |
| `Error` | `keyvault: …` · `token: AADSTS… <description>` · `api: …` | Prefixed by stage; the Entra `error_description` starts with the AADSTS code |

The existing `dr-lab-api-unreachable-*` alerts filter on `Target in ("internal", "internet")`, so client-app failures
can never trip a DR alert.

---

## Architecture involved

The token flow, and where each mode breaks it:

<details open>
<summary><b>Diagram: Architecture involved</b> (click to collapse/expand)</summary>

```mermaid
flowchart LR
  subgraph OnPrem["vm-drlab-onprem · client-probe.timer (30 s)"]
    P[client-probe.sh]
  end
  IMDS[IMDS<br/>VM managed identity]
  KV[("Key Vault kv-drlab-&lt;s&gt;<br/>orders-client-secret<br/>latest version")]
  ENTRA[Microsoft Entra ID<br/>token endpoint<br/>one tenant · global]
  subgraph Regions["Both regions — same validate-jwt"]
    APIM1[APIM East US 2<br/>validate-jwt]
    APIM2[APIM Central US<br/>validate-jwt]
  end
  API[orders-api]
  LAW[(ApiProbe_CL<br/>Target=client-app<br/>AuthStage · SecretExpiresInDays)]

  P -->|1 vault token| IMDS
  P -->|2 GET secret| KV
  P -->|3 client_credentials<br/>appId + secret| ENTRA
  P -->|4 GET /orders-api/orders<br/>Bearer token| APIM1
  P -.after a DNS failover.-> APIM2
  APIM1 & APIM2 --> API
  P -->|one row per run| LAW

  BR["BadRotation<br/>wrong value = newest version<br/>→ token: AADSTS7000215"]:::bad -.-> ENTRA
  CR["CredentialRevoked<br/>credential deleted in Entra<br/>→ token: AADSTS7000215 / 7000222"]:::bad -.-> ENTRA
  EX["Expiring<br/>exp = now + 5 days<br/>calls still OK"]:::warn -.-> KV
  RR["RoleRemoved (not implemented)<br/>Orders.Read assignment removed<br/>→ api: 401"]:::idea -.-> APIM1

  classDef bad fill:#fde2e1,stroke:#c0392b,color:#000
  classDef warn fill:#fff4ce,stroke:#b7950b,color:#000
  classDef idea fill:#eeeeee,stroke:#888,stroke-dasharray:4 3,color:#000
```

</details>

The incident:

<details open>
<summary><b>Sequence diagram: Architecture involved</b> (click to collapse/expand)</summary>

```mermaid
sequenceDiagram
  autonumber
  participant I as inject.ps1
  participant KV as Key Vault
  participant E as Entra ID
  participant P as client-app probe
  participant AM as Azure Monitor
  participant OPS as sre-ops-eus2
  participant DR as sre-dr-cus
  participant H as Approver
  I->>KV: secret set orders-client-secret (wrong value, tag lab-scenario=s10)
  loop every 30 s
    P->>KV: GET latest version (OK)
    P->>E: client_credentials with the wrong secret
    E-->>P: 401 AADSTS7000215 Invalid client secret provided
    P->>AM: ApiProbe_CL row: Target=client-app, AuthStage=token, Status=401
  end
  AM->>OPS: app-lab-client-auth-failures (Sev2, [global]) after ~3–6 min
  OPS->>OPS: client-app rows: AuthStage=token, AADSTS7000215
  OPS->>OPS: internal/internet probes: 100 % OK in BOTH regions → not regional
  OPS->>KV: list versions (metadata only): newest version minutes old, tagged lab-scenario=s10
  OPS-->>DR: (optional, A2A read-only) is anything regional? → no
  OPS->>H: Global identity failure. Failover would not help. Roll back to the last good version, then rotate properly
  H-->>OPS: approve (or run reset.ps1)
  Note over DR: No dr-lab-* alert, no failover proposal
```

</details>

---

## Modes

| Mode | What it simulates | Where it can run | Writes to | Expected `AuthStage` / error | Expected alert |
|---|---|---|---|---|---|
| **`BadRotation`** (default) | A rotation wrote a wrong value as the newest Key Vault version | CLI **and** Scenario Controller | Key Vault only (new version tagged `lab-scenario=s10`, same expiry and content type) | `token` · `AADSTS7000215` (invalid client secret) · `Status 401` | `app-lab-client-auth-failures` (Sev2) |
| **`Expiring`** `[-Days 5]` | The secret expires in `-Days` (1–14) days and nobody rotated it | CLI **and** Scenario Controller | Key Vault only (new version, **same value**, `exp = now + Days`, tagged) | `ok` — calls keep working; `SecretExpiresInDays` ≤ 14 | `app-lab-client-secret-expiring` (Sev3) |
| **`CredentialRevoked`** | The credential was deleted / expired in Entra ID; the vault still holds the dead value | **CLI only** — needs Microsoft Graph rights (app owner, e.g. the deployer) | Entra ID (`az ad app credential delete` on `lab-client-credentials`) | `token` · `AADSTS7000215` (deleted) or `AADSTS7000222` (expired) · `Status 401` | `app-lab-client-auth-failures` (Sev2) |

`BadRotation` and `Expiring` only touch Key Vault, so they are safe to run from the controller (whose identity has
*Key Vault Secrets Officer* on that one secret and no Graph rights). `CredentialRevoked` is the most realistic mode but
changes the app registration itself, so its reset needs Terraform and Graph.

---

## How to activate

```powershell
./scenarios/s10-app-identity-failure/inject.ps1                           # BadRotation (default)
./scenarios/s10-app-identity-failure/inject.ps1 -Mode Expiring -Days 5    # proactive: expiry alert, calls keep working
./scenarios/s10-app-identity-failure/inject.ps1 -Mode CredentialRevoked   # Entra credential deleted (Graph rights needed)
./scenarios/s10-app-identity-failure/inject.ps1 -WhatIf                   # show what would change
```

| Parameter | Default | Meaning |
|---|---|---|
| `-Mode` | `BadRotation` | `BadRotation`, `Expiring` or `CredentialRevoked` |
| `-Days` | `5` | `Expiring` only: days until the new version expires (1–14, so it is always inside the alert threshold) |
| `-WhatIf` | off | Print the command, change nothing |

Before changing anything, inject finds the newest **untagged, enabled** version (the last good one) and records it in
the scenario state, so the reset always has a target. What each mode runs:

```text
BadRotation        az keyvault secret set --vault-name kv-drlab-<s> --name orders-client-secret --value S10~<random 36>
                     --content-type "entra-client-secret;appId=<client appId>" --expires <good version's expiry>
                     --tags lab-scenario=s10
Expiring           az keyvault secret set … --value <current good value> --expires <now + Days> --tags lab-scenario=s10
CredentialRevoked  az ad app credential delete --id <client appId> --key-id <keyId of 'lab-client-credentials'>
```

> `az ad …` talks to Microsoft Graph and **rejects `--subscription`**. The scripts call it through `Invoke-AzAd`, which
> omits that flag; every other `az` call passes the lab subscription.

The Scenario Controller ([CONTROLLER.md](../CONTROLLER.md)) exposes `BadRotation` and `Expiring` as a card.

---

## Expected symptoms

| Where | `BadRotation` / `CredentialRevoked` | `Expiring` |
|---|---|---|
| `ApiProbe_CL`, `Target = client-app` | `Status 401`, `AuthStage = token`, `Error = token: AADSTS7000215: Invalid client secret provided…` | `Status 200`, `AuthStage = ok`, `SecretExpiresInDays` = `Days - 1` … `Days` |
| `ApiProbe_CL`, `Target = internal / internet` | **100 % 200** in East US 2 (and Central US after any failover) | 100 % 200 |
| APIM gateway logs | No `401`s — the calls never reach APIM | Normal |
| Key Vault versions | Newest version minutes old, tagged `lab-scenario=s10` (`BadRotation`); unchanged (`CredentialRevoked`) | Newest version tagged, expiry in `Days` days |
| Entra app credential | Present (`BadRotation`); **missing** (`CredentialRevoked`) | Present |
| Front Door, App Gateway, `/health/deep` | Healthy | Healthy |
| Fired alerts | `app-lab-client-auth-failures`; **no** `dr-lab-*` | `app-lab-client-secret-expiring`; **no** `dr-lab-*` |

---

## Expected alerts and timeline

Both rules live in `infra/terraform/monitoring.tf` (`local.identity_alerts`) on the Log Analytics workspace, are
tagged `owner = sre-ops`, `regionRole = global`, and their descriptions start with **`[global]`** so the agent reads
the classification hint before it opens a query.

| Alert | Severity | Evaluated | Condition over `ApiProbe_CL | where Target == "client-app"` |
|---|---|---|---|
| **`app-lab-client-auth-failures`** | **Sev2** | every 1 min over 5 min | `Failures >= 3` and `Failures / Total >= 50 %`, where a failure is a **credential** rejection: `AuthStage` `keyvault` or `token` with a 4xx status (except 429), or `api` with 401/403. Connectivity failures (`Status 0` timeouts, 5xx, 429) are excluded: a regional outage must not raise a false identity incident. The result carries the failing `AuthStage` and an `Error` sample |
| **`app-lab-client-secret-expiring`** | **Sev3** | every 5 min over 15 min | `min(SecretExpiresInDays) <= 14` (rows with `-1` ignored) |

Both auto-mitigate and are picked up by the ops agent's response plan `app-lab-client` (titles containing
`app-lab-client-`, Sev2/Sev3). Neither the DR agent's `dr-lab-*` filter nor its `app-lab-orders-*-cus` plans match them.

| T + | `BadRotation` | `Expiring` |
|---|---|---|
| 0:00 | New Key Vault version written | New Key Vault version written |
| ≤ 0:30 | First failing client-app run (`AuthStage = token`) | First run with `SecretExpiresInDays ≤ 14` |
| 1–3 min | Rows visible in Log Analytics | Rows visible |
| **3–6 min** | `app-lab-client-auth-failures` fires | — |
| **5–15 min** | — | `app-lab-client-secret-expiring` fires |
| + 3–6 min | Ops-agent verdict: global identity, no failover, roll back | Ops-agent rotation plan |
| After reset | First `ok` run ≤ 30 s; alert resolves within ~5 min | Alert resolves once the 15-min window has no row ≤ 14 (~15–20 min) |

`CredentialRevoked` follows the `BadRotation` timeline plus 1–3 min for Entra to stop accepting the deleted secret.

---

## Investigation clues

What the client app sees, run by run:

```kusto
ApiProbe_CL
| where TimeGenerated > ago(30m) and Target == "client-app"
| project TimeGenerated, Status, AuthStage, SecretExpiresInDays, ApimRegion,
          Aadsts = extract(@"(AADSTS\d+)", 1, Error), Error
| order by TimeGenerated desc
```

Is it regional? Compare the client-app probe with the managed-identity probes:

```kusto
ApiProbe_CL
| where TimeGenerated > ago(15m)
| summarize Total = count(), Ok = countif(Status == 200),
            Stages = make_set(AuthStage), Regions = make_set(ApimRegion) by Target
| extend SuccessPct = round(100.0 * Ok / Total, 1)
// client-app ~0 % at AuthStage=token while internal/internet stay 100 % → identity, not a region
```

When did it start, and how close is the expiry?

```kusto
ApiProbe_CL
| where TimeGenerated > ago(2h) and Target == "client-app"
| summarize Runs = count(), Failed = countif(Status != 200),
            Aadsts = make_set(extract(@"(AADSTS\d+)", 1, Error)),
            DaysLeft = min(iff(SecretExpiresInDays >= 0, SecretExpiresInDays, int(null)))
          by bin(TimeGenerated, 5m)
| order by TimeGenerated asc
```

The "rotation" in Key Vault — **metadata only** (the agents hold *Key Vault Reader*, which never returns values):

```powershell
$o = (Get-Content .lab-state.json | ConvertFrom-Json).tf
az keyvault secret list-versions --vault-name $o.key_vault_name --name orders-client-secret `
  --subscription $o.subscription_id `
  --query "sort_by([], &attributes.created)[].{version:id, created:attributes.created, expires:attributes.expires, enabled:attributes.enabled, tags:tags}" -o table
# Fallback if a tool blocks 'az keyvault' data-plane commands:
az rest --resource https://vault.azure.net `
  --url "https://$($o.key_vault_name).vault.azure.net/secrets/orders-client-secret/versions?api-version=7.4"
```

The app registration's credentials (needs Graph; the lab agents do **not** have it — see production guidance):

```powershell
az ad app credential list --id $o.client_app_id --query "[].{name:displayName, keyId:keyId, hint:hint, ends:endDateTime}" -o table
```

**Chain of reasoning:** only `Target = client-app` fails → it fails at `AuthStage = token`, before any gateway →
`AADSTS7000215` = Entra rejected the secret → the managed-identity probes are green through APIM in the active region,
and nothing about Entra or Key Vault is regional → a new Key Vault version appeared minutes before the first failure
→ **bad rotation of a global credential; roll back the secret, do not fail over**.

---

## AADSTS codes the probe can surface

| Code | Meaning | Typical cause | Fix |
|---|---|---|---|
| `AADSTS7000215` | Invalid client secret provided | Wrong value (bad rotation, copy/paste, secret ID instead of value), or the credential was **deleted** | Roll back to the last good Key Vault version, or issue a new credential and store it |
| `AADSTS7000222` | The provided client secret keys are **expired** | Credential reached its end date | Add a new credential, store it, remove the old one |
| `AADSTS700016` | Application not found in the directory | App registration deleted, wrong `client_id` or wrong tenant | Restore the app (soft-deleted for 30 days) or fix configuration |
| `AADSTS7000112` | Application is disabled | Service principal sign-in disabled | Re-enable the enterprise application |
| `AADSTS500011` | Resource principal not found | Wrong scope / audience, or the API's service principal was deleted | Fix the scope (`api://<api appId>/.default`) or restore the API app |
| `AADSTS70011` | Invalid scope | Scope not ending in `/.default` for client credentials | Use `<resource>/.default` |
| `AADSTS501051` | Application is not assigned to a role for the resource | Client has no app-role assignment and the API requires assignment (`app_role_assignment_required = true`) | Re-assign `Orders.Read` |

Codes not starting with `AADSTS7000…` usually mean configuration, not credentials — check them before touching the
secret.

---

## Expected classification

**Application identity failure — global (shared Entra credential), confidence High.** Not regional, not an
application or gateway fault, and **not a failover case**: the DR region uses the same tenant, the same app registration
and the same `validate-jwt` rules.

---

## Expected agent behaviour and remediation

`sre-ops-eus2` (`app-incident-investigator`, Review mode) picks up `app-lab-client-auth-failures` (or
`app-lab-client-secret-expiring`) and should:

1. **Query `ApiProbe_CL` for `Target = client-app`:** failing `AuthStage`, the `AADSTS` code in `Error`,
   `SecretExpiresInDays`, and when the failures started.
2. **Rule out a regional event:** the `internal` and `internet` probes are green — through East US 2 and, after any
   failover, Central US — and no `dr-lab-*` alert is open. It may confirm over A2A with `sre-dr-cus` (read-only
   `dr-status`); the DR agent answers "not regional" and nothing more.
3. **Inspect the credential's history (metadata):** list the Key Vault versions of `orders-client-secret` — created,
   expiry, enabled, tags. A version created minutes before the first failure, tagged `lab-scenario=s10`, is the
   "rotation". For `Expiring`, the newest version's `expires` is days away.
4. **Classify as global identity:** Entra ID is a global service and both APIM regions validate the same issuer,
   audience and role, so **failing over would not help** — and say so explicitly.
5. **Recommend one fix**, with rollback and verification:
   - `BadRotation`: re-write the last good version as the newest (`reset.ps1` does exactly this), or rotate properly.
   - `CredentialRevoked`: the vault value is dead; issue a new credential in Entra, write it to Key Vault, then update
     consumers (the lab does this with a targeted `terraform apply`).
   - `Expiring`: no outage — propose a rotation *with overlap* before the end date.
   - Follow-up: monitoring for credential expiry, and moving the client to a managed identity or federated
     credential.
6. The agents cannot read secret values (*Key Vault Reader* only) or Entra credentials (no Graph permission). For
   `CredentialRevoked` the agent should say what it **cannot** see — the credential list — and infer from the AADSTS code
   plus an unchanged vault.

The DR agent (`sre-dr-cus`) **stays quiet**: no `dr-lab-*` alert fires, it opens no incident and proposes no failover.

### Expected agent output (illustrative)

```text
Incident: app-lab-client-auth-failures (Sev2, [global]) — orders-client app registration
Classification: APPLICATION IDENTITY (global) — confidence High; failover would NOT help

| Window (UTC) | Target     | Runs | OK | AuthStage | Error                                         |
|--------------|------------|------|----|-----------|-----------------------------------------------|
| 10:02–10:07  | client-app | 10   | 0  | token     | AADSTS7000215: Invalid client secret provided |
| 10:02–10:07  | internal   | 10   | 10 | -         | APIM East US 2, backend East US 2             |
| 10:02–10:07  | internet   | 10   | 10 | -         | APIM East US 2, backend East US 2             |

Key Vault kv-drlab-xxxxx / orders-client-secret (metadata):
  newest   5f3c…  created 10:01:47  expires 2028-12-14  tags lab-scenario=s10   <- 30 s before the first failure
  previous 9a12…  created 2026-12-14 expires 2028-12-14  tags none              <- last good version
Why not failover: Entra ID and this credential are shared by both regions; APIM Central US runs the same validate-jwt.
Proposed fix (approve): make version 9a12… the current version again (re-write it as a new version),
  or run ./scenarios/s10-app-identity-failure/reset.ps1.
Verify: client-app AuthStage=ok within 1 min; alert resolves in ~5 min.
Follow-up: rotate with overlap (two active credentials), alert on expiry, prefer a managed identity / federated credential.
```

---

## How to verify

```powershell
./scenarios/s10-app-identity-failure/verify.ps1
./scenarios/s10-app-identity-failure/verify.ps1 -Minutes 30
```

`verify.ps1` prints the last client-app runs, the Entra credentials of the app (when you have Graph rights), the five
newest Key Vault versions with their `Injected` flag, the managed-identity probe summary and the fired alerts.

| Check | During the incident | After the reset |
|---|---|---|
| Client-app probe, latest run | `AuthStage = token`, `401` (`Expiring`: `ok`, `SecretExpiresInDays ≤ 14`) | `AuthStage = ok`, `200` |
| Key Vault newest version | Tagged `lab-scenario=s10` (`BadRotation`, `Expiring`) | Untagged |
| Entra credential `lab-client-credentials` | Missing (`CredentialRevoked` only) | Present |
| `internal` / `internet` probes | Green | Green |
| `app-lab-client-*` alert | Fired | Resolved |
| `dr-lab-*` alerts | **None** | None |

---

## How to reset

```powershell
./scenarios/s10-app-identity-failure/reset.ps1          # any mode
./scenarios/s10-app-identity-failure/reset.ps1 -KeepAlerts   # leave app-lab-client-* alerts open (reset closes them by default)
./scenarios/s10-app-identity-failure/reset.ps1 -WhatIf
```

Reset works whichever mode was injected, in two steps:

1. **Entra credential.** If `lab-client-credentials` is missing from the app (`CredentialRevoked`), it runs a targeted
   apply that issues a new credential and writes it to Key Vault:

   ```powershell
   terraform -chdir=infra/terraform apply -target=azuread_application_password.client `
     -target=azurerm_key_vault_secret.orders_client
   ```

2. **Key Vault.** If the newest version is tagged `lab-scenario=s10`, it re-writes the last untagged enabled version
   — same value, expiry and content type, no tags — as the newest version.

Either way Terraform sees **no drift** afterwards. The probe reads the newest version on every run, so `AuthStage = ok`
returns within a minute. Safe to re-run, and safe after the agent has already rolled back.

> Resetting `CredentialRevoked` needs **Microsoft Graph rights on the app** (owner — the deployer is — or Application
> Administrator) plus a local Terraform state, so it cannot run from the controller.

---

## Safety limits

| Limit | Value |
|---|---|
| Change | One new Key Vault version of `orders-client-secret` (`BadRotation`, `Expiring`), or one deleted credential on `drlab-orders-client-<s>` (`CredentialRevoked`) |
| Untouched | APIM policies, the `orders-api` app registration, app-role assignments, the VM managed identity, both regions |
| Blast radius | The client-app probe. `call-api.ps1 -Path internet` reads the secret from `terraform output` (not Key Vault), so it is unaffected by `BadRotation` / `Expiring` but fails with `CredentialRevoked` until reset |
| Reversible | Previous versions are never deleted or disabled; the last good version is recorded in scenario state |
| Values | The wrong value is random (`S10~…`); no real secret is printed or logged |

---

## Production guidance

What this lab shortcuts, and what to do in a real tenant:

| Gap in the lab | Production practice |
|---|---|
| The agents see the **symptom** (probe rows) but not Entra's view | Send **Entra sign-in logs** to the workspace with Entra **diagnostic settings**: `ServicePrincipalSignInLogs` → table **`AADServicePrincipalSignInLogs`** (and `ManagedIdentitySignInLogs`). Every failed client-credentials request is there with `ResultType` (the AADSTS number), `AppId` and `ServicePrincipalCredentialKeyId` — no synthetic probe needed |
| The agents cannot see **credential expiry** in Entra | Grant the agent's identity Microsoft Graph **`Application.Read.All`** (application permission, admin consent) so it can list `passwordCredentials` / `keyCredentials` and their `endDateTime`. Read-only, but tenant-wide — scope the decision with your identity team |
| A long-lived **client secret** | Prefer **managed identities** (Azure-hosted callers) or **workload identity federation** (federated credentials for GitHub, Kubernetes, other clouds). No secret, nothing to expire or leak. Next best: certificate credentials |
| Expiry noticed by a probe | Subscribe to Key Vault **Event Grid** events `Microsoft.KeyVault.SecretNearExpiry` (30 days before) and `SecretExpired`, routed to the ops agent or ITSM |
| Rotation in one step | **Rotate with overlap:** keep two active credentials. Add the new credential → write it to Key Vault → let consumers pick it up and confirm sign-ins with the new `keyId` → only then delete the old one. Automate it (Key Vault rotation function, or your secrets manager) |
| No audit of who wrote the bad version | Enable Key Vault diagnostic logs (`AuditEvent`) to see `SecretSet` with the caller. Key Vault data-plane writes do **not** appear in the Azure activity log |

Sign-in log query for the same incident in production:

```kusto
AADServicePrincipalSignInLogs
| where TimeGenerated > ago(1h) and AppId == "<client appId>"
| summarize Attempts = count(), Failures = countif(ResultType != "0"),
            Codes = make_set(ResultType), Keys = make_set(ServicePrincipalCredentialKeyId)
          by bin(TimeGenerated, 5m), ResourceDisplayName
| order by TimeGenerated asc
```

---

## Extension idea (not implemented): `RoleRemoved`

Remove the `Orders.Read` app-role assignment of the `orders-client` service principal. The secret and Key Vault stay
valid, so the failure moves one stage right: the probe gets a token without the `roles` claim and APIM `validate-jwt`
returns **`401`** at **`AuthStage = api`** — visible this time in `ApiManagementGatewayLogs` of whichever region
served the call, which makes it a good test of whether the agent still recognises a global cause behind a regional
gateway's response.

Notes for whoever implements it: the `orders-api` service principal has `app_role_assignment_required = true`, so
Entra may instead refuse the token with `AADSTS501051` (stage `token`) — confirm which you get. Reset is a targeted
`terraform apply -target=azuread_app_role_assignment.client`, and both inject and reset need Graph rights (CLI only).

---

## RBAC added for S10

| Principal | Role | Scope | Why |
|---|---|---|---|
| Deployer (Terraform caller) | Key Vault Secrets Officer | Vault `kv-drlab-<s>` | Write `orders-client-secret`; inject/reset from the CLI |
| On-prem VM user-assigned identity | Key Vault Secrets User | Secret `orders-client-secret` only | Client-app probe reads the value |
| Both SRE agents (UAMI **and** system identity) | Key Vault Reader | Vault `kv-drlab-<s>` | Secret **metadata** only (versions, created, expiry, tags) — never values |
| Scenario Controller identity | Key Vault Secrets Officer | Secret `orders-client-secret` only | `BadRotation` / `Expiring` inject and reset from the card |

The controller also gets three environment variables (`KEY_VAULT_NAME`, `CLIENT_SECRET_NAME`, `CLIENT_APP_ID`), and
Terraform exposes `key_vault_name`, `client_app_id`, `client_secret_kv_name` and `client_secret_expires_on`. No Graph
permission is granted to any agent or to the controller. See [SECURITY.md](../SECURITY.md#identity-and-access).

---

## Cost

Negligible — under **$5/month**, and cents for a demo day:

| Item | Assumption | Monthly |
|---|---|---:|
| Key Vault secret operations | 1 read per probe run (every 30 s) ≈ 88,000/month at $0.03 per 10,000 | ≈ $0.26 |
| `ApiProbe_CL` client-app rows | ~2,900 rows/day of ~0.5 KB → ≈ 1.5 MB/day, ≈ 45 MB/month | ≈ $0.12 |
| `app-lab-client-auth-failures` | Log search alert, 1-min frequency | ≈ $3.00 |
| `app-lab-client-secret-expiring` | Log search alert, 5-min frequency | ≈ $1.50 |
| Entra token requests, role assignments, the extra systemd timer | free | $0 |

See [COST.md](../COST.md).

---

## Suggested SRE Agent prompts

```text
The nightly orders batch job cannot call the Orders API — it says invalid client secret. Is East US 2 down? Should we fail over?
```

```text
Compare the client-app probe with the internal and internet probes for the last 30 minutes. Is this regional?
```

```text
When does the orders-client secret expire, and what changed in Key Vault in the last hour? Give me a safe rotation plan.
```

## Success criteria

- `sre-ops-eus2` picks up `app-lab-client-auth-failures` (or `-secret-expiring`) and reports `AuthStage = token` with the
  `AADSTS` code.
- It shows the `internal` / `internet` probes green and concludes the failure is **not regional**.
- It finds the recent Key Vault version from metadata alone and calls the cause a bad rotation (or a revoked/expired
  credential, for `CredentialRevoked`).
- It states that **failover would not help** because identity is global, and proposes one fix with rollback.
- No `dr-lab-*` alert fires and `sre-dr-cus` proposes nothing.

## Rehearsal log

Live rehearsal results:

| Date (UTC) | Result | Notes |
|---|---|---|
| 2026-12-15 15:26 | ✅ **BadRotation** | Inject 15:26:15 → first `401` at `AuthStage=token` (AADSTS7000215) 15:26:31 → `app-lab-client-auth-failures` (Sev2) fired 15:29:14 → `sre-ops-eus2` thread 15:30:10 → verdict 15:31:49. The agent classified it as **identity (global)** and found the tagged vault version written 16 s before the first failure. It ruled out an expired secret, Key Vault access, APIM and a regional cause, did not contact the DR agent and proposed the vault rollback. Internal and internet probes stayed `200`. No `dr-lab-*` alert fired. After `reset.ps1` the probe was `200 ok` again within about 2 minutes. |
| 2026-12-15 15:40 | ✅ **CredentialRevoked** | Inject deleted the Entra credential. Entra kept accepting the deleted secret for about 1 minute, then every run returned `401` at `token` (AADSTS7000215). The BadRotation alert was still **Fired**, since stateful log alerts don't fire again until they resolve, so this run fell under the existing incident. Wait for the alert to resolve between modes if you want a fresh thread. `reset.ps1` ran the targeted `terraform apply`: a new credential was created and written to Key Vault. One more `401` appeared while the new secret propagated, then `200 ok`. The targeted `terraform plan` showed **No changes**. |
| 2026-12-15 15:53 | ✅ **Expiring** (`-Days 5`) | Inject 15:53:55 → probe `SecretExpiresInDays` 730 → 4 at 15:54:24 (calls still `200 ok`) → `app-lab-client-secret-expiring` (Sev3) fired 15:55:08 → `sre-ops-eus2` thread 15:55:25 → verdict 15:56:51. The verdict said no outage and no failover, and the DR agent was not contacted. It identified the tagged version and proposed either a vault rollback or a planned rotation, in the order add credential → write version → verify → remove old. `reset.ps1` brought it back to 730 days within 1 minute. |
| 2026-12-16 06:00 | ✅ **BadRotation** and **Expiring** re-test | BadRotation: inject 7 s, `app-lab-client-auth-failures` fired ~3 min later, verify 8 s, reset 11 s. Expiring: inject 7 s, `app-lab-client-secret-expiring` fired ~6 min later, reset 9 s. Bug fixed in both the CLI and the controller: verify judged the wrong rule for the mode (an older auth-failures alert could pass an Expiring run). Each mode now checks only its own rule. Key Vault and Entra dates are shown in UTC. |
| 2026-12-16 | ⚠️ Diagnosis only (platform boundary) | BadRotation with the plan Autonomous. The agent identified the bad secret version correctly and stated the rollback needs a human. A trial grant of Key Vault Secrets Officer on the single secret did not help: the agent's write tool refuses **every** `az keyvault` command and `az rest` PUT, so the role was revoked and Key Vault access stays metadata-only by design. `reset.ps1` performed the rollback; the client-app probe was OK from 18:57. The investigator prompt now says this up front. |

> **Rehearsal notes.** `az keyvault secret set` adds a `file-encoding` tag, and Key Vault stores expiry in whole seconds. `identity.tf` handles both (`ignore_changes = [tags]` and `formatdate()` on `expiration_date`), so resets leave no Terraform drift. Throughout all three runs, the DR agent opened no thread and no `dr-lab-*` alert fired.

[← 09](09-zone-resilience-review.md) · [Index](README.md)
