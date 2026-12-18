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
| 04 | [DR configuration drift](04-dr-config-drift.md) | Readiness | DR `APP_VERSION` stale | On-demand readiness check (daily task opt-in) | — | `sre-dr-cus` → `dr-readiness` | No — fix drift |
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

<details open>
<summary><b>Diagram: How the scenarios are built</b> (click to collapse/expand)</summary>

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
    RT[Readiness check<br/>on demand / opt-in daily]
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

</details>

The in-region scenarios use a separate signal chain — APIM gateway logs instead of probes, and `app-lab-*` instead of
`dr-lab-*`:

<details open>
<summary><b>Diagram: How the scenarios are built</b> (click to collapse/expand)</summary>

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
  B1 & B2 & B3 -- "-eus2" --> OPS[sre-ops-eus2<br/>response plans app-lab-orders-*-eus2<br/>→ app-incident-investigator]
  B1 & B2 & B3 -- "-cus (after a failover)" --> DRI[sre-dr-cus<br/>response plans app-lab-orders-*-cus<br/>→ app-incident-investigator-cus]
  S9 --> OPS
  OPS -.A2A read-only: regional?.-> DRA[sre-dr-cus · dr-status]
  DRI -.A2A read-only: East US 2 context?.-> OPSS[sre-ops-eus2 · ops-status]
```

</details>

In-region ownership is **region-local**: the `-eus2` alerts go to the ops agent, the same alerts in Central US
(`-cus`) to the DR agent's `app-incident-investigator-cus`. S06–S08 inject into the primary and `lab-load` goes
through the active region, so exercising the Central US path needs a failover first (Central US is pilot light at
`minReplicas` 0 otherwise).

The global scenario has its own probe and its own two alerts; they match the ops agent's `app-lab-client` response
plan (title contains `app-lab-client-`), so the ops agent investigates them in both regions:

<details open>
<summary><b>Diagram: How the scenarios are built</b> (click to collapse/expand)</summary>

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

</details>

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

- The agents run in **Review** mode: every write (scale, DNS update, APIM SKU) is proposed and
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
  — it swaps DNS back and scales the DR app back to 0 (and re-enables Front Door origin `agw-eus2` if it was pinned).
- Front Door fails over **and** fails back by itself on health probes (≈ 1 min each way); the runbook never touches it.

## Re-running a scenario (alert re-arm)

Every alert in the lab is a **stateful** Azure Monitor alert (`autoMitigate = true`). Once it fires it stays
*Fired* until the condition has been clean for **three consecutive evaluations**, and while it is Fired the rule
**does not raise a new alert** — so a second inject in that window produces telemetry but **no new incident** for the
SRE Agent. Closing the alert (alert *state*) does not re-arm the rule; only the monitor *condition* returning to
*Resolved* does.

The scripts make this visible instead of silent:

| Where | What it does |
|---|---|
| `inject.ps1` (S01, S02, S06, S07, S08, S10) and the controller's **Inject** | Re-arm check before the fault: `OK Alert rule … is armed` or `!! … is still Fired (raised N min ago) … will NOT raise a new alert`. The fault is applied either way |
| `verify.ps1` (S06–S08, S10) and the controller's **Verify** | Classifies each alert as **current** (fired after this inject) or **stale** (fired before it). Only a current alert counts as a pass. The gateway-log window starts at the inject time (minimum 3 min), so a previous run's errors do not mask the current one |
| `reset.ps1` (S06–S08, S10), the controller's **Reset** and `scripts/reset-lab.ps1` | Close the scenario's alerts (alert state → *Closed*) so the incident list is clean. `-KeepAlerts` skips this. S01/S02 resets leave `dr-lab-*` alerts open on purpose so the DR agent can propose failback; `reset-lab.ps1` closes them at the end |

The Azure Monitor alert list is eventually consistent: a just-closed alert can still show *Acknowledged* for about a
minute. The alert history (portal → alert → *History*) is authoritative.

Re-run guidance: run `reset.ps1`, then wait until the scenario's alert shows **Resolved** (≈ 20–30 min for the 5-minute
`app-lab-*` rules, ≈ 5–10 min for `dr-lab-api-unreachable-*`) before the next inject. To demo two scenarios
back to back, use different ones — each scenario has its own rule.

## Measured timings

Rehearsal on 2026-12-16 (CLI scripts; the controller runs the same steps in parallel and matches within seconds).
"Alert" is the time from inject until the alert fired in Azure Monitor.

| Scenario | Inject | Alert | Verify | Reset | Notes |
|---|---|---|---|---|---|
| S01 APIM region outage | 4 s | ~4 min | 15 s | 8 s | Front Door POPs converge on Central US 5–8 min after inject; verify shows the origin per edge POP |
| S02 Service Health | 2 s | ~1 min | — | 3 s | Reset finds the TrackingId in Log Analytics, so it also works without local state |
| S04 DR drift | 25 s | — (readiness check) | — | 23 s | |
| S05 Full region failure | 47 s | ~1 / 4 / 8 min | 84 s | 46 s | Service health, internal unreachable and internet origin degraded fire in that order; verify waits on three timed-out internal calls |
| S06 Bad release | 78 s | ~4.7 min | — | 87 s | Revision rollout and load start run in parallel |
| S07 Latency | ~100 s | ~4.5 min | — | 75 s | |
| S08 Throttling | 61 s | ~4 min | — | 41 s | |
| S09 Zone review | — | — (chat) | ~20 s | — | |
| S10 BadRotation | 7 s | ~3 min | 8 s | 11 s | |
| S10 Expiring | 7 s | ~6 min | — | 9 s | Verify judges `app-lab-client-secret-expiring` only |
| `scripts/reset-lab.ps1` | — | — | — | 185 s | All resets, failback and baseline checks; closes every open lab alert |

Scenario scripts live under [`scenarios/`](../../scenarios/).
