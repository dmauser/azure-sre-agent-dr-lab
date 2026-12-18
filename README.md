# Azure SRE Agent: API Management Regional Failover Lab

A hands-on lab showing how **Azure SRE Agent** detects a regional outage, decides whether it is really regional, and
leads the failover of an internal **API Management** workload from **East US 2** to **Central US**. The fictional
company Contoso has two kinds of API consumers:

- **Internal (on-premises)** clients that resolve `api.contoso.internal` through private DNS. When the primary region
  fails, *someone* has to swap DNS. That someone is the DR agent, with a human approving each step.
- **Internet** clients that come in through **Azure Front Door** → **Application Gateway** → internal APIM. Front Door
  fails over and fails back automatically on health probes. The agent verifies it and reports; it does not touch it.

Everything is deployed with Terraform and PowerShell 7. It ships ten scenarios — five regional failures (Chaos
Studio, simulated Service Health, an ITSM major-incident webhook, DR drift, full region loss), four in-region
incidents the ops agent fixes in place without failing over (bad release, latency, APIM throttling drift, zone
resilience review) and one global identity failure that no failover can fix (a broken app-registration credential) —
and two pre-configured SRE agents.
An **Azure Monitor workbook** ([docs/WORKBOOK.md](docs/WORKBOOK.md)) shows in the portal who is serving traffic, the
failover timeline with the measured RTO, regional component health, alerts and control-plane changes.
The **Scenario Controller** ([docs/CONTROLLER.md](docs/CONTROLLER.md)) is a web console hosted in Central US,
behind Entra sign-in. It shows a live animated architecture diagram, which runbook step the agents have reached and
who made each change. It also has internet and on-prem client views, and lets you inject and reset the scenarios
without a terminal.

