# Architecture

This document explains how the Contoso Orders API regional failover lab is built, why it is built that way, and
how traffic, telemetry and the two Azure SRE Agents behave when the primary region fails.

![Architecture](images/architecture.svg)

## Contents

- [Design constraints](#design-constraints)
- [Component topology](#component-topology)
- [Request flows](#request-flows)
- [Failover and failback](#failover-and-failback)
- [Azure SRE Agent placement and A2A](#azure-sre-agent-placement-and-a2a)
- [In-region vs regional incidents](#in-region-vs-regional-incidents)
- [Telemetry design](#telemetry-design)
- [Fault injection paths](#fault-injection-paths)
- [Identity and TLS](#identity-and-tls)
- [Design decisions](#design-decisions)
- [Deliberately lab-sized](#deliberately-lab-sized)
- [Extensibility](#extensibility)

## Design constraints

| Constraint | Consequence |
|---|---|
| APIM must stay **internal** (no public gateway endpoint), as in most enterprise API platforms | Internal consumers reach APIM through private DNS; internet consumers need a regional public entry point (Application Gateway) in front of the internal gateway |
| Two **independent** regional gateways, not one multi-region Premium APIM | Each region is a separate failure domain, works on the Developer SKU, and mirrors organisations that run one APIM per region. Failover is a traffic switch, not a platform feature |
| On-premises consumers resolve names through **corporate DNS** | DNS forwarding to Azure DNS Private Resolver inbound endpoints in **both** regions, so name resolution survives the loss of one region |
| Internet consumers expect **automatic** failover | Azure Front Door priority routing between regional App Gateways |
| The DR automation must **survive the loss of the primary region** | The DR SRE Agent, its identity, the alert rules, the Log Analytics workspace and the private DNS zone all live outside East US 2 |
| Changes are **human-approved** | Both agents run in **Review** mode; write permissions for the failover runbook are opt-in |
| Cheap enough to leave running for a few days | Developer SKU APIM, Container Apps consumption, pilot-light DR (0 replicas), one small VM |

## Component topology

<details open>
<summary><b>Diagram: Component topology</b> (click to collapse/expand)</summary>

```mermaid
flowchart LR
  subgraph ONPREM["Simulated on-premises · West US 3 · rg-drlab-onprem"]
    VM["vm-drlab-onprem<br/>Ubuntu · systemd-resolved<br/>api-probe.timer (30 s)<br/>client-probe.timer (30 s, S10)"]
  end

  subgraph GLOBAL["Global · rg-drlab-global (Central US)"]
    PDNS[("Private DNS zone<br/>contoso.internal<br/>api → active IP (TTL 30)<br/>api-eus2 / api-cus")]
    AFD["Azure Front Door Standard<br/>og-apim: agw-eus2 (P1), agw-cus (P2)"]
    LAW[("Log Analytics<br/>ApiProbe_CL (internal · internet · client-app)<br/>SimulatedServiceHealth_CL")]
    AI["App Insights<br/>avail-internet-health"]
    KV["Key Vault<br/>api-gateway-tls<br/>orders-client-secret"]
    ALR["Alert rules dr-lab-* · app-lab-*"]
    DCR["DCE / DCR"]
  end

  subgraph EUS2["Primary · East US 2 · rg-drlab-primary-eus2 · 10.10.0.0/16"]
    RES1["DNS resolver inbound<br/>10.10.4.0/28"]
    AGW1["agw-drlab-eus2<br/>Standard_v2"]
    APIM1["apim-drlab-eus2<br/>internal · 10.10.1.0/24"]
    ACA1["orders-api<br/>min 1 replica"]
    OPS["SRE Agent<br/>sre-ops-eus2"]
    CHAOS["Chaos Studio<br/>NSG deny fault"]
  end

  subgraph CUS["DR · Central US · rg-drlab-dr-cus · 10.20.0.0/16"]
    RES2["DNS resolver inbound<br/>10.20.4.0/28"]
    AGW2["agw-drlab-cus<br/>Standard_v2"]
    APIM2["apim-drlab-cus<br/>internal · 10.20.1.0/24"]
    ACA2["orders-api<br/>min 0 (pilot light)"]
    DR["SRE Agent<br/>sre-dr-cus<br/>snet-sre-agent 10.20.5.0/27"]
  end

  ENTRA["Microsoft Entra ID<br/>orders-api app (Orders.Read)<br/>orders-client app (client credentials)"]
  NET(("Internet<br/>clients"))

  VM -- "peering onprem-to-eus2" --> RES1
  VM -- "peering onprem-to-cus" --> RES2
  RES1 & RES2 --> PDNS
  VM -- "HTTPS api.contoso.internal" --> APIM1
  VM -. "after DNS failover" .-> APIM2
  APIM1 --> ACA1
  APIM2 --> ACA2
  NET --> AFD --> AGW1 --> APIM1
  AFD -. "automatic failover" .-> AGW2 --> APIM2
  APIM1 & APIM2 -. "validate-jwt" .-> ENTRA
  VM -- "Logs Ingestion API" --> DCR --> LAW
  LAW --> ALR --> DR
  ALR -- "app-lab-*" --> OPS
  AI --> ALR
  OPS <-. "A2A (read-only)" .-> DR
  CHAOS -. "deny rule" .-> APIM1
  KV -. "TLS cert" .-> APIM1 & APIM2
  KV -. "client secret (S10 client-app probe)" .-> VM
  VM -. "client-credentials token" .-> ENTRA
```

</details>

The hand-drawn version of this diagram is [images/architecture.svg](images/architecture.svg).

### Resource groups

| Resource group | Region | Contents |
|---|---|---|
| `rg-drlab-global` | Central US | Private DNS zone `contoso.internal` (+ VNet links), Front Door profile, Log Analytics, App Insights, DCE/DCR, Key Vault, all alert rules, availability test |
| `rg-drlab-primary-eus2` | East US 2 | VNet, APIM, Container Apps env + `orders-api`, DNS Private Resolver, App Gateway, NSGs, Chaos experiment, SRE Agent `sre-ops-eus2` + identity |
| `rg-drlab-dr-cus` | Central US | Same as primary, minus Chaos; SRE Agent `sre-dr-cus` + identity |
| `rg-drlab-onprem` | West US 3 | VNet `vnet-drlab-onprem` (10.0.0.0/16), VM `vm-drlab-onprem` (no public IP), its managed identity |

All resources carry the tags `CostControl=Ignore`, `SecurityControl=Ignore` and `lab=drlab-<suffix>`.

### Address plan

| VNet | Subnet | CIDR | Used by |
|---|---|---|---|
| `vnet-drlab-onprem` | `snet-clients` | 10.0.1.0/24 | probe VM |
| `vnet-drlab-eus2` / `-cus` | `snet-apim` | 10.10.1.0/24 · 10.20.1.0/24 | APIM (stv2, internal), NSG `nsg-drlab-apim-*` |
| | `snet-aca` | 10.x.2.0/23 | Container Apps environment (internal) |
| | `snet-dns-inbound` | 10.x.4.0/28 | DNS Private Resolver inbound endpoint |
| `vnet-drlab-cus` only | `snet-sre-agent` | 10.20.5.0/27 | SRE Agent `sre-dr-cus` VNet integration (delegated to Microsoft.App/environments) |
| | `snet-agw` | 10.10.6.0/24 · 10.20.6.0/24 | Application Gateway, NSG `nsg-drlab-agw-*` |

The on-prem VNet is peered to both regional VNets (`onprem-to-eus2`/`eus2-to-onprem`, `onprem-to-cus`/`cus-to-onprem`),
standing in for ExpressRoute or VPN. The regional VNets are **not** peered to each other.

### Per-region stack

| Layer | Configuration |
|---|---|
| APIM | Developer SKU, internal VNet mode, identical APIs in both regions: `orders-api` (`/orders-api`, Entra `validate-jwt`, rejects App-Gateway-sourced calls without the lab's `X-Azure-FDID`) and `gateway-health` (anonymous: `/health/` answered by the gateway itself, `/health/deep` calls the regional backend `/healthz` and returns 503 if it fails). Global policy adds `x-apim-region`. Custom hostname `api.contoso.internal` with the Key Vault certificate |
| Container Apps | Internal environment; `orders-api` (Node.js, no image build: the code is injected by Terraform). Env vars `REGION`, `REGION_ROLE`, `APP_VERSION`, `PORT`. Adds `x-backend-region`, `x-app-version`. Primary min 1, DR min 0 (kept warm in practice by the deep health probes) |
| App Gateway | Standard_v2, autoscale 0–2, public IP with DNS label, HTTP 80 listener; backend = APIM private IP over HTTPS with host `api.contoso.internal`, trusted root = lab CA, probe `/health/deep` |
| NSGs | APIM: `allow-apim-management` (200, ApiManagement → 3443), `allow-azure-lb` (210, AzureLoadBalancer → 6390), `allow-https-clients` (300, `VirtualNetwork` tag → 443: peered on-prem and the App Gateway subnet). App Gateway: `allow-frontdoor-http` (AzureFrontDoor.Backend → 80), GatewayManager 65200-65535, Azure LB. Rules are separate resources so fault rules survive `terraform apply` |
| Diagnostics | Diagnostic settings `to-law`: APIM `GatewayLogs` and App Gateway `allLogs` (resource-specific tables), Front Door `allLogs` (`AzureDiagnostics`). Container Apps environments send console/system logs through their Log Analytics workspace binding, not a diagnostic setting |

## Request flows

### Internal (on-premises) path

<details open>
<summary><b>Sequence diagram: Internal (on-premises) path</b> (click to collapse/expand)</summary>

```mermaid
sequenceDiagram
  autonumber
  participant P as Probe on vm-drlab-onprem
  participant IMDS as IMDS (managed identity)
  participant R as systemd-resolved
  participant DPR as DNS Private Resolver (eus2 + cus)
  participant Z as Private DNS contoso.internal
  participant A as APIM (active region, internal)
  participant E as Entra ID (OIDC keys)
  participant C as Container App orders-api

  P->>IMDS: token for api://<orders-api client id>
  IMDS-->>P: JWT (roles: Orders.Read)
  P->>R: resolve api.contoso.internal
  R->>DPR: query (~contoso.internal → both inbound IPs)
  DPR->>Z: lookup A api
  Z-->>P: 10.10.1.x (TTL 30)  — after failover: 10.20.1.x
  P->>A: HTTPS GET /orders-api/orders (Bearer JWT, --cacert lab CA)
  A->>E: (cached) signing keys
  A->>A: validate-jwt: audience, issuer, role
  A->>C: forward (HTTPS, internal FQDN)
  C-->>A: 200 + x-backend-region, x-app-version
  A-->>P: 200 + x-apim-region
  P->>P: append row to ApiProbe_CL (Target=internal, ResolvedIp, Status, LatencyMs …)
```

</details>

### Internet path

![Internet flow](images/internet-flow.svg)

<details open>
<summary><b>Sequence diagram: Internet path</b> (click to collapse/expand)</summary>

```mermaid
sequenceDiagram
  autonumber
  participant U as Internet client
  participant F as Front Door (og-apim)
  participant G1 as agw-drlab-eus2 (priority 1)
  participant G2 as agw-drlab-cus (priority 2)
  participant A1 as APIM East US 2 (private IP)
  participant A2 as APIM Central US (private IP)

  loop every 15 s
    F->>G1: GET /health/deep (HTTP)
    G1->>A1: HTTPS /health/deep (host api.contoso.internal)
    A1->>A1: call regional backend /healthz → 200 or 503
    F->>G2: GET /health/deep
  end
  U->>F: HTTPS GET /orders-api/orders (Bearer JWT)
  alt agw-eus2 healthy
    F->>G1: HTTP :80 (source = AzureFrontDoor.Backend, X-Azure-FDID = profile id)
    G1->>A1: HTTPS, host api.contoso.internal
    A1->>A1: check X-Azure-FDID, validate-jwt
    A1-->>U: 200, x-apim-region: East US 2
  else agw-eus2 unhealthy (deep probe failures)
    F->>G2: HTTP :80
    G2->>A2: HTTPS, host api.contoso.internal
    A2-->>U: 200, x-apim-region: Central US
  end
```

</details>

Front Door's health-probe sample size is 4 with 2 successes required, so a dead primary gateway **or backend** is
detected in roughly 30–60 seconds. Failback is automatic too: once `agw-eus2` probes healthy again, Front Door sends
traffic back to priority 1. The origin group has a 10-minute restore delay configured, but in the 2026-12-16 rehearsal
internet traffic returned to East US 2 about one minute after the primary healed.

## Failover and failback

![Failover sequence](images/failover-sequence.svg)

| Path | Mechanism | Who acts | Typical time |
|---|---|---|---|
| Internet | Front Door priority routing on origin health (deep probe), both failover and failback | Platform (automatic); DR agent verifies (read-only) | ≈ 1 min each way |
| Internal | Private DNS A record `api` → DR APIM IP | DR agent proposes, human approves each step (or `./scripts/failover.ps1`) | ≈ 3 min hands-on + TTL 30 s |
| Manual internet pin (opt-in) | Front Door origin `agw-eus2` → `Disabled` (`failover.ps1 -ForceFrontDoor`); `failback.ps1` re-enables it if found `Disabled` | Human, only for region-pinned writable data | 3–20 min to take effect, each way |
| Optional | DR APIM Developer → Premium | Human decision (`-PromoteApim`) | 30–60+ min |

**Why no origin toggle?** The runbook used to disable `agw-eus2` after the internal swap to keep both paths on Central
US. The 2026-12-16 rehearsal (S01, `ApiProbe_CL` internet probe) showed it does more harm than good:

| Time (UTC) | Event | Internet served by |
|---|---|---|
| 19:02 | Fault injected (NSG deny on primary APIM) | Central US from 19:03 (automatic, ≈ 1 min) |
| 19:08 | Agent disables `agw-eus2` | Central US (change redundant) |
| ≈ 19:13 | Fault cleared | East US 2 from 19:14 (automatic, ≈ 1 min) |
| 19:20 | The 19:08 disable reaches the edge (≈ 12 min) | Central US again, although East US 2 is healthy (flap) |
| 19:30 | Agent re-enables `agw-eus2` | East US 2 only from 19:42 (≈ 12 min) |

Health-probe routing reacts in about a minute (15 s interval × sample size). Enabling or disabling an origin is a
configuration change, and a single change [can take up to 15 minutes](https://learn.microsoft.com/azure/frontdoor/front-door-faq#configuration)
to reach every edge location ([reliability guidance](https://learn.microsoft.com/azure/reliability/reliability-front-door));
back-to-back changes take longer. The pin caused a flap and kept internet traffic on DR about 28 minutes after the
primary healed, so the runbook no longer touches Front Door and the DR agent has read-only access to it.

The accepted trade-off: after recovery, the internet path can return to East US 2 before on-prem DNS is failed back, so
two regions serve at once for a while. That is harmless here because the sample API is stateless (RPO 0, static data).
With region-pinned writable data, pin deliberately with `failover.ps1 -ForceFrontDoor` (or a probe-driven pin, such as a
flag that makes the primary's `/health/deep` return 503) and plan for the propagation delay. Terraform ignores `enabled`
on the origins (`ignore_changes = [enabled]`), so an apply does not undo a manual pin.

<details open>
<summary><b>Diagram: Failover and failback</b> (click to collapse/expand)</summary>

```mermaid
flowchart TD
  A([Alert dr-lab-* / P1 trigger / chat]) --> B{Internal probe failing<br/>in East US 2?}
  B -- no --> B2{Service Health advisory<br/>East US 2?}
  B2 -- yes --> P[Prepare: readiness check,<br/>propose DR warm-up,<br/>no DNS change]
  B2 -- no --> V[Verify internet path,<br/>report, close]
  B -- yes --> C{401/403 or 5xx<br/>with healthy gateway?}
  C -- yes --> APP[Application / identity incident<br/>→ ops agent, no failover]
  C -- no --> D{≥1 independent signal?<br/>Service Health · origin agw-eus2 unhealthy ·<br/>deny rule / peering down · ops agent unreachable}
  D -- no --> W[Inconclusive: keep watching,<br/>re-check in 5 min]
  D -- yes --> E[Propose runbook]
  E --> F1[1 · Scale DR orders-api min 0→1<br/>approval]
  F1 --> F2[2 · Smoke test DR gateway<br/>--resolve api.contoso.internal:443:DR-IP]
  F2 -- fail --> X[Stop · report · do not swap DNS]
  F2 -- 200 Central US --> F3[3 · Update A record api → DR IP<br/>approval]
  F3 --> F4[4 · Verify ApiProbe_CL:<br/>ResolvedIp = DR, ApimRegion = Central US]
  F4 --> F5[5 · Verify internet path:<br/>Front Door on agw-cus automatically · read-only]
  F5 --> R[Report + comms template]
  R --> FB{Primary healthy 15 min<br/>and failback requested?}
  FB -- yes --> G1[DNS back to primary IP ·<br/>verify 5 min]
  G1 --> G2[DR min replicas → 0 · demote APIM if promoted]
```

</details>

### Internal failover, step by step

<details open>
<summary><b>Sequence diagram: Internal failover, step by step</b> (click to collapse/expand)</summary>

```mermaid
sequenceDiagram
  autonumber
  participant H as Human approver
  participant DR as sre-dr-cus (Central US)
  participant LAW as Log Analytics
  participant ACA as orders-api (Central US)
  participant VM as vm-drlab-onprem
  participant Z as Private DNS (global)
  participant F as Front Door (global)

  DR->>LAW: probe + Service Health + origin health queries
  DR->>H: classification + runbook proposal
  H-->>DR: approve step 1
  DR->>ACA: az containerapp update --min-replicas 1
  DR->>VM: run-command: /opt/lab/smoke.sh DR-IP (health, deep, /orders)
  VM-->>DR: 200, x-apim-region: Central US
  H-->>DR: approve step 3
  DR->>Z: az network private-dns record-set a update … aRecords[0].ipv4Address=DR-IP
  Note over VM,Z: clients re-resolve within TTL (30 s)
  DR->>LAW: verify ResolvedIp = DR-IP, Status = 200
  DR->>F: read origin health (no change: priority routing already serves agw-cus)
  DR->>H: report (timeline, actions, failback criteria)
```

</details>

Failback is the same sequence in reverse (DNS first, then DR back to 0 replicas) and is only proposed after the primary
has been healthy for 15 minutes; Front Door has already returned internet traffic by itself. `scripts\failover.ps1` and
`scripts\failback.ps1` implement the identical steps for humans (break-glass), with `-WhatIf` support; `failback.ps1`
also re-enables `agw-eus2` if it finds it `Disabled`.

The Scenario Controller's **Manual failover** (fallback when the agents are unavailable) runs the same sequence with
hard gates and no per-step approval: fresh DNS validation, S04 parity, warm-up on the serving revision, the IP-pinned
authenticated `smoke.sh` run on `vm-drlab-onprem`, revalidation, an etag-conditional DNS update, then 3 fresh
client samples over normal DNS from the VM. It ends `BLOCKED` (DNS untouched), `RECOVERED` or `DEGRADED` (DNS moved,
clients not yet verified, no automatic revert). See [CONTROLLER.md](CONTROLLER.md#manual-failover-readiness-gates).

## Azure SRE Agent placement and A2A

![SRE agent topology](images/sre-agent-topology.svg)

| | `sre-ops-eus2` | `sre-dr-cus` |
|---|---|---|
| Region / RG | East US 2 / `rg-drlab-primary-eus2` | Central US / `rg-drlab-dr-cus` |
| Purpose | East US 2 application incidents (5xx, latency, throttling, revisions, config) and global identity (S10), fixed in place | Regional events, failover/failback, DNS, DR readiness, Central US application incidents |
| Trigger sources | Azure Monitor alerts `app-lab-orders-*-eus2` + `app-lab-client-*` (Sev2/Sev3) → response plan `app-lab-eus2`; chat (production: ServiceNow incident platform); incoming A2A → `ops-status` (read-only) | Azure Monitor alerts `dr-lab-*` (Sev1/Sev2) → `dr-lab-regional`, `app-lab-orders-*-cus` → `app-lab-cus`; HTTP trigger `major-incident-p1`; scheduled task `dr-readiness-daily` (opt-in); incoming A2A → `dr-status` (read-only) |
| Subagents | `app-incident-investigator`, `ops-status` (A2A handler) | `regional-failover`, `dr-readiness`, `dr-status` (A2A handler), `app-incident-investigator-cus` |
| Mode | Review | Review |
| Azure access | Reader, Monitoring Reader, Log Analytics Reader on all four RGs (write roles opt-in) | same |
| Network | public | VNet-integrated into `snet-sre-agent` (egress only) |

**Why the DR agent is in the DR region.** An agent is a regional resource. If the orchestrator of a regional
failover lived in the region that failed, the failover would depend on the thing that is broken. `sre-dr-cus`, its
user-assigned identity, the alert rules it subscribes to, the Log Analytics workspace it queries and the DNS zone it
changes are all outside East US 2. The triggers of the two agents never overlap, so the same alert never starts
two investigations.

<details open>
<summary><b>Sequence diagram: Azure SRE Agent placement and A2A</b> (click to collapse/expand)</summary>

```mermaid
sequenceDiagram
  autonumber
  participant AM as Azure Monitor (global RG)
  participant DR as sre-dr-cus (Central US)
  participant OPS as sre-ops-eus2 (East US 2)
  participant H as Incident commander

  Note over OPS: East US 2 region failure (S05)
  AM->>DR: dr-lab-api-unreachable-internal (Sev1)
  AM->>DR: dr-lab-service-health-eastus2 (Sev1)
  DR->>DR: regional-failover: triage (probe, Service Health, AFD origins)
  DR-)OPS: A2A once, owner thread only (RemoteAgent → ops-status): "app errors / recent changes in East US 2?"
  alt -OpsAgentDown (A2A link disabled)
    OPS--xDR: call refused
    DR->>DR: record "ops agent unreachable" as an extra regional signal
  else narrated (link up)
    OPS-->>DR: primary-side evidence (read-only)
  end
  DR->>H: Regional event, high confidence → runbook (warm DR, smoke test, DNS swap)
  H-->>DR: approve each step
  DR->>H: Mitigated: internal + internet served by Central US
  Note over OPS: app-lab-*-eus2 alerts also fire → ops records "regional event owned by DR", no A2A, no action
  Note over DR,OPS: Grey zone only (no dr-lab-* alert): OPS asks DR once via dr-status (read-only)
```

</details>

A2A rules: the receiving agent decides which subagent handles incoming requests (`dr-status` on the DR agent,
`ops-status` on the ops agent — both read-only), the caller gets the `RemoteAgent` tool, requests are one hop only
(handlers never call back), and incoming A2A work never performs writes. A2A
connections are created in the portal (see [AZURE-SRE-AGENT-SETUP.md](AZURE-SRE-AGENT-SETUP.md)).

### Separation of duties and the A2A contract

- **Region-local ownership.** DR agent: regional events (`dr-lab-*`), P1, failover/failback, DNS, DR readiness and
  Central US in-region incidents. Ops agent: East US 2 in-region incidents and the global identity alerts. Neither
  agent writes in the other's region.
- **Incoming A2A is read-only** (`dr-status`, `ops-status`): no writes, no action proposals, no call back.
- **One question per event, asked only by the owner thread**, time-boxed (~2 min), never retried. No answer is itself
  evidence. Work for the other agent reaches it through its own alert or incident, never as an A2A request.
- **Deference — one shared in-region test.** East US 2 is *regional* (DR owns) when an independent platform signal
  exists (Service Health, `chaos-*`/`s05-*` NSG deny, peering down, ops agent unreachable) or its gateway stops
  answering; otherwise it is *in-region* (ops owns), even if a `dr-lab-*` alert fired as a side effect. Both
  `app-incident-investigator` (step 4) and `regional-failover` (Step 0b) apply the same test, so exactly one keeps the
  incident and the other posts a one-line handoff. On the DR agent, correlating `dr-lab-*` threads and P1/chat threads
  defer to the alert-owned thread (`regional-failover` Step 0).

| Scenario | Owner (agent · subagent) | A2A caller → handler | When | Duplication guard | Separation of duties |
|---|---|---|---|---|---|
| S01 APIM region outage | DR · `regional-failover` (owner alert thread) | DR → `ops-status` | Once, Step 1.6 of the owner thread | Step 0 owner election; correlating threads skip A2A; in-region alerts stay quiet (backend errors only) | DR scales DR app + swaps DNS (approved); ops takes no action |
| S02 Service Health advisory | DR · `regional-failover` | DR → `ops-status` | Once, Step 1.6 | Step 0 owner election | DR prepares only (readiness, warm DR); no DNS; ops no action |
| S03 Major incident P1 | DR · `regional-failover` via `major-incident-p1` (owner only if no `dr-lab-*` alert owns the event) | DR → `ops-status` | Once, only if the P1 thread is owner | P1 thread becomes observer/status when an alert thread owns | P1 never asks ops to act; non-regional → named owner |
| S04 DR config drift | DR · `dr-readiness` (on demand) | none | — | Single on-demand run | Read-only report; any drift fix is Central US only, with approval |
| S05 Full region failure | DR · `regional-failover` (`dr-lab-api-unreachable-internal` thread) | DR → `ops-status` | Once, Step 1.6; refused with `-OpsAgentDown` = signal | Step 0 owner election across 3 alerts; ops defers on `app-lab-*-eus2` (no parallel triage, no A2A) | DR runs the runbook; ops never writes |
| S06 Bad release (East US 2) | Ops · `app-incident-investigator` | ops → `dr-status` | Only in the grey zone (no `dr-lab-*`, unclear probes); green probes → none | One `app-lab-eus2` plan; DR opens no incident | Ops rolls back in East US 2 (approved); DR never writes |
| S07 Latency (East US 2) | Ops · `app-incident-investigator` | ops → `dr-status` | Grey zone only; escalation variant with `dr-lab-*` firing → none (ops defers) | Escalation: DR owns, ops stops with a handoff note | Ops fixes in place; failover only by DR |
| S08 APIM throttling (East US 2) | Ops · `app-incident-investigator` | ops → `dr-status` | Grey zone only (normally none) | Same as S06 | Ops removes the drifted East US 2 policy; Central US untouched |
| S09 Zone resilience review | Ops (chat) | none | — | Chat only, no alert | Recommendation only |
| S10 App identity failure | Ops · `app-incident-investigator` | none (never page DR) | — | `dr-lab-*` ignore `client-app`; `regional-failover` ignores `app-lab-client-*` | Ops fixes the credential; never failover |
| Central US in-region (`app-lab-orders-*-cus`) | DR · `app-incident-investigator-cus` | DR → `ops-status` | Optional, once, only when East US 2 context changes the fix | Region-local plans `app-lab-cus` / `app-lab-eus2` | DR fixes Central US only; ops fixes its own copy |
| P1 HTTP trigger | DR · `regional-failover` | DR → `ops-status` | Once, owner only | Defers to an alert-owned thread (Step 0) | As S03 |
| DR readiness (daily, opt-in) | DR · `dr-readiness` | none | — | Scheduled (`-EnableReadinessSchedule`), read-only | Read-only report; drift fix needs approval |

#### In-region vs multi-region dedupe matrix

Layered guards, cheapest first: (1) alert design keeps each fault in its own alert family; (2) the shared in-region
test and Step 0 owner election in the prompts settle what still cross-fires; (3) a human can override in the thread.
Alert design: `dr-lab-api-unreachable-*` count only *no answer from the app* (`Status 0`, or a 5xx without the
backend's `x-app-version` header) — never app 5xx, 4xx or 429; `app-lab-orders-5xx-*` count only 5xx returned by the
backend (`BackendResponseCode >= 500`) and `-latency-*` only backend-answered calls, so a regional outage does not fire them.

| Scenario | Owner (one thread) | Other-class alerts that can still fire | Dedupe guard |
|---|---|---|---|
| S01 APIM outage, S02 Service Health, S05 full failure | DR · `regional-failover` (Step 0 owner alert) | None in-region (no backend-returned errors; restarts/replicas unaffected) | Step 0 election across `dr-lab-*`; ops shared test → regional (NSG deny / Service Health / peering) |
| S03 / P1 trigger | DR · `regional-failover` | Any `dr-lab-*` of the same event | P1 thread observes the alert-owned thread; Step 0b if East US 2 answers |
| S04 drift, S09 zone review | DR `dr-readiness` / ops chat | None | On demand / chat only; S09 has no A2A |
| S06 bad release, S08 throttling | Ops · `app-incident-investigator` | None (probe calls `listOrders`; app 5xx and 429 excluded from `dr-lab-*`; `/health/deep` green) | DR opens no incident |
| S07 latency | Ops · `app-incident-investigator` | `dr-lab-api-unreachable-*` only if latency ≥ ~8 s (probe 10 s timeout) | Gateway still answering, no platform signal → `regional-failover` Step 0b stands down; ops keeps it |
| S07 escalation (+ S01 deny) | DR · `regional-failover` | `app-lab-orders-latency-eus2` from before the deny | Ops shared test → regional (`chaos-*` deny) → handoff note, no A2A |
| Crash loop / replicas 0 (East US 2) | Ops · `app-incident-investigator` (`-restarts`/`-replicas-eus2`) | `dr-lab-api-unreachable-*`, `dr-lab-internet-origin-degraded` (APIM 500 without backend) | Step 0b: gateway answering + no platform signal → DR stands down; Front Door shifting internet to Central US is automatic and harmless |
| S10 identity | Ops · `app-incident-investigator` | None (`dr-lab-*` read only `internal`/`internet`; client rule ignores `Status 0`/5xx/429) | `regional-failover` ignores `app-lab-client-*` |
| Central US in-region (after failover) | DR · `app-incident-investigator-cus` | East US 2 `dr-lab-*` still fired (Service Health, origin degraded) | East US 2 alerts are not a stop signal; hands off only if Central US is unreachable or a failover/failback is < 30 min old |

## In-region vs regional incidents

Two agents only work if they never fight over the same incident. The lab draws one boundary and builds every signal
around it:

| The primary region is … | Example | Signals | Alerts | Owner | Action |
|---|---|---|---|---|---|
| **Unreachable** | S01, S05 | Probes `Status 0`, Front Door origin unhealthy, Service Health | `dr-lab-*` (Sev1/2) | `sre-dr-cus` → `regional-failover` | Fail **over around** the fault (DNS swap, Front Door origin, DR scale-up) |
| **Up but misbehaving** | S06–S08 | 5xx / p95 latency / 429 per operation in `ApiManagementGatewayLogs`; health probes green | `app-lab-orders-*-<region>` (Sev2/3) | region-local: `-eus2` → `sre-ops-eus2` · `app-incident-investigator`; `-cus` → `sre-dr-cus` · `app-incident-investigator-cus` | Fix **in place** (rollback, restart / scale out, remove a drifted policy) |
| **Healthy, at risk** | S09, S04 | Configuration review; S09 also watches the replica floor and restarts of `orders-api` | — (chat / on-demand readiness check); `app-lab-orders-replicas-*` / `-restarts-*` (Sev3) if the floor is breached | ops (zones) / DR (readiness) | Report; changes only on approval |
| **Fine, but a global dependency is broken** | S10 | Client-app probe fails at `AuthStage = token` (`AADSTS…`) or reports `SecretExpiresInDays ≤ 14`; managed-identity probes green in every region | `app-lab-client-*` (Sev2/3, tag `regionRole = global`, description `[global]`) | `sre-ops-eus2` → `app-incident-investigator` | Fix the **credential** (Key Vault rollback, proper rotation); failover cannot help |

Why the boundary holds by construction:

- **Health checks test liveness, not business behaviour.** Front Door, the App Gateway probe, the App Insights
  availability test and APIM's `/health/deep` only call the backend's `/healthz`, which the app never faults. A bad
  release, a slow backend or a gateway policy leaves them green — so a misbehaving region keeps its traffic.
- **The synthetic probe calls `GET /orders`** with a 10 s timeout. S06 and S08 only affect `getOrder`; S07 slows
  every call but stays under the timeout. `dr-lab-api-unreachable-*` keys on *no answer from the app* (`Status 0`, or
  a gateway 5xx without the backend's `x-app-version` header), not on latency, application errors or 429.
- **Different alert families, different response plans.** `dr-lab-*` rules feed `dr-lab-regional` on the DR agent;
  `app-lab-*-eus2` / `app-lab-client-*` feed `app-lab-eus2` on the ops agent and `app-lab-*-cus` feed `app-lab-cus` on the
  DR agent. The title filters do not overlap, so one alert never
  starts two investigations.
- **No duplicated regional triage.** The in-region rules count only backend-returned errors and backend-answered
  latency, so a regional event (S01, S05) does not fire them. Whatever still cross-fires (a crash loop or ≥ 8 s latency
  trips `dr-lab-*`) is settled by the shared in-region test: exactly one agent keeps the incident, the other posts a
  one-line handoff — no parallel triage, no A2A, no write.
- **A2A settles only the grey zone.** With no `dr-lab-*` alert visible but unclear probes, the ops investigator asks
  `dr-status` (read-only) once "is East US 2 a regional event?". If the answer is **yes** — e.g. latency turned into
  unreachability (S07 escalation variant) — it stops and leaves the incident to the DR agent.

<details open>
<summary><b>Diagram: In-region vs regional incidents</b> (click to collapse/expand)</summary>

```mermaid
flowchart TB
  SIG{What is failing?}
  SIG -->|No response: probes Status 0,<br/>Front Door origin down, Service Health| REG[dr-lab-* alert]
  SIG -->|Responses are wrong / slow / refused:<br/>5xx, p95, 429 in gateway logs; /healthz green| APP[app-lab-* alert]
  REG --> DRA[sre-dr-cus · regional-failover<br/>needs ≥ 2 independent signals]
  APP -->|-eus2| OPS[sre-ops-eus2 · app-incident-investigator]
  APP -->|-cus| CUS[sre-dr-cus · app-incident-investigator-cus<br/>fix in place in Central US]
  OPS -->|platform signal or gateway not answering: owned by DR, no A2A| HAND
  OPS -.grey zone only: A2A once to dr-status.-> DRA
  OPS -->|NO| FIX[Propose one in-place fix<br/>rollback · restart/scale · policy removal]
  OPS -->|YES| HAND[Stop, hand off to DR]
  DRA --> FO[Propose failover runbook]
```

</details>

Failing over for an in-region problem is the expensive wrong answer: it spends the DR posture and an hours-long
failback on something a one-line rollback fixes — and if the same release or configuration is in both regions, it does
not even help. The reverse is equally wrong: the ops agent never touches DNS, Front Door or the DR region.

**Global dependencies** are the third case. Some components are not regional at all: a failover keeps using the very
same instance, so it moves the outage instead of escaping it.

| Scope | Components in this lab | A failure is fixed by |
|---|---|---|
| Regional | APIM, App Gateway, Container Apps, DNS resolver inbound endpoint (one per region) | Failover (S01, S05) or an in-place fix (S06–S08) |
| Global, highly available by the platform | Microsoft Entra ID (one tenant: token endpoint, app registrations, credentials), Front Door, Private DNS zone | The platform; the lab can only detect it |
| Global, lab configuration | `orders-api` / `orders-client` app registrations, the client secret in Key Vault, the `validate-jwt` issuer / audience / role (identical in both APIMs) | A configuration fix — S10 |

S10 breaks the last row: the `orders-client` credential stops working, every region rejects the call the same way,
and the ops agent proves it with the client-app probe and fixes the credential. See
[scenario 10](scenarios/10-app-identity-failure.md).

**Zone loss** sits on this boundary too. If the primary region's components were zone-redundant, the loss of one
availability zone would stay invisible or in-region. In the default lab the network edge already is (App Gateway v2
and its Standard public IP are zone-redundant by platform default when no zones are pinned), but the rest is not
(Developer APIM, non-zone-redundant Container Apps environment), so a zone loss would surface as unreachability and
become a regional failover. S09 asks the ops agent to review this; the opt-in Terraform variable `zone_redundant`
makes the Container Apps environments zone-redundant (it recreates them); APIM zones need Premium. See
[scenario 09](scenarios/09-zone-resilience-review.md).

## Telemetry design

### Synthetic probe

`api-probe.timer` on the on-prem VM runs `/opt/lab/probe.sh` every 30 s. It obtains an API token from IMDS (the VM's
managed identity holds `Orders.Read`), calls both paths and sends one row per path to `ApiProbe_CL` through the Logs
Ingestion API (DCE + DCR) with the same identity — no secrets on the VM.

| Column | Example | Use |
|---|---|---|
| `Target` | `internal` / `internet` | path |
| `Status` | `200`, `0` (no HTTP response), `401`, `502` | success / failure class |
| `LatencyMs` | `85` | performance |
| `ApimRegion` | `East US 2` | which gateway served |
| `BackendRegion` | `eastus2` | which backend served |
| `AppVersion` | `1.0.0` | config drift (S04) |
| `ResolvedIp` | `10.10.1.4` | DNS state (internal path) |
| `Error` | `curl exit 28: …` | failure reason |

### Client-app probe (S10)

The probe above uses the VM's managed identity, and IMDS caches that token for up to 24 hours, so it cannot see a
broken app registration or client secret. A second unit, `client-probe.timer`, runs `/opt/lab/client-probe.sh` every
30 s (`probe_interval_seconds`) and exercises the client-credentials flow end to end, with a **fresh token every run**:

1. Read `orders-client-secret` from Key Vault (VM managed identity, *Key Vault Secrets User* on that one secret) and
   compute `SecretExpiresInDays` from the version's `exp`.
2. Request a token from `login.microsoftonline.com/<tenant>/oauth2/v2.0/token` as `drlab-orders-client-<s>`.
3. Call `GET /orders` through `api.contoso.internal` with that token.

It writes one `ApiProbe_CL` row per run with `Target = client-app` and two extra columns:

| Column | Example | Use |
|---|---|---|
| `AuthStage` | `keyvault` / `token` / `api` / `ok` | where the flow stopped |
| `SecretExpiresInDays` | `730`, `5`, `-1` (unknown) | credential hygiene |
| `Error` | `token: AADSTS7000215: Invalid client secret provided…` | prefixed with the failing stage |

The client-app rows never feed the `dr-lab-api-unreachable-*` rules (those filter `Target` `internal` / `internet`).

### Simulated Service Health

Real Service Health events cannot be generated on demand, so `SimulatedServiceHealth_CL` (same DCR) receives rows
posted by the scenario scripts (`TrackingId`, `Region`, `Services`, `Status`, `Severity`, `Title`, `Description`). A
real activity-log Service Health alert (`dr-lab-real-service-health`) is also deployed for East US 2, Central US and
Global.

### Alert rules

| Rule | Type | Condition | Severity |
|---|---|---|---|
| `dr-lab-api-unreachable-internal` | Log search | ≥50% of internal probes ≠ 200 in 5 min | Sev1 |
| `dr-lab-api-unreachable-internet` | Log search | ≥50% of internet probes ≠ 200 in 5 min | Sev2 |
| `dr-lab-service-health-eastus2` | Log search | Active row for `eastus2` in `SimulatedServiceHealth_CL` | Sev1 |
| `dr-lab-internet-origin-degraded` | Metric (Front Door) | `OriginHealthPercentage` < 90 by `Origin` | Sev2 |
| `dr-lab-probe-telemetry-missing` | Log search | `ApiProbe_CL` row count < 1 over 10 min (evaluated every 5 min) — the probe itself is down | Sev2 |
| `dr-lab-real-service-health` | Activity log | Real Service Health *Incident* events for East US 2, Central US and Global, all services (informational) | — |
| `avail-internet-health` | Availability test (App Insights) | `https://<afd-host>/health/deep` every 300 s from 4 US locations | — |
| `app-lab-orders-5xx-<eus2\|cus>` | Log search (`ApiManagementGatewayLogs`, one APIM) | `Total >= 20` and `>= 10` responses `>= 500` and error ratio `>= 5 %` | Sev2 |
| `app-lab-orders-latency-<eus2\|cus>` | Log search (same) | `Total >= 20` and p95 `TotalTime > 1000` ms | Sev3 |
| `app-lab-orders-throttled-<eus2\|cus>` | Log search (same) | `>= 10` responses with `429` | Sev3 |
| `app-lab-orders-restarts-<eus2\|cus>` | Metric (`orders-api` Container App) | `RestartCount` (max) `> 2` in 15 min: a replica is crash-looping | Sev3 |
| `app-lab-orders-replicas-eus2` | Metric (primary `orders-api` Container App) | `Replicas` (max) `< 1` for 15 min: below the configured floor. Primary only — the DR copy is pilot light (min 0) by design | Sev3 |
| `app-lab-client-auth-failures` | Log search (`ApiProbe_CL`, `Target = client-app`) | ≥ 3 and ≥ 50 % of client-app runs in 5 min rejected on a credential error (`keyvault`/`token` 4xx except 429, `api` 401/403; `Status 0`/5xx excluded), every 1 min; result carries `AuthStage` and an `Error` sample | Sev2 |
| `app-lab-client-secret-expiring` | Log search (same) | `min(SecretExpiresInDays) <= 14` over 15 min (every 5 min), `-1` ignored | Sev3 |

The six log-search `app-lab-*` rules (three per region, in `rg-drlab-global`, tag `owner = sre-ops`) filter on
`ApiId == "orders-api"`, evaluate every 5 minutes over a 10-minute window and auto-mitigate. The `Total >= 20` floor
keeps the 30-second probe alone from tripping them, so the in-region scenarios start a small load generator on the
probe VM (`lab-load`, ~2 calls/s). Expect them 5–12 minutes after a fault (gateway-log ingestion plus evaluation).

The three metric rules (`azurerm_monitor_metric_alert.inregion_aca`, same resource group and tag) watch the
`orders-api` Container App itself — the resilience signals behind S09: is the floor of warm replicas actually running,
and is any replica restarting? Both are silent at baseline (`RestartCount` 0, `Replicas` = `minReplicas`); none of the
S06–S08 faults restart or remove replicas, so they never double-fire with the gateway-log rules. Same title prefix, so
the owning region's plan picks them up (`app-lab-eus2` on the ops agent, `app-lab-cus` on the DR agent) and the DR agent's
`dr-lab-regional` plan ignores them.

The two identity rules (`azurerm_monitor_scheduled_query_rules_alert_v2.identity`, S10) are tagged `owner = sre-ops`,
`regionRole = global` and their descriptions start with `[global]`, so the ops agent knows before its first query that
a failover cannot help. They auto-mitigate and match the ops agent's `app-lab-eus2` plan.

`dr-lab-probe-telemetry-missing` exists so that a silent probe is never mistaken for a healthy API. The DR agent treats
it as a monitoring blind spot (check the VM and use the diagnostic logs), never as a failover signal.

### Diagnostic logs

Diagnostic settings stream platform logs into the same workspace so the agents can correlate the probe with what the
gateways saw:

| Source | Setting | Table(s) |
|---|---|---|
| APIM (both) | `GatewayLogs`, resource-specific | `ApiManagementGatewayLogs` |
| App Gateway (both) | `allLogs`, resource-specific | `AGWAccessLogs`, `AGWPerformanceLogs`, `AGWFirewallLogs` (WAF_v2 only). Backend health is a metric (`UnhealthyHostCount`) and `az network application-gateway show-backend-health`, not a log |
| Front Door | `allLogs` | `AzureDiagnostics` with `Category` `FrontDoorAccessLog` / `FrontDoorHealthProbeLog` |
| Container Apps environments | workspace binding | `ContainerAppConsoleLogs_CL`, `ContainerAppSystemLogs_CL` (Log Analytics destination) |

All settings also send `AllMetrics`. First rows take 5–15 minutes after deployment.

### Workbook

`infra/terraform/workbook.tf` deploys the Azure Monitor workbook **DR Lab — Regional Failover** into `rg-drlab-global`
(content in `infra/terraform/files/workbook.json`, output `workbook_url`). It combines `ApiProbe_CL`, the diagnostic
tables above, Resource Graph (`dr-lab-*` alerts, Chaos executions, resource changes) and the activity log (private
DNS record writes, Front Door origin updates) into one view: who serves traffic now, serving region over time, a
failover timeline with the RTO per incident, and per-region component health. Section **6. In-region health**
covers the S06–S09 story: Orders API 5xx rate, p95 total vs backend time and 429s per region and operation, the
running `orders-api` revision and `APP_VERSION`, replicas and restarts, `app-lab-*` alert history and the live zone
posture from Resource Graph. See [WORKBOOK.md](WORKBOOK.md).

The DR agent's Azure Monitor incident platform picks up every fired `dr-lab-*` Sev1/Sev2 alert through the response
plan `dr-lab-regional` (title contains `dr-lab-`), handled by `regional-failover`. Each alert rule opens its own
thread (the merge window only joins re-fires of the same rule); the subagent's Step 0 elects one owner per regional
event from live alert state so only one thread runs the runbook (a P1 or chat thread defers to an alert-owned thread).
In-region Sev2/Sev3 alerts are region-local: `app-lab-eus2` on the ops agent (`app-lab-orders-*-eus2` and the global
`app-lab-client-*`, handled by `app-incident-investigator`) and `app-lab-cus` on the DR agent (`app-lab-orders-*-cus`,
handled by `app-incident-investigator-cus`); both Review mode, one automated investigation attempt, 1-hour merge window. All plans are defined in
[`sre-agent/incident-filters.json`](../sre-agent/incident-filters.json).

## Fault injection paths

| Scenario | Fault | Mechanism | Primary signal |
|---|---|---|---|
| S01 | Primary APIM unreachable | Chaos Studio NSG fault: `chaos-deny-apim-clients` (prio 100) on `nsg-drlab-apim-eus2`, sources 10.0.0.0/16 + 10.10.6.0/24, 30 min | Internal probe `Status=0`; AFD origin agw-eus2 unhealthy |
| S02 | Service Health advisory | Row in `SimulatedServiceHealth_CL` (Advisory, Active, eastus2) | `dr-lab-service-health-eastus2` |
| S03 | Major incident P1 | POST to the DR agent's HTTP trigger with an ITSM-style payload | HTTP trigger thread |
| S04 | DR config drift | `APP_VERSION` of DR differs from primary | On-demand readiness check (daily task opt-in) |
| S05 | Full East US 2 failure | S01 + on-prem↔eus2 peering disabled + `s05-deny-frontdoor` on `nsg-drlab-agw-eus2` + Service Health incident; ops agent loss narrated, or simulated with `inject.ps1 -OpsAgentDown` (A2A link disabled) | All of the above |
| S06 | Bad release | Primary orders-api: `APP_VERSION=1.4.0`, `FAULT_ERROR_RATE=0.4` (new revision); ~40 % HTTP 500 on `getOrder`; `/healthz` untouched; + `lab-load` | `app-lab-orders-5xx-eus2` |
| S07 | Latency degradation | Primary orders-api: `FAULT_LATENCY_MS=2000` (±20 % jitter on `/orders*`); + `lab-load` | `app-lab-orders-latency-eus2` |
| S08 | APIM throttling (drift) | Out-of-band operation policy on primary `getOrder`: `rate-limit-by-key` 5 / 60 s keyed on client IP (not in Terraform); + `lab-load` | `app-lab-orders-throttled-eus2` |
| S09 | Zone resilience review | None — chat prompt to the ops agent | Agent answer vs `verify.ps1` (`Get-ZonePosture`) |
| S10 | App registration failure (global) | `BadRotation`: wrong value written as the newest version of `orders-client-secret`; `Expiring`: same value, `exp` in 1–14 days; `CredentialRevoked` (CLI only): `lab-client-credentials` deleted from the Entra app. New versions tagged `lab-scenario=s10` | `app-lab-client-auth-failures` / `app-lab-client-secret-expiring` |

The in-region fault switches live in the sample app (`apps/orders-api/server.js`): `FAULT_ERROR_RATE` (0–1, `getOrder`
only) and `FAULT_LATENCY_MS` (all `/orders*`). They default to off and `/healthz` ignores both. `scripts/reset-lab.ps1`
enforces that no `FAULT_*` variable is left on the primary app and that `lab-load` is stopped.

## Identity and TLS

- **API identity:** Entra app `drlab-orders-api-<s>` exposes app role `Orders.Read`, v2 tokens, identifier URI
  `api://<client id>`. Both APIMs validate the same audience/issuer, so clients keep their token across regions.
- **Callers:** the on-prem VM's managed identity (probe) and `drlab-orders-client-<s>` (client credentials, used by
  the client-app probe and by `scripts\call-api.ps1` for the internet path). Its secret is stored in Key Vault as
  `orders-client-secret` (content type `entra-client-secret;appId=<client id>`, expiry = the Entra credential's end
  date); the VM reads it with *Key Vault Secrets User* scoped to that one secret.
- **Identity is global.** One Entra tenant issues every token and both APIMs run the same `validate-jwt` (same
  issuers, audiences and `Orders.Read` role), so an identity failure hits both regions at once and is never a failover
  trigger (S10).
- **TLS:** one self-signed certificate (`CN=api.contoso.internal`) generated in Key Vault, bound to both gateways;
  the on-prem VM and the App Gateways trust its PEM. Front Door presents its own managed certificate to internet clients.
- **Agents:** each agent has a user-assigned identity (actions) and a system-assigned identity (agent infrastructure,
  A2A caller identity). Read roles by default; `scripts\enable-sre-remediation.ps1` adds the narrow write roles.

## Design decisions

| Decision | Why | Alternative |
|---|---|---|
| Two independent APIM instances | Region-isolated failure domains; Developer SKU; matches many enterprise estates | APIM Premium multi-region (gateway per region, shared control plane in the primary) |
| DNS-based internal failover with TTL 30 | Works with any on-prem client, no agent on clients; control plane (private DNS) is global | Traffic Manager (public DNS only), client-side retry lists |
| Resolver inbound endpoints in both regions | Name resolution survives a regional outage | Single resolver (single point of failure) |
| **App Gateway in front of internal APIM** | Internal APIM has no public endpoint, and **Front Door Private Link origins do not support VNet-injected APIM**; App Gateway is the supported public → private bridge | APIM external mode (public gateway), APIM Premium v2 with Private Link (different networking model) |
| HTTP between Front Door and App Gateway | Keeps the lab free of public certificates; origin locked to our profile by NSG service tag + `X-Azure-FDID` policy check | HTTPS with a public certificate + WAF_v2 (production, see [SECURITY.md](SECURITY.md)) |
| Deep health probe `/health/deep` | Origin health reflects gateway **and** backend, so a dead regional backend also moves internet traffic | Gateway-only `/status-0123456789abcdef` (misses backend loss) |
| Front Door health-probe failover **and** failback; no runbook origin toggle | Reacts in ≈ 1 min both ways; origin enable/disable is a config change that took ≈ 12 min to propagate and caused a flap | Runbook pins internet to DR (`failover.ps1 -ForceFrontDoor`) for region-pinned writable data |
| Pilot-light DR backend | Near-zero idle cost; warm-up is step 1 of the runbook | Warm standby (min 1) |
| DR agent in the DR region | Orchestration survives the event it handles | One agent in the primary region |
| Terraform `ignore_changes` on the DNS record values, APIM `sku_name`, Container App min replicas / env, on-prem peering access and Front Door origin `enabled` | An out-of-band failover is not reverted by the next apply | Make Terraform the failover tool (slow, needs the state backend to survive) |

## Deliberately lab-sized

Developer-SKU APIM (no SLA, one unit), Standard Front Door without WAF, HTTP between Front Door and App Gateway,
self-signed certificate, one probe VM, stateless sample API (RPO 0), no availability-zone redundancy by default
(`zone_redundant = false`; see [scenario 09](scenarios/09-zone-resilience-review.md)). Production guidance is in the
"Lab shortcuts vs production" section of [SECURITY.md](SECURITY.md#lab-shortcuts-vs-production) and in [COST.md](COST.md).

## Extensibility

- **Stateful backend:** add Azure SQL failover groups or Cosmos DB multi-region and extend `regional-failover` with
  a data-tier step and an RPO check.
- **ServiceNow:** connect the ops agent to ServiceNow as its incident platform; point the ITSM major-incident
  webhook at `major-incident-p1`.
- **More regions / active-active:** add origins to `og-apim` with equal priority and weights; for internal clients
  use multiple A records or a GSLB appliance.
- **Automated remediation:** switch the DR response plan to Autonomous only for the read-only/verify parts; keep
  DNS changes approval-gated.
