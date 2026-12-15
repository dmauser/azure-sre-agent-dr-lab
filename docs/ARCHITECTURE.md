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

```mermaid
flowchart LR
  subgraph ONPREM["Simulated on-premises · West US 3 · rg-drlab-onprem"]
    VM["vm-drlab-onprem<br/>Ubuntu · systemd-resolved<br/>api-probe.timer (30 s)"]
  end

  subgraph GLOBAL["Global · rg-drlab-global (Central US)"]
    PDNS[("Private DNS zone<br/>contoso.internal<br/>api → active IP (TTL 30)<br/>api-eus2 / api-cus")]
    AFD["Azure Front Door Standard<br/>og-apim: agw-eus2 (P1), agw-cus (P2)"]
    LAW[("Log Analytics<br/>ApiProbe_CL<br/>SimulatedServiceHealth_CL")]
    AI["App Insights<br/>avail-internet-health"]
    KV["Key Vault<br/>api-gateway-tls"]
    ALR["Alert rules dr-lab-*"]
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

  ENTRA["Microsoft Entra ID<br/>orders-api app (Orders.Read)"]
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
  AI --> ALR
  OPS <-. "A2A (read-only)" .-> DR
  CHAOS -. "deny rule" .-> APIM1
  KV -. "TLS cert" .-> APIM1 & APIM2
```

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

### Internet path

![Internet flow](images/internet-flow.svg)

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
  alt agw-eus2 healthy and enabled
    F->>G1: HTTP :80 (source = AzureFrontDoor.Backend, X-Azure-FDID = profile id)
    G1->>A1: HTTPS, host api.contoso.internal
    A1->>A1: check X-Azure-FDID, validate-jwt
    A1-->>U: 200, x-apim-region: East US 2
  else agw-eus2 unhealthy (deep probe failures) or disabled by the failover runbook
    F->>G2: HTTP :80
    G2->>A2: HTTPS, host api.contoso.internal
    A2-->>U: 200, x-apim-region: Central US
  end
```

Front Door's health-probe sample size is 4 with 2 successes required, so a dead primary gateway **or backend** is
detected in roughly 30–60 seconds. Failback is deliberately dampened: a recovered origin receives traffic again only
after the **10-minute restore delay** of the origin group, and not at all while the failover runbook has disabled
`agw-eus2` (see below).

## Failover and failback

![Failover sequence](images/failover-sequence.svg)

| Path | Mechanism | Who acts | Typical time |
|---|---|---|---|
| Internet | Front Door priority routing on origin health (deep probe) | Platform (automatic); DR agent verifies | 30–90 s |
| Internal | Private DNS A record `api` → DR APIM IP | DR agent proposes, human approves each step (or `./scripts/failover.ps1`) | ≈ 3 min hands-on + TTL 30 s |
| Split-brain guard | Front Door origin `agw-eus2` → `Disabled` after the internal swap; re-enabled during failback | Same runbook / script | seconds |
| Optional | DR APIM Developer → Premium | Human decision (`-PromoteApim`) | 30–60+ min |

**Why the origin toggle?** Without it, East US 2 recovering would pull internet traffic back after the 10-minute
restore delay while internal clients stay on Central US until a human fails back — two regions serving at once
(split-brain). Disabling `agw-eus2` on failover pins both paths to Central US; failback swaps DNS back and re-enables
the origin, so both paths return together. Terraform ignores `enabled` on the origins (`ignore_changes = [enabled]`), so an apply does not undo the toggle.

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
  F4 --> F5[5 · Disable AFD origin agw-eus2<br/>approval · no split-brain]
  F5 --> R[Report + comms template]
  R --> FB{Primary healthy 15 min<br/>and failback requested?}
  FB -- yes --> G1[DNS back to primary IP ·<br/>re-enable agw-eus2 · verify 5 min]
  G1 --> G2[DR min replicas → 0 · demote APIM if promoted]
```

### Internal failover, step by step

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
  H-->>DR: approve step 4
  DR->>F: az afd origin update --origin-name agw-eus2 --enabled-state Disabled
  DR->>H: report (timeline, actions, failback criteria)