> Generic sample. Contoso is fictional. This is not a production reference architecture: see
> [Lab shortcuts vs production](docs/SECURITY.md#lab-shortcuts-vs-production).

## Contents

- [Purpose](#purpose)
- [Architecture](#architecture)
- [What failover means in this lab](#what-failover-means-in-this-lab)
- [Prerequisites](#prerequisites)
- [Quick start](#quick-start)
- [Deploying it with GitHub Copilot](#deploying-it-with-github-copilot)
- [Azure resources](#azure-resources)
- [The Orders API](#the-orders-api)
- [The scenarios](#the-scenarios)
- [Azure SRE Agent setup](#azure-sre-agent-setup)
- [Running a demo](#running-a-demo)
- [Resetting, failing back and destroying](#resetting-failing-back-and-destroying)
- [Pausing the lab](#pausing-the-lab)
- [Cost](#cost)
- [Security and lab shortcuts vs production](#security-and-lab-shortcuts-vs-production)
- [Troubleshooting](#troubleshooting)
- [Repository layout](#repository-layout)
- [Documentation](#documentation)
- [Known limitations](#known-limitations)
- [Extending the lab](#extending-the-lab)
- [FAQ](#faq)
- [References](#references)
- [Disclaimer](#disclaimer)

---

## Purpose

Regional DR for an **internal** APIM is harder than it looks. Front Door and Traffic Manager handle internet clients,
but on-premises consumers depend on private DNS, private connectivity and a standby that may have drifted. The hard
part is usually not the failover commands. It is the decision:

1. **Is it regional?** One probe failing is not a regional event. You need ≥ 2 independent signals.
2. **Is DR ready?** Same version, valid certificate, low DNS TTL, healthy standby gateway.
3. **Who runs the failover when the primary region is gone,** including your tooling in that region?

The lab demonstrates the answer: an **ops agent** (`sre-ops-eus2`) for day-to-day app incidents, and a **DR agent**
(`sre-dr-cus`) *hosted in the DR region*. The DR agent runs the readiness checks, the regional triage and the
human-approved failover runbook, and talks to the ops agent over A2A when it is available.

---

## Architecture

![Architecture](docs/images/architecture.svg)

<details open>
<summary><b>Diagram: Architecture</b> (click to collapse/expand)</summary>

```mermaid
flowchart TB
  subgraph Entra["Microsoft Entra ID"]
    APP[App reg drlab-orders-api<br/>JWT audience]
    CLI[App reg drlab-orders-client<br/>client credentials]
  end

  subgraph OnPrem["rg-drlab-onprem · West US 3 · 10.0.0.0/16 (simulated datacenter)"]
    VM[Probe VM B2s<br/>MI probe curl every 30 s<br/>+ client-app probe: Key Vault secret → fresh Entra token<br/>→ Logs Ingestion API]
  end

  subgraph Global["rg-drlab-global"]
    PDNS[(Private DNS<br/>api.contoso.internal TTL 30)]
    AFD[Azure Front Door Standard<br/>origins agw-eus2 p1 · agw-cus p2<br/>probe /health/deep]
    LAW[(Log Analytics<br/>ApiProbe_CL · SimulatedServiceHealth_CL<br/>diagnostics APIM/AGW/AFD/ACA)]
    AL[Alerts dr-lab-* · app-lab-*]
  end

  subgraph Primary["rg-drlab-primary-eus2 · East US 2 · 10.10.0.0/16"]
    RES1[DNS resolver inbound]
    AGW1[App Gateway Standard_v2]
    APIM1[APIM Developer · internal VNet]
    ACA1[Container Apps · orders-api]
    OPS[SRE Agent sre-ops-eus2]
    CH[Chaos Studio experiment]
  end

  subgraph DR["rg-drlab-dr-cus · Central US · 10.20.0.0/16"]
    RES2[DNS resolver inbound]
    AGW2[App Gateway Standard_v2]
    APIM2[APIM Developer · internal VNet]
    ACA2[Container Apps · orders-api<br/>warm standby]
    DRA[SRE Agent sre-dr-cus<br/>snet-sre-agent 10.20.5.0/27]
  end

  INET((Internet client)) --> AFD
  AFD -->|HTTP + X-Azure-FDID| AGW1 --> APIM1 --> ACA1
  AFD -.failover.-> AGW2 --> APIM2 --> ACA2
  VM -->|peering| RES1 & RES2
  RES1 & RES2 --> PDNS
  VM -->|api.contoso.internal → active APIM IP| APIM1
  VM -.after DNS swap.-> APIM2
  CLI -.token.-> APP
  VM -.client-app probe: client credentials.-> CLI
  APIM1 & APIM2 -.validate-jwt.-> APP
  VM --> LAW
  AFD & APIM1 & APIM2 & AGW1 & AGW2 --> LAW
  LAW --> AL --> DRA
  AL -->|app-lab-*| OPS
  DRA <-->|A2A| OPS
  CH -.NSG fault.-> APIM1
  DRA -->|approved runbook| PDNS & ACA2 & AFD
```

</details>

More diagrams (internet and internal request flows, failover/failback, the agent topology) are in
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md). Rendered versions:
[internet flow](docs/images/internet-flow.svg) · [failover sequence](docs/images/failover-sequence.svg) ·
[SRE agent topology](docs/images/sre-agent-topology.svg).

### Request flows

<details open>
<summary><b>Sequence diagram: Request flows</b> (click to collapse/expand)</summary>

```mermaid
sequenceDiagram
  participant OC as On-prem client (VM)
  participant R as DNS resolver (eus2/cus)
  participant Z as Private DNS zone
  participant A as APIM (active region)
  participant B as orders-api (same region)
  OC->>R: api.contoso.internal?
  R->>Z: lookup
  Z-->>OC: 10.10.1.x (primary) — or DR IP after failover
  OC->>A: GET /orders-api/orders + Bearer JWT
  A->>A: validate-jwt (Entra)
  A->>B: forward
  B-->>OC: 200 + x-apim-region / x-backend-region
```

</details>

<details open>
<summary><b>Sequence diagram: Request flows</b> (click to collapse/expand)</summary>

```mermaid
sequenceDiagram
  participant IC as Internet client
  participant F as Front Door
  participant G as App Gateway (eus2 → cus)
  participant A as Internal APIM
  participant B as orders-api
  IC->>F: https://<endpoint>.azurefd.net/orders-api/orders
  F->>F: pick healthy origin (priority, /health/deep)
  F->>G: HTTP + X-Azure-FDID
  G->>A: HTTPS (internal CA, host api.contoso.internal)
  A->>A: check X-Azure-FDID → validate-jwt
  A->>B: forward
  B-->>IC: 200
```

</details>

### Failover and failback at a glance

<details open>
<summary><b>Diagram: Failover and failback at a glance</b> (click to collapse/expand)</summary>

```mermaid
flowchart LR
  D[Detect<br/>≥ 2 signals] --> C{Regional?}
  C -- no --> APPT[App triage<br/>ops agent]
  C -- yes --> RDY{DR ready?}
  RDY -- blocker --> FIX[Fix / accept drift]
  FIX --> RDY
  RDY -- yes --> W[1 · Scale DR app ≥ 1]
  W --> S[2 · Smoke test DR via --resolve]
  S --> DNS[3 · A record api → DR IP]
  DNS --> V[Verify 3 min · report]
  V --> H{Primary healthy 15 min?}
  H -- yes, approved --> FB[Failback: DNS → primary,<br/>DR → 0]
```

</details>

The Scenario Controller's manual failover button (fallback only) enforces the same gates in code - drift, ready
replica, authenticated IP-pinned smoke test, conditional DNS update and verified client recovery - and reports
`BLOCKED`, `RECOVERED` or `DEGRADED` ([docs/CONTROLLER.md](docs/CONTROLLER.md#manual-failover-readiness-gates)).

---

## What failover means in this lab

| Path | Mechanism | Automatic? | What the DR agent does |
|---|---|---|---|
| Internet | Front Door origin priority + deep health probe `/health/deep` (APIM → backend `/healthz`) | **Yes**, both ways (≈ 1 min observed) | Verifies it (read-only); Front Door fails over and fails back on its own health probes |
| Internal | Private DNS A record `api.contoso.internal` (TTL 30) → DR APIM private IP | **No** | Proposes scale-up → smoke test → DNS swap, with one approval per step |
| APIM itself | Two standalone Developer instances (config deployed to both) | n/a | Optional "promotion" step is documentation only; production uses Premium multi-region |

---

## Prerequisites

| Requirement | Notes |
|---|---|
| Azure subscription | **Owner** (or Contributor + User Access Administrator) |
| Entra ID | Permission to **create app registrations** (Terraform creates two) |
| Azure SRE Agent | Available in your tenant for East US 2 and Central US |
| PowerShell 7.2+, Azure CLI 2.60+, Terraform 1.9+ | Windows, macOS or Linux |
| Time | 60–100 min deployment (APIM ×2 dominates) |

Resources are tagged `CostControl=Ignore` and `SecurityControl=Ignore` so lab-wide automation does not stop or
"fix" them in the middle of a demo. See [docs/DEPLOYMENT.md](docs/DEPLOYMENT.md).

---

## Quick start

```powershell
git clone <this repo> ; cd az-sre-regional-failover
az login
./scripts/deploy.ps1 -SubscriptionId <sub-id>          # Terraform + SRE Agent configuration (60–100 min)
./scripts/validate.ps1                                  # both paths, DNS, probe, alerts, agents
./scripts/call-api.ps1 -Path both -Count 5              # see x-apim-region / x-backend-region
terraform -chdir=infra/terraform output -raw controller_url   # Scenario Controller (Entra sign-in)
```

Useful `deploy.ps1` switches: `-Prefix drlab`, `-SreAgentMode ReadOnly|Review|Autonomous` (default Review),
`-SkipSreAgents`, `-SkipChaos`, `-SkipInternet` (no Front Door / App Gateways, saves ≈ $399/mo),
`-SkipSreAgentConfig`, `-SkipController` (no Scenario Controller web console, saves ≈ $45/mo), `-AutoApprove`.

The configure script also creates the agent-to-agent (A2A) connections in both directions through the SRE Agent data
plane API. Then complete the **portal-only** steps printed at the end (VNet integration of `sre-dr-cus`,
monthly AAU limit, Teams). Re-run the agent configuration any time:

```powershell
./scripts/configure-sre-agent.ps1                       # -Agent ops|dr|both, -SkipIfMissing
```

> Always pass `-SubscriptionId` explicitly: the script has a built-in default that is not your subscription.

---

## Deploying it with GitHub Copilot

If you would rather have an agent drive the deployment, paste this prompt into Copilot Chat (agent mode), the
GitHub Copilot coding agent or Copilot CLI. It asks you for anything it cannot know and stops instead of guessing.

```text
Deploy the Azure SRE Agent APIM regional failover lab from this repository.

1. Check prerequisites and tell me what is missing instead of installing silently: PowerShell 7.2+,
   Azure CLI 2.60+ logged in with `az login`, Terraform 1.9+, git.

2. Ask me for these and do not guess:
   - the Azure subscription ID (I need Owner, or Contributor + User Access Administrator, and the
     right to create Entra app registrations);
   - the resource prefix (default drlab);
   - the SRE Agent mode: ReadOnly, Review (default) or Autonomous. The agents are chargeable
     (about US$584/month for both, billed until deleted);
   - whether to skip the internet path (-SkipInternet) to save cost.

3. Before deploying, confirm that the Microsoft.App/agents resource type is offered in eastus2 and centralus:
   az provider show -n Microsoft.App --subscription <id> --query "resourceTypes[?resourceType=='agents'].locations[]"

4. Run ./scripts/deploy.ps1 -SubscriptionId <id> [-Prefix <p>] [-SreAgentMode <mode>].
   It takes 60-100 minutes because of the two APIM instances. Do not cancel it. If it fails, read
   docs/TROUBLESHOOTING.md, fix the cause and re-run; Terraform is idempotent.

5. Run ./scripts/validate.ps1 and show me the PASS/FAIL table. Then run
   ./scripts/call-api.ps1 -Path both -Count 3 and show the x-apim-region / x-backend-region values.

6. List the portal-only steps the configure script printed (VNet integration, AAU limit) with
   their values, and confirm it reported both A2A connection checks as OK. Do not try to automate the portal steps.

7. Do not inject any scenario, fail over or destroy anything unless I ask.
```

---

## Azure resources

| Resource group | Region | Contents |
|---|---|---|
| `rg-drlab-global` | Central US | Private DNS zone `contoso.internal`, Front Door Standard, Log Analytics + DCE/DCR, Application Insights, alerts, Azure Monitor workbook *DR Lab — Regional Failover*, Key Vault (internal CA + APIM cert, `orders-client` client secret read by the client-app probe) |
| `rg-drlab-primary-eus2` | East US 2 | VNet 10.10.0.0/16, APIM Developer (internal), Container Apps env + `orders-api`, App Gateway Standard_v2, DNS resolver, NSGs, Chaos Studio experiment, **SRE Agent `sre-ops-eus2`** |
| `rg-drlab-dr-cus` | Central US | VNet 10.20.0.0/16, APIM Developer (internal), Container Apps env + `orders-api` (min 0), App Gateway, DNS resolver, **SRE Agent `sre-dr-cus`** |
| `rg-drlab-onprem` | West US 3 | VNet 10.0.0.0/16 (peered to both regions), probe VM B2s |
| `rg-drlab-control-cus` | Central US | **Scenario Controller**: Container Apps environment + `ca-drlab-controller`, ACR Basic, user-assigned identity ([docs/CONTROLLER.md](docs/CONTROLLER.md)); omitted with `-SkipController` |

Entra ID: `drlab-orders-api-<suffix>` (API, app role), `drlab-orders-client-<suffix>` (client credentials) and
`drlab-scenario-controller-<suffix>` (controller sign-in).
All values the scripts need come from `terraform output` (`infra/terraform/outputs.tf`).

### Estimated resource footprint

| Category | Count | Items |
|---|---|---|
| Resource groups | 4 (+2 managed) | global, primary, DR, on-prem; plus one Container Apps infrastructure RG per region |
| Networking | 3 VNets, 4 peerings, 2 resolvers | Regional VNets peered only to on-prem (hub-and-spoke stand-in), no region↔region peering; one DNS resolver inbound endpoint per region |
| API layer | 2 APIM, 2 ACA environments, 2 Container Apps | Identical APIs in both regions; DR backend is pilot light (min 0 replicas) |
| Internet ingress | 1 Front Door profile, 2 App Gateways, 2 public IPs | Omitted with `-SkipInternet` |
| Observability | 1 Log Analytics, 1 App Insights, 1 DCE, 1 DCR, 17 alert rules (`dr-lab-*`, `app-lab-*`), 1 availability test, 1 workbook | Diagnostic settings on APIM, App Gateways and Front Door; workbook in [docs/WORKBOOK.md](docs/WORKBOOK.md) |
| Security | 1 Key Vault, 2 Entra apps, 3 user-assigned identities | Internal CA + `api.contoso.internal` certificate |
| Compute | 1 VM (Standard_B2s) | On-prem probe and test client, no public IP |
| Fault injection | 1 Chaos Studio experiment | Omitted with `-SkipChaos` |
| SRE | 2 Azure SRE Agents | Omitted with `-SkipSreAgents` |
| Controller | 1 resource group, 1 ACA environment, 1 Container App, 1 ACR, 1 identity, 1 Entra app, 1 custom role | Scenario Controller web console; omitted with `-SkipController` |

---

## The Orders API

`apps/orders-api/server.js` is a dependency-free Node.js service. Terraform runs it on the
`mcr.microsoft.com/azurelinux/base/nodejs` image with `node -e`, so no container registry or image build is needed
(the `Dockerfile` is there if you prefer a built image).

| Layer | Path | Auth | Returns |
|---|---|---|---|
| APIM `orders-api` | `GET /orders-api/orders`, `GET /orders-api/orders/{id}` | Entra JWT with app role `Orders.Read` (v1 or v2 issuer) | Sample orders + region metadata |
| APIM `gateway-health` | `GET /health/` | Anonymous | Gateway-only liveness, region name |
| APIM `gateway-health` | `GET /health/deep` | Anonymous | 200 when APIM **and** the regional backend `/healthz` answer within 5 s, else 503 (used by Front Door, App Gateway and the availability test) |
| Container App | `GET /healthz`, `GET /orders`, `GET /orders/{id}` | Internal only | Called by APIM |

| Header | Set by | Use |
|---|---|---|
| `x-apim-region` | APIM global policy | Which APIM gateway served the call |
| `x-backend-region` | orders-api | Which regional backend answered |
| `x-app-version` | orders-api (`APP_VERSION`) | Spots DR drift (scenario S04) |

Container App environment variables: `REGION`, `REGION_ROLE` (`primary`/`dr`), `APP_VERSION` (default `1.0.0`),
`PORT`. Terraform ignores changes to `APP_VERSION` and min replicas so the runbook and S04 can change them
out-of-band.

```powershell
./scripts/call-api.ps1 -Path internal -Count 3       # on-prem VM → private DNS → APIM (run-command)
./scripts/call-api.ps1 -Path internet -Count 3       # your machine → Front Door → App Gateway → APIM
./scripts/call-api.ps1 -Path internet -Anonymous     # expect 401
./scripts/call-api.ps1 -Path internet -Endpoint /health/deep
```

---

## The scenarios

**Regional (S01–S05)** — the region is unreachable or at risk; the DR agent owns it.

| # | Scenario | What it simulates | Signal | Handled by | Failover? |
|---|---|---|---|---|---|
| [01](docs/scenarios/01-apim-region-outage.md) | APIM region outage | Chaos Studio NSG deny on primary APIM subnet | `dr-lab-api-unreachable-internal` Sev1, `dr-lab-internet-origin-degraded` | `sre-dr-cus` | Internet auto; internal approved |
| [02](docs/scenarios/02-service-health-advisory.md) | Service Health event | Simulated Service Health incident, no impact | `dr-lab-service-health-eastus2` Sev1 | `sre-dr-cus` | **No**: prepare only |
| [03](docs/scenarios/03-major-incident-p1.md) | Major incident P1 | ITSM (ServiceNow-style) webhook → HTTP trigger | `major-incident-p1` | `sre-dr-cus` | Only with evidence |
| [04](docs/scenarios/04-dr-config-drift.md) | DR config drift | DR `APP_VERSION` stale | On-demand `dr-readiness` check (daily task opt-in) | `sre-dr-cus` | No: fix drift |
| [05](docs/scenarios/05-full-region-failure.md) | Full regional failure | Peering cut, Front Door blocked, APIM down, Service Health incident, optional ops-agent loss (`-OpsAgentDown`) | All | `sre-dr-cus` (asks ops once over A2A) | Yes |

**In-region (S06–S09)** — the region is up but misbehaving; the ops agent fixes it in place. Front Door, App Gateway
and the deep health probe only test `/healthz`, so they stay healthy and no `dr-lab-*` alert fires.

| # | Scenario | What it simulates | Signal | Handled by | Failover? |
|---|---|---|---|---|---|
| [06](docs/scenarios/06-bad-release.md) | Bad release | New revision 1.4.0, ~40 % HTTP 500 on order lookups | `app-lab-orders-5xx-eus2` Sev2 | `sre-ops-eus2` | **No**: roll back |
| [07](docs/scenarios/07-latency-degradation.md) | Latency degradation | Every call ~2 s, still 200 | `app-lab-orders-latency-eus2` Sev3 | `sre-ops-eus2` | **No**: fix in place |
| [08](docs/scenarios/08-apim-throttling.md) | APIM throttling | Out-of-band rate limit on `getOrder` (policy drift) | `app-lab-orders-throttled-eus2` Sev3 | `sre-ops-eus2` | **No**: remove policy |
| [09](docs/scenarios/09-zone-resilience-review.md) | Zone resilience review | No fault — single-zone exposure review | Chat prompt | `sre-ops-eus2` | **No**: report only |

**Global (S10)** — a shared dependency breaks in both regions at once. One Entra tenant issues the tokens and both
APIM instances run the same `validate-jwt`, so the DR region fails exactly the same way. A dedicated **client-app
probe** on the probe VM mints a fresh client-credentials token every 30 s (the managed-identity probes cache theirs
for up to 24 h and stay green).

| # | Scenario | What it simulates | Signal | Handled by | Failover? |
|---|---|---|---|---|---|
| [10](docs/scenarios/10-app-identity-failure.md) | App registration failure | Bad secret rotation, revoked credential or a secret about to expire on `drlab-orders-client` | `app-lab-client-auth-failures` Sev2, `app-lab-client-secret-expiring` Sev3 | `sre-ops-eus2` | **No**: roll back / rotate the credential |

```powershell
./scenarios/s01-apim-region-outage/inject.ps1
./scenarios/s01-apim-region-outage/verify.ps1
./scenarios/s01-apim-region-outage/reset.ps1
```

Safety rules (enforced in the agents' prompts and RBAC):

- The agents run in **Review** mode. Every write is proposed and waits for approval.
- A failover needs **≥ 2 independent signals** (probe + Front Door origin health or Service Health).
- **DNS records are never deleted**, only updated.
- Failback happens only after the primary has been healthy for **15 minutes**.
- When the primary control plane is degraded, the agents prefer resources in the DR region.
- In-region incidents (`app-lab-*`) are never failed over and are owned region-locally (East US 2 → ops agent,
  Central US → DR agent): one in-place fix (rollback, restart / scale out, policy removal). While a `dr-lab-*` alert
  fires, the ops agent defers to the DR agent instead of triaging in parallel.
- **Agent-to-Agent is read-only**: one question per event, asked only by the owner thread, time-boxed and never
  retried; handlers (`dr-status` / `ops-status`) never write or call back, and neither agent asks the other to act.

Full catalogue: [docs/scenarios/README.md](docs/scenarios/README.md).

---

## Azure SRE Agent setup

| Agent | Region | Role | Subagents | Triggers |
|---|---|---|---|---|
| `sre-ops-eus2` | East US 2 | East US 2 app incidents + global identity, fixed in place (production: ServiceNow) | `app-incident-investigator`, `ops-status` (read-only A2A) | Alerts `app-lab-orders-*-eus2`, `app-lab-client-*` (Sev2/3) → response plan `app-lab-eus2`, chat, A2A (read-only) |
| `sre-dr-cus` | Central US | Regional DR owner + Central US app incidents | `regional-failover`, `dr-readiness`, `dr-status` (read-only A2A), `app-incident-investigator-cus` | Alerts `dr-lab-*` (Sev1/2) → `dr-lab-regional`, `app-lab-orders-*-cus` (Sev2/3) → `app-lab-cus`, optional daily readiness task 13:00 UTC (`-EnableReadinessSchedule`), HTTP trigger `major-incident-p1` |

Configuration-as-code lives in [`sre-agent/`](sre-agent/): common prompts, subagents, skills (KQL library, Front Door
origin health, APIM failover), knowledge (DR runbook, architecture), scheduled task (opt-in), HTTP trigger and incident
filters. `scripts/configure-sre-agent.ps1` uploads it through the agent data-plane API. Write permissions for the
runbook (DNS Zone Contributor, Container Apps Contributor) are opt-in through
`./scripts/enable-sre-remediation.ps1`. See [docs/AZURE-SRE-AGENT-SETUP.md](docs/AZURE-SRE-AGENT-SETUP.md).

---

## Running a demo

A 45-minute script with talk tracks is in [docs/SRE-DEMO-RUNBOOK.md](docs/SRE-DEMO-RUNBOOK.md). The short version:

1. `./scripts/validate.ps1`, then keep a traffic loop running in a second terminal:
   `./scripts/watch-lab.ps1   # live: region serving traffic + DNS / Front Door / DR replicas (add -Probes for the internal path)`
   (`-Count` is limited to 1–100; the internal calls run as one batch on the VM through `az vm run-command`).
   For the audience, open the workbook (`terraform -chdir=infra/terraform output -raw workbook_url`, also printed by
   `deploy.ps1`) with **Auto refresh** set to 1 minute: see [docs/WORKBOOK.md](docs/WORKBOOK.md).
   Keep the **Scenario Controller** (`controller_url`) on screen as well. Its runbook tracker shows each failover and
   failback step, who did it and the RTO as the agents work. See [docs/CONTROLLER.md](docs/CONTROLLER.md).
2. **S04** to show proactive readiness, then reset it.
3. **S02** to show the agent *not* failing over on a single signal.
4. **S01** for the main event: approve the runbook and watch the internal path move to Central US.
5. **S05** for the finale: run `inject.ps1 -OpsAgentDown` and the DR agent leads alone.
6. Ask for failback after recovery.
7. Optional in-region act: **S06** (bad release) to show the ops agent rolling back in place while the DR agent stays
   quiet, and **S09** for a zone-resilience review.
8. Optional global act: **S10** (`-Mode BadRotation`) to show an outage that hits both regions at once, where the
   ops agent proves failover cannot help and proposes a Key Vault secret rollback.

---

## Resetting, failing back and destroying

```powershell
./scenarios/s0X-.../reset.ps1      # remove one scenario's fault (never fails back)
./scripts/failback.ps1             # DNS → primary, DR app → 0; re-enables agw-eus2 if Disabled (-WhatIf, -Force)
./scripts/failover.ps1             # break-glass: same runbook the DR agent proposes (-WhatIf, -ForceFrontDoor pins internet)
./scripts/reset-lab.ps1            # all resets + failback + baseline   (-SkipFailback)
./scripts/destroy-lab.ps1          # delete everything (SRE agents bill until deleted)
```

`destroy-lab.ps1` runs `terraform destroy`, then purges the soft-deleted Key Vault and APIM instances so the same
prefix can be redeployed straight away. Switches: `-Force` (no prompt), `-UseAzFallback` (deletes the resource groups
with `az group delete --no-wait` when state is lost), `-SkipPurge`, `-SubscriptionId`, `-Prefix`.

---

## Pausing the lab

There is no "pause" that stops the bill. What you can stop, and what it breaks:

| Resource | Can stop? | Saves | Side effect |
|---|---|---|---|
| Azure SRE Agents | **No**: billed (4 AAU/agent-hour) until deleted | — | Redeploy with `./scripts/deploy.ps1` (agents only take minutes) or deploy with `-SkipSreAgents` |
| APIM Developer | No | — | — |
| App Gateways | `az network application-gateway stop` | ≈ $337/mo (both) | The internet path fails, `dr-lab-internet-origin-degraded` and `-api-unreachable-internet` fire |
| Probe VM | `az vm deallocate` | ≈ $30/mo | The probe stops, `dr-lab-probe-telemetry-missing` fires and the DR agent opens an investigation |
| Container Apps | Already scale to 0 in DR | — | — |

Destroying and redeploying is the cheapest option between demo days (≈ $39 for a deploy/demo/destroy day). Disable the
alert rules first if you stop components, or the DR agent will spend AAU investigating your own maintenance.

---

## Cost

Verified against the Azure Retail Prices API (2026-12-14, list prices, USD):

| | Estimate |
|---|---|
| Always-on, per month | **≈ $1,672** |
| Per hour | ≈ $2.24 |
| One demo day (deploy, demo, destroy) | **≈ $39** |

Top drivers: **SRE agents** (always-on 4 AAU per agent-hour, ≈ $584/mo, billed until the agent is deleted), **DNS
resolver inbound endpoints** (≈ $360/mo), **App Gateways** (≈ $337/mo). `-SkipInternet` saves ≈ $399/mo. A
production-grade equivalent (APIM Premium multi-region, zone redundancy, WAF) is ≈ $7.8k/mo, mostly APIM Premium.
The Scenario Controller adds ≈ $1.5/day (≈ $45/mo: one always-on 0.5 vCPU Container App + ACR Basic); omit it with
`-SkipController`.
**Destroy the lab when idle.** Details and tips are in [docs/COST.md](docs/COST.md).

---

## Security and lab shortcuts vs production

The lab favours a short deployment and easy demos. The main shortcuts:

| Lab | Production |
|---|---|
| Front Door → App Gateway over **HTTP**, `X-Azure-FDID` checked in APIM policy | HTTPS with a public certificate; WAF_v2 / Front Door Premium WAF; FDID check on WAF/AGW too |
| Two standalone APIM Developer instances | APIM **Premium multi-region** (or Premium ×2 with APIOps), zone redundant |
| No zone redundancy | Zones for APIM, AGW, ACA |
| Default APIM NSG outbound | Explicit outbound rules (Storage, SQL, Key Vault, AAD, Monitor) |
| Self-signed internal CA in Key Vault | Enterprise CA, automated renewal on both regions' APIM and AGW |
| DNS TTL 30 s, VM resolves directly | Check the TTL and negative caching on on-prem forwarders |
| Review mode with a human approval per step | Same, plus change records and Teams approvals |

Full list and rationale: [docs/SECURITY.md#lab-shortcuts-vs-production](docs/SECURITY.md#lab-shortcuts-vs-production).
No secrets are stored in the repo. The `orders-client` secret lives in Key Vault (the client-app probe reads it there)
and is still in Terraform state, and state is git-ignored.

---

## Troubleshooting

See [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md): APIM deployment timeouts, probe telemetry missing,
Front Door 403 with healthy origins (FDID), Front Door not failing over or returning too early (10-min restore
delay), DNS still resolving the old IP, agents not receiving alerts, HTTP trigger creation, empty diagnostic tables,
S10 client-app probe rows without `AuthStage`.

---

## Repository layout

```text
.
├── apps/orders-api/            Node.js sample API (Dockerfile, OpenAPI, /healthz)
├── apps/scenario-controller/   Scenario Controller web console (React + Vite UI, Express + TypeScript API, Dockerfile)
├── infra/terraform/            All infrastructure (APIM, ACA, AGW, AFD, DNS, monitoring, chaos, SRE agents)
│   ├── controller.tf           Scenario Controller: Container App, ACR, identity + RBAC, Entra sign-in
│   └── files/workbook.json     Azure Monitor workbook template (deployed by workbook.tf)
├── scripts/
│   ├── deploy.ps1              Deploy + configure
│   ├── deploy-controller.ps1   Build the controller image in ACR and roll it out (called by deploy.ps1)
│   ├── configure-sre-agent.ps1 Upload sre-agent/ config to both agents
│   ├── validate.ps1, call-api.ps1, watch-lab.ps1
│   ├── failover.ps1, failback.ps1, reset-lab.ps1, destroy-lab.ps1
│   ├── enable-sre-remediation.ps1, simulate-major-incident.ps1
│   ├── ask-agent.ps1           Chat with an SRE Agent from the terminal (start/continue/cancel threads)
│   ├── sre-approvals.ps1       List what an incident thread is waiting for (pending approvals)
│   └── lib/                    Shared helpers (common.ps1, runbook.ps1)
├── scenarios/                  s01…s10: inject / verify / reset (+ _common, incl. the load.sh traffic generator)
├── sre-agent/                  Agent configuration as code
│   ├── common-prompts/  subagents/  skills/  knowledge/
│   ├── scheduled-tasks/  http-triggers/  incident-filters.json
└── docs/                       Architecture, deployment, agent setup, demo runbook, troubleshooting,
                                security, cost, scenarios/, images/
```

## Documentation

| Document | Contents |
|---|---|
| [docs/README.md](docs/README.md) | Documentation index and reading order |
| [ARCHITECTURE.md](docs/ARCHITECTURE.md) | Topology, request flows, failover/failback design, agent placement, alerts, design decisions |
| [DEPLOYMENT.md](docs/DEPLOYMENT.md) | Prerequisites, options, timing, regions, CI/CD, cleanup |
| [AZURE-SRE-AGENT-SETUP.md](docs/AZURE-SRE-AGENT-SETUP.md) | Two agents, roles, A2A, VNet integration, HTTP trigger, remediation opt-in |
| [SRE-DEMO-RUNBOOK.md](docs/SRE-DEMO-RUNBOOK.md) | 45-minute demo script with talk tracks |
| [WORKBOOK.md](docs/WORKBOOK.md) | Azure Monitor workbook: who serves traffic, failover timeline and RTO, every query explained |
| [CONTROLLER.md](docs/CONTROLLER.md) | Scenario Controller web console: live diagram, runbook progress, client views, scenario buttons, sign-in, RBAC, cost |
| [scenarios/](docs/scenarios/README.md) | Per-scenario walkthroughs |
| [TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md) | Known problems and fixes |
| [SECURITY.md](docs/SECURITY.md) | Threat model, identities, lab shortcuts vs production |
| [COST.md](docs/COST.md) | Monthly estimate, drivers, minimising cost |

## Known limitations

- APIM Developer has no SLA and no multi-region support. The "promotion" step is illustrative.
- Service Health events are simulated in a custom table. The real Service Health activity log alert
  (`dr-lab-real-service-health`, all services in East US 2 / Central US / Global) is deployed but informational.
- Some SRE Agent features (VNet integration, monthly AAU limit, Teams) are portal-only. A2A connections are
  configured through the preview portal's `/api/v2/a2a/*` data-plane API, which is not a documented contract. The HTTP
  trigger API schema is not documented, so the configure script tries it best effort and prints portal steps on
  failure.
- The on-prem datacenter is an Azure VNet. Peering stands in for ExpressRoute/VPN.
- APIM takes 45–90 min to deploy, so plan the demo day around it.
- **Certificate renewal (about month 11).** The Key Vault certificate auto-renews 30 days before its 12-month
  expiry with a new key. App Gateway trusted roots and the VM CA bundle pin the current certificate, so after renewal
  both regions' internet path and the internal probe fail TLS until you re-run `terraform apply`. A lab that lives
  that long should be redeployed. See [SECURITY.md](docs/SECURITY.md).
- **OpenAPI `servers`.** `apps/orders-api/openapi.yaml` lists `https://api.contoso.internal/orders-api`. Terraform
  overrides it with `service_url` (the regional Container App), but a manual re-import without `service_url` would
  make APIM call itself. Always set the backend URL when importing.
- **Probe token guard.** `probe.sh` does not stop when IMDS returns no token, so a managed identity hiccup produces
  `401` rows that count as non-200 and can trip the Sev1 internal alert. The agents check status codes before
  proposing a failover (`401` is not a regional signal). The same IMDS token cache (up to 24 h) is why the
  managed-identity probes cannot see an app-registration failure; S10 adds a separate client-app probe
  (`client-probe.sh`) that requests a fresh client-credentials token on every run.
- **Front Door Standard, no WAF; HTTP between Front Door and App Gateway.** Acceptable for a lab with the
  `X-Azure-FDID` check; production uses Premium + WAF and HTTPS end to end ([SECURITY.md](docs/SECURITY.md#lab-shortcuts-vs-production)).
- `call-api.ps1 -Count` is capped at 100 calls per run; use `watch-lab.ps1` for continuous monitoring.

## Extending the lab

| Idea | Where to start |
|---|---|
| Real ITSM integration | Point a ServiceNow business rule at the `major-incident-p1` trigger ([setup §5](docs/AZURE-SRE-AGENT-SETUP.md#5-http-trigger-p1-major-incident)) and wire `sre-ops-eus2` to ServiceNow incidents |
| APIM Premium multi-region | Set `apim_sku_primary = "Premium_1"`, add a regional gateway, and change the runbook from DNS swap to gateway routing |
| WAF | `agw_sku = "WAF_v2"` (Detection mode, OWASP 3.2) or `frontdoor_sku = "Premium_AzureFrontDoor"` |
| More scenarios | Copy a `scenarios/s0X-*` folder (inject / verify / reset using `scenarios/_common`), add a page under `docs/scenarios/` |
| New agent skills | Add a markdown file to `sre-agent/skills/`, list it in `configure-sre-agent.ps1`, re-run the script |
| Autonomous mode | `-SreAgentMode Autonomous` plus `enable-sre-remediation.ps1`, only after rehearsing in Review mode |
| A third region | `local.regions` in `infra/terraform/main.tf` is keyed `primary` / `dr`; a second DR region means a new key plus origin priority, DNS and alert changes |

## FAQ

**Why not just let Traffic Manager or Front Door fail over the internal clients too?**
On-prem clients resolve a private name to a private IP. Global load balancers do not serve private IPs, so private DNS
is the switch and someone has to flip it. That decision is the point of the lab.

**Why is the DR agent in Central US and not East US 2?**
The tool that runs the failover must survive the failure. In S05 the ops agent in East US 2 is gone; the DR agent
still runs the whole runbook.

**Will the agent fail over by itself?**
Not by default. Agents run in **Review** mode with read-only RBAC: they investigate and propose, and each write needs
your approval and the opt-in roles from `enable-sre-remediation.ps1`.

**Why does the agent refuse to fail over in S02?**
One signal (Service Health) without impact on the probe is not enough. The safety rules require ≥ 2 independent
signals.

**Why doesn't the runbook disable `agw-eus2` in Front Door?**
Health-probe routing fails over and fails back in about a minute. Disabling an origin is a configuration change that
took about 12 minutes to reach the edge in the 2026-12-16 rehearsal: it caused a flap and kept internet traffic on DR
about 28 minutes after the primary healed. The trade-off: after recovery, internet clients can return to East US 2
before internal DNS is failed back. That is harmless for this stateless API. For region-pinned writable data, pin
deliberately with `./scripts/failover.ps1 -ForceFrontDoor` and expect a 3–20 minute delay each way.

**Can I use my own API instead of orders-api?**
Yes. Change `app_image` and the APIM API definition. Keep a `/healthz` endpoint (or change the `/health/deep`
policy) so Front Door and App Gateway still see backend health.

**Can I deploy only the internal path?**
Yes: `./scripts/deploy.ps1 -SubscriptionId <id> -SkipInternet`. Scenarios still work; Front Door checks are skipped.

**Does the lab store any secret in git?**
No. `terraform.tfvars`, state and `.lab-state.json` are generated locally and git-ignored. Check before you commit.

## References

- [Azure SRE Agent documentation](https://learn.microsoft.com/azure/sre-agent/)
- [API Management multi-region deployment](https://learn.microsoft.com/azure/api-management/api-management-howto-deploy-multi-region)
- [API Management in an internal virtual network](https://learn.microsoft.com/azure/api-management/api-management-using-with-internal-vnet)
- [Front Door health probes](https://learn.microsoft.com/azure/frontdoor/health-probes) and [origin traffic routing](https://learn.microsoft.com/azure/frontdoor/routing-methods)
- [Azure DNS Private Resolver](https://learn.microsoft.com/azure/dns/dns-private-resolver-overview)
- [Azure Chaos Studio](https://learn.microsoft.com/azure/chaos-studio/chaos-studio-overview)
- [Service Health alerts](https://learn.microsoft.com/azure/service-health/alerts-activity-log-service-notifications-portal)
- [Reliability in API Management](https://learn.microsoft.com/azure/reliability/reliability-api-management)

## Disclaimer

This is a sample for learning and demonstration. It is not a supported Microsoft product, and it is provided "as
is" without warranty. Contoso and all names are fictional. You are responsible for the costs and the security of
anything you deploy. Review [SECURITY.md](docs/SECURITY.md) and [COST.md](docs/COST.md) first.
