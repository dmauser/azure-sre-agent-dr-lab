# Cost

> Pay-as-you-go **retail list prices in USD** from the Azure Retail Prices API, retrieved **2026-12-14**, for
> the default deployment (`Developer_1` APIM ×2, `Standard_v2` App Gateway ×2, Front Door Standard, `Standard_B2s`
> VM, two SRE Agents, Chaos Studio). No EA/MCA discounts, Dev/Test pricing or tax. Validate with the
> [Azure pricing calculator](https://azure.microsoft.com/pricing/calculator/) for your agreement before committing.

## Contents

- [Summary](#summary)
- [Top cost drivers](#top-cost-drivers)
- [Component breakdown](#component-breakdown)
- [Azure SRE Agent](#azure-sre-agent)
- [How to minimise cost](#how-to-minimise-cost)
- [Production deltas](#production-deltas)
- [Checking actual spend](#checking-actual-spend)

## Summary

| Scenario | Cost |
|---|---:|
| **Hourly run-rate while deployed** | **≈ US$2.24 / hour** |
| **Monthly, left running 24×7 (730 h)** | **≈ US$1,672 / month** |
| **Per demo day** (8 h deployed + 2 chaos runs + ~150 AAU of agent work) | **≈ US$39 / day** |

> **The cheapest lab is a destroyed lab.** Deploy the evening before (APIM takes 45–90 min), run the demo, then
> `./scripts/destroy-lab.ps1`. Leaving it up overnight costs ≈ US$54/day.

## Top cost drivers

Three items make up ~77 % of the monthly total:

| Driver | Monthly | Why it is there | Note |
|---|---:|---|---|
| **2 Azure SRE Agents — always-on flow** (4 AAU/agent-hour × $0.10) | **$584** | `sre-ops-eus2` + `sre-dr-cus` | Billed from creation **until the agent is deleted** — stopping does *not* stop it |
| **2 DNS Private Resolver inbound endpoints** ($180 each) | **$360** | On-prem resolution of `api.contoso.internal` in both regions | Fixed monthly fee regardless of queries |
| **2 Application Gateways Standard_v2** (fixed + CUs) | **$337** | Internet path: Front Door → AGW → internal APIM | Fixed $0.20/h (eus2) and $0.246/h (cus) even at 0 capacity units |

<details open>
<summary><b>Diagram: Top cost drivers</b> (click to collapse/expand)</summary>

```mermaid
pie showData
    title Monthly cost (USD, 24x7)
    "SRE Agents always-on" : 584
    "DNS Resolver endpoints" : 360
    "App Gateways" : 337
    "Log Analytics + monitoring" : 141
    "APIM Developer x2" : 96
    "SRE Agent active flow" : 50
    "Front Door" : 35
    "Other (VM, ACA, IPs, DNS, chaos)" : 69
```

</details>

## Component breakdown

| Area | Component | Unit price | Assumption | Hourly | Monthly | Demo day |
|---|---|---|---|---:|---:|---:|
| Regional | APIM Developer_1 internal — East US 2 | $0.0658/unit-h | 1 unit | $0.066 | $48.03 | $0.53 |
| Regional | APIM Developer_1 internal — Central US | $0.0658/unit-h | 1 unit | $0.066 | $48.03 | $0.53 |
| Regional | App Gateway Standard_v2 fixed — East US 2 | $0.20/h | 1 | $0.200 | $146.00 | $1.60 |
| Regional | App Gateway Standard_v2 fixed — Central US | $0.246/h | 1 | $0.246 | $179.58 | $1.97 |
| Regional | App Gateway capacity units | $0.008/CU-h | ~1 CU avg each | $0.016 | $11.68 | $0.13 |
| Regional | Public IP Standard (AGW ×2, APIM mgmt ×2) | $0.005/h | 4 | $0.020 | $14.60 | $0.16 |
| Regional | Container Apps — orders-api primary | $0.000024/vCPU-s, $0.000003/GiB-s | 0.25 vCPU / 0.5 GiB, 1 replica, after free grant | $0.027 | $14.31 | $0.22 |
| Regional | Container Apps — orders-api DR | same | min replicas 0 until failover | $0 | $0 | $0 |
| Regional | **DNS Private Resolver inbound endpoint** | $180/endpoint-month | 2 | $0.493 | **$360.00** | $3.95 |
| Regional | Private DNS zones | $0.50/zone-month | 3 | $0.002 | $1.50 | $0.02 |
| Global | Front Door Standard base fee | $35/month | 1 | $0.048 | $35.00 | $0.38 |
| Global | Front Door requests + transfer | $0.009/10K, $0.0825/GB | ~0.15 M req | — | $0.15 | — |
| Global | Log Analytics ingestion (workspace + App Insights + custom tables) | $2.76/GB after 5 GB free | 1.5 GB/day | $0.173 | $112.12 | $1.38 |
| Global | App Insights standard availability test | $0.00056/execution | 4 locations / 5 min | $0.027 | $19.62 | $0.22 |
| Global | Log search alerts (1-min frequency) | $3/rule-month | 3 | $0.012 | $9.00 | $0.10 |
| Global | Metric alert, activity log alert, DCE/DCR, Key Vault | free / negligible | — | — | $0.03 | — |
| Global | Global VNet peering | $0.035/GB each way | ~2 GB | — | $0.14 | — |
| On-prem sim | VM Standard_B2s Linux (West US 3) | $0.0416/h | 1 | $0.042 | $30.37 | $0.33 |
| On-prem sim | OS disk Standard HDD S4 | $1.536/month | 1 | $0.002 | $1.54 | $0.02 |
| SRE Agent | **Always-on flow ×2** | 4 AAU/agent-h × $0.10 | 2 agents | $0.800 | **$584.00** | $6.40 |
| SRE Agent | Active flow (token-metered) | $0.10/AAU | 500 AAU/mo; 150 AAU per demo day | — | $50.00 | $15.00 |
| Chaos | Chaos Studio NSG fault, 30 min | $0.10/action-minute | 2 runs | — | $6.00 | $6.00 |
| | **Total** | | | **$2.24** | **$1,671.71** | **$38.92** |

Subtotals (monthly / demo day): Regional $823.74 / $9.09 · Global $176.07 / $2.08 · On-prem sim $31.90 / $0.35 ·
SRE Agents $634.00 / $21.40 · Chaos $6.00 / $6.00.

Notes:

- **Container Apps**: the monthly figure applies the per-subscription free grant; at the idle rate the primary
  replica drops to ≈ $4/month. No environment-management charge applies (no private endpoint/Dedicated profile).
  The DR app is pilot light (min 0), but the deep health probe (`/health/deep`, called by Front Door POPs and the
  DR App Gateway) keeps it warm in practice — budget up to ≈ $14/month extra (same as the primary replica).
- **Log Analytics**: 1.5 GB/day is a midpoint (range $80–$140/month). A one-day lab fits in the 5 GB free tier.
  Diagnostic settings (APIM gateway, App Gateway, Front Door, Container Apps logs) sit inside the upper end of that
  range; Front Door health-probe and access logs grow with probe frequency — drop those categories to save ingestion.
- **Alerts**: the log alerts evaluate every minute (`PT1M`); at 5 minutes they would cost $1.50 each.
  `dr-lab-probe-telemetry-missing` evaluates every 5 minutes (≈ $1.50/month). The six in-region rules
  (`app-lab-orders-{5xx,latency,throttled}-{eus2,cus}`, scenarios S06–S08) evaluate every 5 minutes: ≈ $9/month in
  total, not included in the totals above.
- **In-region load generator** (S06–S08): a transient systemd unit (`lab-load`) on the existing probe VM making ~2
  calls/s for 30 minutes per scenario. No new resources; the extra APIM/Container Apps requests and gateway-log
  ingestion (a few MB per run) are negligible.
- **S10 client-app probe and identity alerts**: negligible, ≈ **$5/month** in total and not included above. The probe
  reads one Key Vault secret every 30 s (≈ 88,000 operations/month at $0.03 per 10,000 ≈ $0.26), writes a small
  `ApiProbe_CL` row per run (≈ 1.5 MB/day), and adds two log alerts: `app-lab-client-auth-failures` (1-min, ≈ $3/month)
  and `app-lab-client-secret-expiring` (5-min, ≈ $1.50/month). Entra token requests and the role assignments are free;
  injecting S10 only adds a Key Vault secret version.
- **APIM Premium promotion** (optional step of the failover runbook): Premium unit $3.829/hour while promoted.
- Internet ingress (`-SkipInternet` removes it): AGW ×2 + 2 public IPs + Front Door + availability test ≈ **$399/month**.

### Scenario Controller

The web console ([CONTROLLER.md](CONTROLLER.md)) is **not** included in the totals above. It adds ≈ **$1.5/day**
(≈ $45/month); `-SkipController` removes it.

| Component | Unit price | Assumption | Hourly | Monthly | Demo day |
|---|---|---|---:|---:|---:|
| Container App `ca-<prefix>-controller` (Central US) | $0.000024/vCPU-s, $0.000003/GiB-s | 0.5 vCPU / 1 GiB, 1 replica always active (it polls Azure), no free grant left | $0.054 | $39.42 | $0.43 |
| Container Registry Basic | $0.1666/day | 1 | $0.007 | $5.00 | $0.06 |
| Log Analytics (container logs) | $2.76/GB | < 15 MB/day | — | ≈ $1 | — |
| Container Apps environment (consumption), identity, Entra app | free | — | — | $0 | — |
| **Total** | | | **$0.061** | **≈ $45** | **≈ $0.50** |

## Azure SRE Agent

| Flow | How it is billed | Lab |
|---|---|---|
| **Always-on** | **4 AAU per agent-hour** from creation until deletion | 2 × 4 × 730 × $0.10 = **$584/month** |
| **Active** | Token-metered AAU per model while the agent works | ~500 AAU/month baseline (chats + scenario runs; no recurring task by default) |

Typical active-flow consumption (Microsoft Learn examples):

| Activity | AAU | US$ |
|---|---:|---:|
| Quick question in chat | 1.3–3.8 | $0.13–0.38 |
| Incident investigation (one scenario alert) | 11.7–35.3 | $1.17–3.53 |
| Investigation + approved remediation (failover) | 30–87 | $3.00–8.70 |
| `dr-readiness` check on demand (chat / `ask-agent.ps1`) | ~5–15 per run | $0.50–1.50 per run |
| Daily `dr-readiness-daily` task (opt-in, `-EnableReadinessSchedule`) | ~5–15 per run | ~$15–45/month if enabled; $0 by default |

Guard-rails configured or recommended by the lab:

- one automated investigation per incident (`maxAutomatedInvestigationAttempts: 1`);
- only `dr-lab-*` Sev1/Sev2 and the Central US in-region `app-lab-orders-*-cus` Sev2/Sev3 alerts reach the DR agent,
  and only the East US 2 `app-lab-orders-*-eus2` and global `app-lab-client-*` Sev2/Sev3 alerts reach the ops agent
  (one response plan per alert name, also one automated investigation per incident, 1-hour merge window; the `-cus`
  alerts only fire while Central US carries traffic);
- no recurring schedule by default: the daily readiness task (13:00 UTC) is opt-in with
  `configure-sre-agent.ps1 -EnableReadinessSchedule`; run the `dr-readiness` check on demand instead;
- **set the monthly active-flow limit** to the minimum (500 AAU) for a lab — portal step in
  [AZURE-SRE-AGENT-SETUP.md](AZURE-SRE-AGENT-SETUP.md#4c-monthly-agent-unit-limit);
- there are no free or Dev/Test AAUs; a trial that waives the always-on charge exists for new customers
  (<https://aka.ms/sre-agent-trial>).

Sources: <https://learn.microsoft.com/azure/sre-agent/pricing-billing>, <https://azure.microsoft.com/pricing/details/sre-agent/>.

## How to minimise cost

| Action | Saving | Caveat |
|---|---|---|
| **Destroy after the demo** — `./scripts/destroy-lab.ps1` | everything → $0 (vs ≈ $54/day idle) | APIM internal takes 45–90 min to create: deploy the evening before. Key Vault/APIM soft-delete are purged by the script. |
| **Delete the SRE Agents when not demoing** — `./scripts/deploy.ps1 -SkipSreAgents` | **$584/month** ($0.80/h) | Stopping does *not* stop always-on billing — only deletion. Re-run `configure-sre-agent.ps1` and the portal A2A/VNet steps after re-creating. |
| **Remove the DNS Private Resolvers between demos** | **$360/month** | On-prem resolution of `api.contoso.internal` depends on them; `terraform apply` re-creates them in minutes. |
| **`-SkipInternet`** when the internet path is not part of the demo | ≈ **$399/month** | Removes the Front Door → App Gateway story (S01 internet half, S05). The AGW fixed fee is billed even at 0 capacity units. |
| Deallocate the on-prem VM when idle | $30/month | The probe stops, so alerts go quiet. |
| Lower probe frequency / set a Log Analytics daily cap | ≈ $83/month per GB/day | Slower and noisier detection. |
| Log alerts at 5-min frequency | $4.50/month | Detection up to 5 min slower. |
| Keep DR Container App at `min_replicas = 0` (default) | ≈ $14/month | Cold start (30–60 s) during failover — the runbook scales it up first. |
| `-SkipChaos` | $6 per 2 runs | S01 uses the scripted NSG rule instead. |
| `-SkipController` | ≈ $45/month | No Scenario Controller web console; use `watch-lab.ps1` and the workbook instead. |
| Do not run the APIM Premium promotion live | $3.83/hour while promoted (+30–45 min) | Mention it, demo the DNS-based failover. |

## Production deltas

What changes when the pattern goes to production (monthly, 730 h):

| Change | Lab | Production | Delta | Notes |
|---|---:|---:|---:|---|
| **APIM Premium multi-region** (eus2 primary + cus additional region, 1 unit each) replacing 2× Developer | $96 | **$5,590** | **+$5,494** | Developer has no SLA and no multi-region; the dominant production cost |
| APIM Premium zone-redundant (2 units per region) | $96 | $11,181 | +$11,085 | Size units to traffic |
| (Alternative) APIM Premium v2 primary + secondary-region unit | $96 | $4,200 | +$4,104 | Confirm Premium v2 multi-region / VNet-injection support for your design |
| **App Gateway WAF_v2**, min capacity 2 per region | $337 | $628 | +$291 | WAF on the regional entry points |
| **Front Door Premium** (managed WAF rules, bot protection, Private Link origins) | $35 | $330 + $0.015/10K req | +$295 | |
| Zone-redundant Container Apps, both regions warm (3 replicas each) | $14 | $113 | +$99 | Real apps will need more vCPU/memory |
| SRE Agents (keep 2 for region-independent DR orchestration) | $634 | $584 + active flow by incident volume | varies | One agent saves $292/month but loses the DR-region orchestrator |
| On-prem simulation VM / peering | $32 | real ExpressRoute / VPN (not priced) | — | |

**Rough production run-rate ≈ US$7,800/month** (APIM Premium 2 units, WAF_v2, Front Door Premium, zone-redundant ACA,
rest unchanged) — ≈ US$13,400/month with zone-redundant APIM — before traffic, reservations or savings plans.
APIM Premium is by far the dominant line.

### Zone redundancy

The lab deploys without availability-zone redundancy (Terraform `zone_redundant = false`). Scenario
[S09](scenarios/09-zone-resilience-review.md) asks the ops agent to review this. What it costs to close each gap:

| Component | How | Cost impact | Recreation? |
|---|---|---|---|
| App Gateway + public IP | Nothing — both keep `zones = []` and are zone-redundant by platform default (App Gateway v2, Standard public IP) | $0; optional min capacity 2 for warm capacity is the WAF_v2 line above (+$291 for both regions) | No |
| Container Apps environment | `-var zone_redundant=true` | $0 for the environment; ≥ 2–3 warm replicas per region is the "zone-redundant Container Apps" line above (+$99) | Yes (environment and apps) |
| API Management | Premium, ≥ 2 units spread across zones | The dominant cost: +$11,085/month for both regions vs 2× Developer (above) | No — in-place SKU upgrade, 30–45 min |

Toggling `zone_redundant` itself adds no meaningful cost; the capacity that makes it effective does. APIM zone
redundancy needs the Premium tier; the Developer tier used by the lab has no zone support and no SLA.

## Checking actual spend

```powershell
$o = (Get-Content .lab-state.json | ConvertFrom-Json).tf
az consumption usage list --subscription $o.subscription_id `
  --start-date (Get-Date).AddDays(-7).ToString('yyyy-MM-dd') --end-date (Get-Date).ToString('yyyy-MM-dd') `
  --query "[?contains(instanceId, 'drlab')].{resource:instanceName, cost:pretaxCost}" -o table
```

Or Cost Management → *Cost analysis* → filter by tag `lab = drlab-<suffix>` or by the four `rg-drlab-*` resource
groups. SRE Agent usage appears under *Foundry Tools / Azure Agent Unit*; the agent's own *Usage* blade shows AAU per
thread.
