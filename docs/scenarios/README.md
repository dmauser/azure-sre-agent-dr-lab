# Scenario catalogue

Ten scenarios for the Contoso Orders API: five **regional** (S01–S05, the DR agent's), four **in-region**
(S06–S09, the ops agent's) and one **global** (S10, the ops agent's). Each one injects a realistic fault (or event)
with a PowerShell script, produces real telemetry and — except S04 and S09 — a real Azure Monitor alert or trigger,
and has ready-to-paste prompts for the Azure SRE Agents. Scenarios S01–S04 can be combined; S05 includes S01 and S02.
The Scenario Controller ([CONTROLLER.md](../CONTROLLER.md)) exposes all of them as cards.

The scenarios teach the same decision boundary from every side: a region that is **unreachable** belongs to
`sre-dr-cus` (fail over around it); a region that is **up but misbehaving** belongs to `sre-ops-eus2` (fix it in
place); a **shared global dependency** that breaks — here, application identity in Microsoft Entra ID — also belongs
to `sre-ops-eus2`, and failing over would not help at all. See
[ARCHITECTURE.md → In-region vs regional incidents](../ARCHITECTURE.md#in-region-vs-regional-incidents).

### Regional scenarios (S01–S05)

| # | Scenario | Category | What breaks | Primary signal | Severity | Handled by | Failover? |
|---|---|---|---|---|---|---|---|
| 01 | [APIM region outage](01-apim-region-outage.md) | Availability | Primary APIM unreachable (Chaos Studio NSG deny) | `dr-lab-api-unreachable-internal`, `dr-lab-internet-origin-degraded` | Sev1 | `sre-dr-cus` → `regional-failover` | Internet automatic; internal after approval |
| 02 | [Service Health event](02-service-health-advisory.md) | Risk | Nothing yet — simulated Service Health incident for East US 2 | `dr-lab-service-health-eastus2` | Sev1 | `sre-dr-cus` → `regional-failover` | **No** — prepare only |
| 03 | [Major incident P1](03-major-incident-p1.md) | Process | ITSM declares a P1 (simulated ServiceNow webhook) | HTTP trigger `major-incident-p1` | P1 | `sre-dr-cus` (HTTP trigger) | Only if evidence supports it |
| 04 | [DR configuration drift](04-dr-config-drift.md) | Readiness | DR `APP_VERSION` stale | Daily task `dr-readiness-daily` | — | `sre-dr-cus` → `dr-readiness` | No — fix drift |
| 05 | [Full regional failure](05-full-region-failure.md) | Disaster | Peering cut, Front Door blocked, APIM down, Service Health incident, ops agent "gone" | All of the above | Sev1 | `sre-dr-cus` alone | Yes (full runbook) |

### In-region scenarios (S06–S09)

| # | Scenario | Category | What breaks | Primary signal | Severity | Handled by | Failover? |
|---|---|---|---|---|---|---|---|
| 06 | [Bad release](06-bad-release.md) | Application | New revision `APP_VERSION=1.4.0` with `FAULT_ERROR_RATE=0.4`: ~40 % HTTP 500 on `getOrder` | `app-lab-orders-5xx-eus2` | Sev2 | `sre-ops-eus2` → `app-incident-investigator` | **No** — roll back in place |
| 07 | [Latency degradation](07-latency-degradation.md) | Performance | `FAULT_LATENCY_MS=2000`: every call ~2 s, still 200 | `app-lab-orders-latency-eus2` | Sev3 | `sre-ops-eus2` → `app-incident-investigator` | **No** — fix in place (escalation variant hands off to DR) |
| 08 | [APIM throttling](08-apim-throttling.md) | Config drift | Out-of-band `rate-limit-by-key` 5/60 s on `getOrder` (primary APIM only) | `app-lab-orders-throttled-eus2` | Sev3 | `sre-ops-eus2` → `app-incident-investigator` | **No** — remove the drifted policy |
| 09 | [Zone resilience review](09-zone-resilience-review.md) | Resilience review | Nothing — the ops agent reviews single-zone exposure | Chat prompt (`inject.ps1 -Send`) | — | `sre-ops-eus2` (chat) | **No** — report only |

S06–S08 start a small load generator on the probe VM (`lab-load`, ~2 calls/s for 30 min) so the `app-lab-*` alerts
have real consumer traffic; Front Door, App Gateway and the deep health probe only test `/healthz`, so they stay
healthy and the `dr-lab-*` alerts stay quiet.

### Global scenario (S10)

| # | Scenario | Category | What breaks | Primary signal | Severity | Handled by | Failover? |
|---|---|---|---|---|---|---|---|
| 10 | [App registration failure](10-app-identity-failure.md) | Identity (global) | The `orders-client` app registration cannot get tokens: wrong secret written to Key Vault (`BadRotation`), credential deleted in Entra (`CredentialRevoked`), or secret about to expire (`Expiring`) | `app-lab-client-auth-failures` · `app-lab-client-secret-expiring` | Sev2 · Sev3 | `sre-ops-eus2` → `app-incident-investigator` | **No** — identity is global; roll back or rotate the credential |

S10 needs no load generator: a dedicated **client-app probe** on the probe VM (`client-probe.timer`, every 30 s) reads
the secret from Key Vault, mints a **fresh** client-credentials token from Entra on every run and calls the API, writing
`Target = client-app` rows with `AuthStage` and `SecretExpiresInDays` to `ApiProbe_CL`. The managed-identity probes
(`internal`, `internet`) stay green, so no `dr-lab-*` alert fires.

## How the scenarios are built

```mermaid
flowchart LR
  subgraph Inject
    S1[S01 Chaos NSG deny<br/>primary APIM subnet]
    S2[S02 SimulatedServiceHealth_CL row]
    S3[S03 POST HTTP trigger]
    S4[S04 DR APP_VERSION=0.9.0-stale]
    S5[S05 S01+S02 + peering off<br/>+ s05-deny-frontdoor]
  end
  subgraph Signals
    P[ApiProbe_CL<br/>probe VM every 30 s]
    SH[SimulatedServiceHealth_CL]
    AFD[Front Door origin health<br/>/health/deep]
    T[HTTP trigger thread]
    RT[Daily readiness task]
  end
  subgraph Alerts["Azure Monitor alerts dr-lab-*"]
    A1[api-unreachable-internal Sev1]
    A2[api-unreachable-internet Sev2]
    A3[service-health-eastus2 Sev1]
    A4[internet-origin-degraded Sev2]
  end
  S1 --> P & AFD
  S5 --> P & AFD & SH
  S2 --> SH
  S3 --> T
  S4 --> RT
  P --> A1 & A2
  SH --> A3
  AFD --> A4
  A1 & A2 & A3 & A4 --> DR[sre-dr-cus<br/>response plan dr-lab-regional<br/>→ regional-failover]
  T --> DR
  RT --> DR
```

The in-region scenarios use a separate signal chain — APIM gateway logs instead of probes, and `app-lab-*` instead of
`dr-lab-*`:

```mermaid
flowchart LR
  subgraph Inject
    S6[S06 APP_VERSION=1.4.0<br/>FAULT_ERROR_RATE=0.4]
    S7[S07 FAULT_LATENCY_MS=2000]
    S8[S08 getOrder rate-limit-by-key<br/>5 / 60 s per IP]
    LD[lab-load on probe VM<br/>~2 calls/s]
    S9[S09 chat prompt only]
  end
  subgraph Signals
    GL[ApiManagementGatewayLogs<br/>per APIM, per operation]
  end
  subgraph Alerts["Azure Monitor alerts app-lab-*"]
    B1[orders-5xx Sev2]
    B2[orders-latency Sev3]
    B3[orders-throttled Sev3]
  end
  S6 & S7 & S8 --> LD --> GL
  GL --> B1 & B2 & B3
  B1 & B2 & B3 --> OPS[sre-ops-eus2<br/>response plan app-lab-inregion<br/>→ app-incident-investigator]
  S9 --> OPS
  OPS -.A2A read-only: regional?.-> DRA[sre-dr-cus]
```

The global scenario has its own probe and its own two alerts; they match the same `app-lab-inregion` response plan
(title contains `app-lab-`), so the ops agent investigates them too:

```mermaid
flowchart LR
  S10[S10 BadRotation / Expiring<br/>/ CredentialRevoked] --> KV[Key Vault secret<br/>orders-client-secret]
  S10 -.CredentialRevoked.-> ENTRA[Entra app registration<br/>orders-client]
  KV --> CP[client-probe.timer on probe VM<br/>fresh token every 30 s]
  ENTRA --> CP
  CP --> AP[ApiProbe_CL<br/>Target = client-app<br/>AuthStage · SecretExpiresInDays]
  AP --> C1[app-lab-client-auth-failures Sev2]
  AP --> C2[app-lab-client-secret-expiring Sev3]
  C1 & C2 --> OPS2[sre-ops-eus2<br/>→ app-incident-investigator<br/>verdict: global identity, no failover]
```

## Common commands

Every scenario folder has the same three scripts (PowerShell 7.2+, run from the repo root, `az login` first):

```powershell
./scenarios/s0X-<name>/inject.ps1     # apply the fault (most support -WhatIf)
./scenarios/s0X-<name>/verify.ps1     # show the evidence: probe results, alerts, DNS, Front Door, versions
./scenarios/s0X-<name>/reset.ps1      # remove the fault (does NOT fail back)
```

Useful helpers:

| Command | Purpose |
|---|---|
| `./scripts/watch-lab.ps1 [-Probes]` | Live monitor (keep it on screen): one line per call through Front Door with `x-apim-region` / `x-backend-region`, plus DNS target, Front Door origin states and DR min replicas; green = East US 2, yellow = Central US, red = error |
| `./scripts/failover.ps1` / `./scripts/failback.ps1` | Break-glass runbook (same steps the DR agent proposes), `-WhatIf` supported |
| `./scripts/reset-lab.ps1` | All scenario resets + failback + baseline enforcement (no `FAULT_*` variables, load generator stopped). Includes S10 (Key Vault rollback / credential re-issue) |
| `./scripts/validate.ps1` | End-to-end health check of the lab |
| Workbook **DR Lab — Regional Failover** (`terraform -chdir=infra/terraform output -raw workbook_url`) | Where to watch in the portal: who serves each path now, serving region over time, failover timeline with RTO, alerts, Chaos executions and DNS / Front Door changes ([WORKBOOK.md](../WORKBOOK.md)) |

## Page structure

Every scenario page has the same sections: the story, architecture involved (diagram), how to activate, expected
symptoms, expected alerts and timing, investigation clues (KQL / `az`), expected classification, expected agent
behaviour and remediation, how to verify, how to reset, safety limits, suggested SRE Agent prompts and success
criteria. In-region pages (06–09) add a **Why this is not a failover** section that walks through the decision boundary;
the global page (10) replaces it with **Why identity is global and failover cannot help**, and adds an AADSTS code
reference, production guidance and a rehearsal log.

## Rules that apply to every scenario

- The agents run in **Review** mode: every write (scale, DNS update, Front Door origin toggle, APIM SKU) is proposed and
  waits for approval. Without `./scripts/enable-sre-remediation.ps1` the agents cannot execute writes — run
  `./scripts/failover.ps1` instead and narrate "this is the step the agent proposed".
- In the regional scenarios the agents never remove the fault (NSG rules, peerings, simulated rows): they **fail over
  around** it. In the in-region scenarios the fault *is* the fix target — the ops agent proposes the rollback or policy
  removal in place, and never proposes a failover.
- S06–S08 `reset.ps1` stop the load generator unless `-KeepLoad`; all in-region resets are safe to run after the agent
  has already fixed the problem.
- S10 does the same for identity: the agent proposes a Key Vault secret rollback or a proper rotation, never a
  failover. `CredentialRevoked` is CLI-only and its reset needs Microsoft Graph rights on the app registration
  (it re-creates the credential with `terraform apply -target`).
- `reset.ps1` removes the fault only. After a failover, run `./scripts/failback.ps1` (or ask the agent for failback)
  — it swaps DNS back, re-enables Front Door origin `agw-eus2` and scales the DR app back to 0.
- Front Door returns traffic to a recovered origin only after the **10-minute restore delay**.

Scenario scripts live under [`scenarios/`](../../scenarios/).