```

Failback is the same sequence in reverse (DNS first, then re-enable `agw-eus2`, then DR back to 0 replicas) and is only
proposed after the primary has been healthy for 15 minutes. `scripts\failover.ps1` and `scripts\failback.ps1` implement
the identical steps for humans (break-glass), with `-WhatIf` support.

## Azure SRE Agent placement and A2A

![SRE agent topology](images/sre-agent-topology.svg)

| | `sre-ops-eus2` | `sre-dr-cus` |
|---|---|---|
| Region / RG | East US 2 / `rg-drlab-primary-eus2` | Central US / `rg-drlab-dr-cus` |
| Purpose | Application incidents (5xx, latency, revisions, config) | Regional events, failover/failback, DR readiness |
| Trigger sources | Chat (production: ServiceNow incident platform); A2A from DR (optional) | Azure Monitor alerts `dr-lab-*` (Sev1/Sev2), HTTP trigger `major-incident-p1`, scheduled task `dr-readiness-daily`, A2A handler `dr-status` |
| Subagents | `app-incident-investigator` | `regional-failover`, `dr-readiness`, `dr-status` |
| Mode | Review | Review |
| Azure access | Reader, Monitoring Reader, Log Analytics Reader on all four RGs (write roles opt-in) | same |
| Network | public | VNet-integrated into `snet-sre-agent` (egress only) |

**Why the DR agent is in the DR region.** An agent is a regional resource. If the orchestrator of a regional
failover lived in the region that failed, the failover would depend on the thing that is broken. `sre-dr-cus`, its
user-assigned identity, the alert rules it subscribes to, the Log Analytics workspace it queries and the DNS zone it
changes are all outside East US 2. The triggers of the two agents never overlap, so the same alert never starts
two investigations.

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
  DR-)OPS: A2A (RemoteAgent): "app errors / recent changes in East US 2?"
  OPS--xDR: no answer (agent unavailable)
  DR->>DR: record "ops agent unreachable" as an extra regional signal
  DR->>H: Regional event, high confidence → runbook (warm DR, smoke test, DNS swap)
  H-->>DR: approve each step
  DR->>H: Mitigated: internal + internet served by Central US
  Note over DR,OPS: Normal times: OPS asks DR "is this regional?" via the dr-status handler (read-only)
```

A2A rules: the receiving agent decides which subagent handles incoming requests (`dr-status` is read-only), the
caller gets the `RemoteAgent` tool, requests are one hop only, and incoming A2A work never performs writes. A2A
connections are created in the portal (see [AZURE-SRE-AGENT-SETUP.md](AZURE-SRE-AGENT-SETUP.md)).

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
failover timeline with the RTO per incident, and per-region component health. See [WORKBOOK.md](WORKBOOK.md).

The DR agent's Azure Monitor incident platform picks up every fired `dr-lab-*` Sev1/Sev2 alert through the response
plan `dr-lab-regional` (title contains `dr-lab-`), handled by `regional-failover`.

## Fault injection paths

| Scenario | Fault | Mechanism | Primary signal |
|---|---|---|---|
| S01 | Primary APIM unreachable | Chaos Studio NSG fault: `chaos-deny-apim-clients` (prio 100) on `nsg-drlab-apim-eus2`, sources 10.0.0.0/16 + 10.10.6.0/24, 30 min | Internal probe `Status=0`; AFD origin agw-eus2 unhealthy |
| S02 | Service Health advisory | Row in `SimulatedServiceHealth_CL` (Advisory, Active, eastus2) | `dr-lab-service-health-eastus2` |
| S03 | Major incident P1 | POST to the DR agent's HTTP trigger with an ITSM-style payload | HTTP trigger thread |
| S04 | DR config drift | `APP_VERSION` of DR differs from primary | Daily readiness task |
| S05 | Full East US 2 failure | S01 + on-prem↔eus2 peering disabled + `s05-deny-frontdoor` on `nsg-drlab-agw-eus2` + Service Health incident; ops agent narrated as unavailable | All of the above |

## Identity and TLS

- **API identity:** Entra app `drlab-orders-api-<s>` exposes app role `Orders.Read`, v2 tokens, identifier URI
  `api://<client id>`. Both APIMs validate the same audience/issuer, so clients keep their token across regions.
- **Callers:** the on-prem VM's managed identity (probe) and `drlab-orders-client-<s>` (client credentials, used by
  `scripts\call-api.ps1` for the internet path).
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
| 10-min restore delay + runbook origin toggle | Prevents flapping and internet/internal split-brain on recovery | Immediate automatic failback |
| Pilot-light DR backend | Near-zero idle cost; warm-up is step 1 of the runbook | Warm standby (min 1) |
| DR agent in the DR region | Orchestration survives the event it handles | One agent in the primary region |
| Terraform `ignore_changes` on the DNS record values, APIM `sku_name`, Container App min replicas / env, on-prem peering access and Front Door origin `enabled` | An out-of-band failover is not reverted by the next apply | Make Terraform the failover tool (slow, needs the state backend to survive) |

## Deliberately lab-sized

Developer-SKU APIM (no SLA, one unit), Standard Front Door without WAF, HTTP between Front Door and App Gateway,
self-signed certificate, one probe VM, stateless sample API (RPO 0). Production guidance is in the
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
