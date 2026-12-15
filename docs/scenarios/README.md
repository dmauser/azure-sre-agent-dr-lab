# Scenario catalogue

Five regional-failure scenarios for the Contoso Orders API. Each one injects a realistic fault (or event) with a
PowerShell script, produces real telemetry and — except S04 — a real Azure Monitor alert or trigger, and has
ready-to-paste prompts for the Azure SRE Agents. Scenarios S01–S04 can be combined; S05 includes S01 and S02.

| # | Scenario | Category | What breaks | Primary signal | Severity | Handled by | Failover? |
|---|---|---|---|---|---|---|---|
| 01 | [APIM region outage](01-apim-region-outage.md) | Availability | Primary APIM unreachable (Chaos Studio NSG deny) | `dr-lab-api-unreachable-internal`, `dr-lab-internet-origin-degraded` | Sev1 | `sre-dr-cus` → `regional-failover` | Internet automatic; internal after approval |
| 02 | [Service Health event](02-service-health-advisory.md) | Risk | Nothing yet — simulated Service Health incident for East US 2 | `dr-lab-service-health-eastus2` | Sev1 | `sre-dr-cus` → `regional-failover` | **No** — prepare only |
| 03 | [Major incident P1](03-major-incident-p1.md) | Process | ITSM declares a P1 (simulated ServiceNow webhook) | HTTP trigger `major-incident-p1` | P1 | `sre-dr-cus` (HTTP trigger) | Only if evidence supports it |
| 04 | [DR configuration drift](04-dr-config-drift.md) | Readiness | DR `APP_VERSION` stale | Daily task `dr-readiness-daily` | — | `sre-dr-cus` → `dr-readiness` | No — fix drift |
| 05 | [Full regional failure](05-full-region-failure.md) | Disaster | Peering cut, Front Door blocked, APIM down, Service Health incident, ops agent "gone" | All of the above | Sev1 | `sre-dr-cus` alone | Yes (full runbook) |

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
| `./scripts/reset-lab.ps1` | All scenario resets + failback + baseline enforcement |
| `./scripts/validate.ps1` | End-to-end health check of the lab |
| Workbook **DR Lab — Regional Failover** (`terraform -chdir=infra/terraform output -raw workbook_url`) | Where to watch in the portal: who serves each path now, serving region over time, failover timeline with RTO, alerts, Chaos executions and DNS / Front Door changes ([WORKBOOK.md](../WORKBOOK.md)) |

## Page structure

Every scenario page has the same sections: the story, architecture involved (diagram), how to activate, expected
symptoms, expected alerts and timing, investigation clues (KQL / `az`), expected classification, expected agent
behaviour and remediation, how to verify, how to reset, safety limits, suggested SRE Agent prompts and success
criteria.

## Rules that apply to every scenario

- The agents run in **Review** mode: every write (scale, DNS update, Front Door origin toggle, APIM SKU) is proposed and
  waits for approval. Without `./scripts/enable-sre-remediation.ps1` the agents cannot execute writes — run
  `./scripts/failover.ps1` instead and narrate "this is the step the agent proposed".
- The agents never remove the fault (NSG rules, peerings, simulated rows): they **fail over around** it.
- `reset.ps1` removes the fault only. After a failover, run `./scripts/failback.ps1` (or ask the agent for failback)
  — it swaps DNS back, re-enables Front Door origin `agw-eus2` and scales the DR app back to 0.
- Front Door returns traffic to a recovered origin only after the **10-minute restore delay**.

Scenario scripts live under [`scenarios/`](../../scenarios/).
