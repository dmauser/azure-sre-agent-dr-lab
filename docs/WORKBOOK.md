# Azure Monitor workbook: DR Lab — Regional Failover

The workbook is the **native Azure portal view** of the lab. It answers six questions on one page:

1. **Who is serving traffic right now?** East US 2, Central US or nobody, for the internal and the internet path.
2. **When did it change?** Serving region, latency and error rate over time; a failover shows up as a colour switch.
3. **How long did it take?** A failover timeline (first failure → DNS switch → first success from DR → failback) and
   the **RTO per incident**, computed in KQL from the probe data.
4. **Why?** Per-region APIM / Front Door / App Gateway / Container Apps telemetry, `dr-lab-*` alerts, Chaos Studio
   executions and the control-plane changes (private DNS record writes, Front Door origin updates).
5. **Is the region up but misbehaving?** The in-region view for scenarios S06–S09: Orders API 5xx rate, p95 total vs
   backend time and 429s per region and operation, the running revision / `APP_VERSION`, replicas and restarts,
   `app-lab-*` alerts and the live zone posture.
6. **Can the client app still authenticate?** The application identity view for scenario S10: the `client-app` probe
   (Key Vault secret → Entra token → Orders API) success rate, failures by `AuthStage` and AADSTS code, days until the
   client secret expires and the `app-lab-client-*` alerts. Identity is global, so nothing here is ever a failover signal.

It complements `./scripts/watch-lab.ps1` (terminal, per-call view) and the SRE Agent chat (reasoning and approvals):
put the workbook on the shared screen while the agent works.

## Contents

- [Open it](#open-it)
- [How it is deployed](#how-it-is-deployed)
- [Parameters](#parameters)
- [Layout](#layout)
- [Section 1: Who is serving traffic now](#section-1-who-is-serving-traffic-now)
- [Section 2: Serving region, latency and errors over time](#section-2-serving-region-latency-and-errors-over-time)
- [Section 3: Failover timeline and RTO](#section-3-failover-timeline-and-rto)
- [Section 4: Regional components](#section-4-regional-components)
- [Section 5: Alerts, chaos and control-plane changes](#section-5-alerts-chaos-and-control-plane-changes)
- [Section 6: In-region health (S06–S09)](#section-6-in-region-health-s06s09)
- [Section 7: Application identity (S10)](#section-7-application-identity-s10)
- [Reading a failover: a real S01 run](#reading-a-failover-a-real-s01-run)
- [Using it in a demo](#using-it-in-a-demo)
- [Changing the workbook](#changing-the-workbook)
- [Limitations](#limitations)
- [Troubleshooting](#troubleshooting)

## Open it

```powershell
terraform -chdir=infra/terraform output -raw workbook_url
```

`./scripts/deploy.ps1` prints the same link at the end (`Workbook :`), and `./scripts/validate.ps1` checks that the
workbook exists and has content. In the portal it is also under **Monitor → Workbooks** (or **rg-drlab-global →
Workbooks**) as *DR Lab — Regional Failover (drlab-&lt;suffix&gt;)*, linked to the Log Analytics workspace
`law-drlab-<suffix>`.

Reader permissions are enough: *Monitoring Reader* / *Log Analytics Reader* on `rg-drlab-global` for the workspace and
alerts, and *Reader* on the three lab resource groups for Resource Graph and the activity log.

## How it is deployed

| Piece | Where |
|---|---|
| Resource | `azurerm_application_insights_workbook.dr_lab` in [`infra/terraform/workbook.tf`](../infra/terraform/workbook.tf), resource group `rg-drlab-global`, category `workbook`, source = the lab workspace, tags `local.common_tags` |
| Content | [`infra/terraform/files/workbook.json`](../infra/terraform/files/workbook.json), rendered with `templatefile()` |
| Name | Stable GUID from `uuidv5()` of the repo URL + lab prefix/suffix, so re-applies update the same workbook |
| Outputs | `workbook_url` (portal deep link), `workbook_id`, `workbook_name` |
| Lifecycle | Created by `deploy.ps1` (`terraform apply`), removed by `destroy-lab.ps1` (`terraform destroy`, or the resource group delete fallback) |

Nothing in the workbook is hard-coded to one deployment. Terraform fills these template variables:

| Variable | Source | Used for |
|---|---|---|
| `workspace_id`, `law_name` | `azurerm_log_analytics_workspace.lab` | Data source for every log query |
| `subscription_id`, `rg_global`, `rg_primary`, `rg_dr` | variables / resource groups | Resource Graph scope, activity log scope, resource-change filter |
| `primary_region_name`, `dr_region_name` | `data.azurerm_location` display names (`East US 2`, `Central US`) | Colour mapping: they match `ApimRegion` in the probe |
| `primary_ip`, `dr_ip` | APIM private IPs | Header diagram and DNS-switch detail |
| `api_hostname` | `var.api_hostname` | Header and tiles |
| `afd_profile`, `chaos_experiment` | Front Door profile / Chaos experiment (placeholder text when not deployed) | Header, Chaos execution filter |
| `aca_env_primary`, `aca_env_dr` | First label of each Container Apps environment default domain | Maps `EnvironmentName_s` to a region |
| `alert_prefix` | `local.alert_prefix` (`dr-lab-`) | Alert filter (section 5) |
| `app_alert_prefix`, `primary_short`, `dr_short` | `local.app_alert_prefix` (`app-lab-`), region short names (`eus2`, `cus`) | `app-lab-*` alert filter and region mapping (section 6) |
| `agw_ranges`, `onprem_cidr` | App Gateway subnets of both regions, on-premises address space | *Caller* classification of APIM calls (section 6) |
| `orders_primary_id`, `orders_dr_id` | `azurerm_container_app.orders` | Replicas / restarts metric charts (section 6) |
| `key_vault_name` | `azurerm_key_vault.lab` | Help text and secret-expiry tile (section 7). Deliberately no `azuread_*` reference, so a targeted workbook apply never needs Microsoft Graph |
| `repo_url` | constant | Links to these docs |

## Parameters

| Parameter | Default | Notes |
|---|---|---|
| **Time range** | Last 4 hours | 15 min … 7 days. Drives every log query (bin size = `{TimeRange:grain}`) and the Resource Graph / activity log filters |
| **Activity log scope** | `rg-drlab-global` | Resource group for the activity log grid: `rg-drlab-global` (DNS record, Front Door, alerts), `rg-drlab-dr-cus` (DR APIM, Container App, App Gateway) or `rg-drlab-primary-eus2` (Chaos, primary NSG / APIM) |

Use the toolbar **Auto refresh** (for example every 1 minute) during a demo. Every query is cheap: the probe writes two
rows a minute.

## Layout

```text
┌ Header: lab summary, path diagram, colour legend, links ───────────────────────────────────┐
│ Parameters: Time range | Activity log scope                                                  │
├ 1. Who is serving traffic now ─────────────────────────────────────────────────────────────┤
│  [ internal: East US 2 (primary) ]  [ internet: Central US (DR) ]    ← green / amber / red   │
│  [ internal: 99.8 % ]  [ internet: 97.1 % ]                          ← availability KPIs     │
│  Latest probe details (grid)                                                                 │
├ 2. Serving region, latency and errors over time ───────────────────────────────────────────┤
│  Serving region: internal (stacked bars)   Serving region: internet (stacked bars)           │
│  Latency p50/p95 (lines)                   Error rate % (lines)                              │
├ 3. Failover timeline and RTO ──────────────────────────────────────────────────────────────┤
│  Incidents and RTO (one row per outage per path)                                             │
│  Timeline: First failure / DNS record changed / Serving from DR / Recovered / Failback       │
├ 4. Regional components ─────────────────────────────────────────────────────────────────────┤
│  APIM requests by region | APIM errors 4xx/5xx | APIM summary grid                           │
│  Front Door probe health per origin | Front Door requests per origin                         │
│  App Gateway requests/5xx | Availability test by location | Container Apps system events     │
├ 5. Alerts, chaos and control-plane changes ────────────────────────────────────────────────┤
│  dr-lab-* alerts | Chaos executions | Resource changes | Activity log (scope parameter)       │
├ 6. In-region health: Orders API per region (S06–S09) ──────────────────────────────────────┤
│  Scenario guide | Orders API by region / operation / caller (grid)                           │
│  Requests per region+operation | 5xx % per region+operation                                  │
│  p95 total vs backend per region | HTTP 429 per region+operation                             │
│  orders-api revisions and APP_VERSION (7 days)                                               │
│  Replicas / restarts East US 2 (metrics) | Replicas / restarts Central US (metrics)          │
│  app-lab-* alerts | Zone posture per region (Resource Graph)                                 │
├ 7. Application identity: orders-client app registration (S10, global) ─────────────────────┤
│  Scenario guide | [ Client app now: OK / FAILING at token ] [ Secret expires in 730 days ]   │
│  Client app success % (line) | Recent failures by AuthStage and error (grid)                 │
│  app-lab-client-* alerts (Resource Graph)                                                    │
└ Footer: generated by Terraform ────────────────────────────────────────────────────────────┘
```

**Colours are consistent everywhere:** green = served by **East US 2** (primary, normal), amber = served by
**Central US** (DR, failed over), red = the probe is failing.

## Section 1: Who is serving traffic now

### Serving tiles (`now-tiles`)

Two large tiles, one per probe path. The title is the path (`Internal: api.contoso.internal (private DNS)` /
`Internet: Front Door > App Gateway`), the big value is the state, the subtitle is `HTTP status | backend region |
DNS IP | latency`, and the footer shows how old the probe is and the app version.

```kusto
ApiProbe_CL
| summarize arg_max(TimeGenerated, *) by Target          // latest probe per path
| extend State = case(Status != 200, 'FAILING',
                      ApimRegion == 'East US 2', 'East US 2 (primary)',
                      ApimRegion == 'Central US', 'Central US (DR)', 'Unknown')
| extend Detail = strcat('HTTP ', Status, ' | backend ', BackendRegion, ' | DNS ', ResolvedIp, ' | ', LatencyMs, ' ms')
```

`ApimRegion` and `BackendRegion` come from the `x-apim-region` / `x-backend-region` response headers, `ResolvedIp` is
what the VM resolved for `api.contoso.internal` (internal path only). If the footer says the probe is more than a
couple of minutes old, the probe has stopped: see `dr-lab-probe-telemetry-missing`.

### Availability tiles (`kpi-tiles`)

Per path in the selected time range: availability % (`200` / all probes), failed count, p95 latency of successful calls
and which regions served traffic (`East US 2 + Central US` means a failover happened in the window).

### Latest probe details (`now-grid`)

The same latest row per path with all columns (URL, app version, error text). Use it to read the exact error during an
outage (`timeout`, `HTTP 503`, TLS errors …).

## Section 2: Serving region, latency and errors over time

| Item | Visual | Query (summary) | How to read it |
|---|---|---|---|
| `serving-internal`, `serving-internet` | Stacked bars per time bin, series `East US 2 (primary)` / `Central US (DR)` / `Failed` | `ApiProbe_CL` per `Target`, `summarize count() by bin(TimeGenerated, {TimeRange:grain}), Serving` | **Green → red → amber** = failover; **amber → green** = failback; a red-only gap that turns green again = recovered in place |
| `latency` | Lines `internal p50/p95`, `internet p50/p95` | `percentile(LatencyMs, 50/95)` of successful probes | DR adds a few tens of ms (cross-region from the on-prem VNet); cold start of the pilot-light DR Container App shows as a spike |
| `error-rate` | Lines per path | `100 * countif(Status != 200) / count()` | The width of the bump is the user-visible outage |

## Section 3: Failover timeline and RTO

### Incidents and RTO (`rto`)

One row per outage per path. An outage starts at a successful → failed transition of the probe and ends at the next
successful probe.

| Column | Meaning |
|---|---|
| `Outcome` | `Failover to DR` (region after = Central US), `Back to primary`, `Recovered in place` (same region before and after) or `Ongoing` |
| `FirstFailure` | First failed probe of the outage |
| `DnsSwitch` | First probe in the outage window that saw a different `ResolvedIp` (internal path only; empty for Front Door) |
| `Recovered` | First successful probe after the outage |
| `RtoMin` | `Recovered − FirstFailure` in minutes (until now while ongoing) |
| `DnsAfterMin` | `DnsSwitch − FirstFailure`: how much of the RTO was spent before DNS was changed (detection + triage + approval) |
| `RegionBefore` / `RegionAfter` | `ApimRegion` of the probes around the outage |

How the query works:

```kusto
let probes = ApiProbe_CL | project TimeGenerated, Target, Ok = Status == 200, ApimRegion, ResolvedIp;
let dns = probes                                   // every change of the resolved IP
| where isnotempty(ResolvedIp)
| order by Target asc, TimeGenerated asc
| extend PrevIp = iff(prev(Target) == Target, prev(ResolvedIp), '')
| where isnotempty(PrevIp) and PrevIp != ResolvedIp
| project Target, DnsSwitch = TimeGenerated;
probes
| order by Target asc, TimeGenerated asc
| extend PrevOk = iff(prev(Target) == Target, prev(Ok), true), PrevRegion = ...
| where Ok != PrevOk                               // keep only state transitions
| extend NextTarget = next(Target), NextTime = next(TimeGenerated), NextRegion = next(ApimRegion)
| where not(Ok)                                    // a failure transition + the following recovery
| project Target, FirstFailure = TimeGenerated, Recovered = NextTime, RegionAfter = NextRegion, ...
| join kind=leftouter dns on Target                // DNS switches inside the outage window
| extend RtoMin = round(datetime_diff('second', coalesce(Recovered, now()), FirstFailure) / 60.0, 1)
```

The probe runs every 30 seconds, so RTO is accurate to about ±30 s. Outages that started before the time range begin
are not shown: widen the range.

### Failover timeline (`timeline`)

A union of three event streams from `ApiProbe_CL`, newest first:

| Event | Detected as |
|---|---|
| `First failure` | success → failure transition (detail: HTTP status + error text) |
| `Recovered` | failure → success transition (detail: which APIM region answered) |
| `DNS record changed` | `ResolvedIp` differs from the previous probe of the same path (`10.10.1.4 > 10.20.1.4` = failover, the reverse = failback) |
| `Serving from DR` / `Failback to primary` | `ApimRegion` of successful probes changes |

## Section 4: Regional components

Use this section to answer *"is it really the region?"*, the same question the DR agent asks.

| Item | Source | What it shows |
|---|---|---|
| `apim-requests` | `ApiManagementGatewayLogs` | Requests per `Region` (APIM gateway region). The primary line dropping to zero while Central US rises is the failover seen by APIM itself |
| `apim-errors` | `ApiManagementGatewayLogs` | 4xx / 5xx per region (`ResponseCode 0` counts as 5xx: the client went away) |
| `apim-table` | `ApiManagementGatewayLogs` | Per region and API: requests, success %, 5xx, 4xx, p95 `TotalTime`, last seen. `gateway-health` is the deep health API used by App Gateway / Front Door probes |
| `afd-health` | `AzureDiagnostics`, `FrontDoorHealthProbeLog` | % of Front Door health probes returning 200, per origin (`agw-drlab-eus2-…`, `agw-drlab-cus-…`). The primary origin dropping to 0 % is what makes Front Door move the internet path |
| `afd-origin` | `AzureDiagnostics`, `FrontDoorAccessLog` | Requests per origin: which App Gateway is actually serving internet traffic |
| `agw` | `AGWAccessLogs` | Requests and 5xx per App Gateway. 5xx on `agw-drlab-eus2` = its APIM backend is down |
| `availability` | `AppAvailabilityResults` | The App Insights standard test against the Front Door endpoint, per test location |
| `aca-events` | `ContainerAppSystemLogs_CL` | Replica scheduling, scale up/down, revision and warning events per region (environment default domain mapped to East US 2 / Central US). Shows the DR pilot-light app scaling from 0 during failover |

Front Door / App Gateway items show *No data* when the lab was deployed with `-SkipInternet`.

## Section 5: Alerts, chaos and control-plane changes

| Item | Source | Notes |
|---|---|---|
| `alerts` | Azure Resource Graph `alertsmanagementresources`, rule name starts with `dr-lab-` | Fired / resolved time, duration, severity, monitor condition (Fired / Resolved) and user state (New / Acknowledged / Closed). Resource Graph keeps alerts for 30 days |
| `chaos` | Azure Resource Graph `chaosresources`, `microsoft.chaos/experiments/executions` of the lab experiment | Start, stop, duration and status of each Chaos Studio run (S01 / S05) |
| `resource-changes` | Azure Resource Graph `resourcechanges` in the three lab resource groups | Property-level changes on Container Apps (for example DR `minReplicas`, new revision), App Gateways, Chaos, APIM, private DNS zones and Front Door profiles. Resource Graph does **not** track private DNS *record sets* or Front Door *origins*; the activity log grid covers those |
| `activity-log` | Azure Resource Manager endpoint: `GET /subscriptions/{id}/providers/Microsoft.Insights/eventtypes/management/values?api-version=2015-04-01` with `$filter=eventTimestamp ge '{TimeRange:startISO}' and eventTimestamp le '{TimeRange:endISO}' and resourceGroupName eq '{ActivityScope}'` | Operation, status, caller and resource. With scope `rg-drlab-global`: `Microsoft.Network/privateDnsZones/A/write` = the DNS switch (who approved it: the DR agent identity or a human), `Microsoft.Cdn/profiles/originGroups/origins/write` = origin enable/disable. With `rg-drlab-primary-eus2`: the Chaos experiment `start` |

The activity log is read live from ARM (not from Log Analytics), so it needs no extra diagnostic setting at
subscription scope and works in shared subscriptions.

## Section 6: In-region health (S06–S09)

Use this section when the region is **up but misbehaving**: health probes stay green, nobody fails over, and the
region's own agent fixes the problem in place — the ops agent (`sre-ops-eus2`) for East US 2 (`-eus2` alerts), the DR
agent's `app-incident-investigator-cus` (`sre-dr-cus`) for Central US (`-cus` alerts, only once it carries traffic). Every log panel reads `ApiManagementGatewayLogs` filtered to
`ApiId == 'orders-api'`, so it reflects real consumer calls through each regional gateway.

| Item | Source | What it shows |
|---|---|---|
| `inregion-help` | — | Scenario → symptom → alert map, with links to the S06–S09 guides |
| `inregion-summary` | `ApiManagementGatewayLogs` | Per region, operation (`getOrder`, `listOrders`) and *Caller*: requests, 5xx %, 5xx, 429, p95 `TotalTime`, p95 `BackendTime`, APIM overhead (total − backend). *Caller* is `on-premises` (`10.0.0.0/16`: internal probe + `lab-load`), `internet` (App Gateway subnets: internet probe + availability test) or `other` |
| `inregion-requests` | same | Requests per region + operation over time: confirms `lab-load` is running during S06–S08 |
| `inregion-5xx` | same | 5xx % per region + operation. **S06:** only `East US 2 getOrder` rises (≈40 %); `listOrders` and Central US stay at 0 |
| `inregion-latency` | same, calls that reached the backend | p95 *total* (client → APIM → back) vs p95 *backend* (APIM → orders-api) per region. **S07:** both lines rise together to ≈2 s, so the time is spent in orders-api, not in the gateway |
| `inregion-429` | same, `ResponseCode == 429` | **S08:** 429s on `East US 2 getOrder` only. Those calls have no `BackendTime`: APIM refused them before orders-api saw them |
| `inregion-revisions` | `ContainerAppConsoleLogs_CL`, start-up line `orders-api <version> (<role>, <region>) listening on 8080 [FAULTS: …]` | Every orders-api revision of the last 7 days (fixed window) per region: `APP_VERSION`, active fault switches, first/last replica start. The newest per region is marked *active (latest start)*. **S06:** a new revision with `1.4.0` and `errorRate=…` right before the 5xx; **S07:** `latencyMs=2000` |
| `inregion-replicas-primary`, `inregion-replicas-dr` | Azure Monitor metrics `Replicas` and `RestartCount` (max) of each `orders-api` | Warm capacity and crash loops per region. Baseline: East US 2 = 1 replica, Central US = 0 (pilot light), restarts 0 |
| `inregion-alerts` | Azure Resource Graph `alertsmanagementresources`, rule name starts with `app-lab-` | Fired / resolved, duration, region and scenario of each in-region alert (`app-lab-orders-5xx/latency/throttled/restarts/replicas-<region>`) |
| `inregion-zones` | Azure Resource Graph `resources` in both regional resource groups | **S09:** zone posture of the Container Apps environments (`zoneRedundant`), orders-api (`minReplicas`, ≥ 2 needed to spread across zones), APIM (`zones`, SKU), App Gateways and their public IPs (`zones`). In the default deployment (`zone_redundant = false`) *ZoneSafe* is `yes` for App Gateways and public IPs (no zones pinned = zone-redundant by platform default) and `no` for the Container Apps environments, orders-api and APIM — matching `verify.ps1` |

The two metric charts and the `app-lab-orders-restarts-*` / `app-lab-orders-replicas-eus2` alerts are the resilience
signals for S09: they stay flat during S06–S08 (those faults neither restart nor remove replicas) and only move when
capacity itself is lost.

## Section 7: Application identity (S10)

Use this section when a **client application** cannot call the Orders API although both regions are healthy. The
`client-app` probe (`client-probe.timer` on the on-premises VM, every 30 s) behaves like a real confidential client:
it reads the **latest** version of Key Vault secret `orders-client-secret`, requests a **fresh** client-credentials
token from Microsoft Entra ID for the `drlab-orders-client-<suffix>` app registration and calls `/orders-api/orders`
through APIM. It writes `ApiProbe_CL` rows with `Target == 'client-app'` and two extra columns: `AuthStage` (the stage
that failed — `keyvault`, `token`, `api` — or `ok`) and `SecretExpiresInDays` (`-1` = unknown).

Sections 1–3 deliberately filter `Target in ('internal', 'internet')`: those probes use managed-identity tokens that are
cached for up to 24 hours, so they stay green during S10, and an identity failure must never appear as a regional
outage or an RTO row. Identity is **global** — Entra ID, the app registration and the vault serve both regions, and both
gateways validate the same tokens — so failing over cannot help.

| Item | Source | What it shows |
|---|---|---|
| `identity-help` | — | How the probe works, the `AuthStage` / AADSTS map and why identity is global, with a link to the S10 guide |
| `identity-now` | `ApiProbe_CL`, latest `client-app` row | `OK` (green) or `FAILING at <stage>` (red) with HTTP status, serving APIM region and latency, or the first 160 characters of the error |
| `identity-secret-expiry` | `ApiProbe_CL`, latest row with `SecretExpiresInDays >= 0` | Days until the newest Key Vault version expires: red ≤ 14 (the `app-lab-client-secret-expiring` threshold), amber ≤ 30, green otherwise. Baseline ≈ 730 days; **S10 `-Mode Expiring`** drops it to the injected value while calls stay `OK` |
| `identity-success` | `ApiProbe_CL`, `client-app` | Success % per time bin. **S10 `-Mode BadRotation`** drops it to 0 within one probe interval, while the internal / internet lines in section 2 stay at 0 % errors |
| `identity-failures` | `ApiProbe_CL`, `client-app`, `Status != 200` | Failures grouped by `Stage`, HTTP status and AADSTS code, with first / last time, a sample error and the meaning: `AADSTS7000215` invalid secret (bad rotation or revoked credential), `AADSTS7000222` expired secret, `AADSTS700016` app not found, `AADSTS7000112` app disabled, `AADSTS500011` API service principal not found, `api` + 401 = token rejected by `validate-jwt` (`Orders.Read` role missing). `(not ingested yet)` = rows written before the new columns reached the table (DCR propagation lag) |
| `identity-alerts` | Azure Resource Graph `alertsmanagementresources`, rule name starts with `app-lab-client-` | Fired / resolved, duration, severity and monitor condition of `app-lab-client-auth-failures` (Sev2) and `app-lab-client-secret-expiring` (Sev3). Both are routed to the ops agent (response plan `app-lab-client`; identity is global, so never to the DR agent); the DR agent stays quiet |

The same two alerts also appear in section 6 (`inregion-alerts`) with *Region* `global` and *Scenario* `S10 app identity`.

## Reading a failover: a real S01 run

The numbers below are from an S01 (APIM region outage, Chaos Studio NSG deny on the primary APIM subnet) run while
building the workbook. Set the time range to cover it and read top to bottom:

| Time (UTC) | Where you see it | What happened |
|---|---|---|
| 22:55:47 | *Chaos executions*; *Activity log* (`rg-drlab-primary-eus2`) | Chaos experiment `chaos-drlab-apim-eus2-outage` starts |
| 22:56:13 | *Timeline* `First failure` (internal); serving bars turn red | Internal probe fails: the primary APIM is unreachable |
| 22:56:45 | *Timeline* `First failure` (internet) | Front Door / App Gateway east starts failing |
| 22:57:17 | *Timeline* `Recovered` + `Serving from DR` (internet); internet bars amber; *Front Door probe health* east → 0 % | Front Door moves the internet path to `agw-drlab-cus` by itself: **RTO 0.5 min** |
| 22:59 | *dr-lab-\* alerts* | `dr-lab-api-unreachable-internal` fires; the DR agent starts triage |
| 23:04:34 | *Activity log* (`rg-drlab-global`) `Microsoft.Network/privateDnsZones/A/write` | The approved runbook changes `api.contoso.internal` to the DR APIM |
| 23:04:51 | *Timeline* `DNS record changed 10.10.1.4 > 10.20.1.4`, `Recovered`, `Serving from DR`; internal bars amber | First successful internal call, served by APIM Central US: **RTO 8.6 min** |
| 23:07 | *dr-lab-\* alerts* | `dr-lab-internet-origin-degraded` fires (internet path is on the secondary origin) |
| 23:17 | *dr-lab-\* alerts* | The internal alert resolves |
| 23:26:46 | *Chaos executions* | The experiment stops (fault removed); the lab now waits for an approved failback |

In *Incidents and RTO* this reads as two rows: `internet | Failover to DR | RtoMin 0.5` and
`internal | Failover to DR | DnsAfterMin 8.6 | RtoMin 8.6`. The internal RTO is almost entirely *time to decide and
approve*, which is exactly the part the SRE Agent shortens. Earlier runs the same day (19:18 and 21:49) show as
`Recovered in place` after about 30 minutes: the fault was removed before anyone failed over.

A failback reads in reverse: `DNS record changed 10.20.1.4 > 10.10.1.4`, `Failback to primary`, bars back to green,
and a `Back to primary` row if the failback itself caused probe failures.

## Using it in a demo

1. Before the demo: open the link, set **Time range = Last 1 hour**, **Auto refresh = 1 minute**, collapse section 4.
2. Opening: section 1 is all green; walk the header diagram (two paths, two regions).
3. S01: keep sections 1–3 visible. The audience sees red, then the internet path amber within a minute, then the
   internal path waiting for the agent's approval. After the approval, the DNS change appears in the timeline and the
   *Incidents and RTO* row closes with the measured RTO.
4. Q&A *"how do we know who did it?"*: section 5, activity log scope `rg-drlab-global`, caller of the DNS write.
5. S02 (Service Health, no impact): section 1 stays green; the alert appears in section 5 with no failover. That is
   the point of the scenario.

## Changing the workbook

The workbook is code. Portal edits (**Edit → Save**) work, but the next `terraform apply` overwrites them.

1. Prototype in the portal (Edit, then **Advanced editor** to copy the JSON), or edit
   `infra/terraform/files/workbook.json` directly.
2. Keep deployment-specific values as `${...}` template variables (see the table above) and add new ones to the
   `templatefile()` call in `workbook.tf`. Do not use `${` or `%{` for anything else; workbook parameters use
   `{Name}` and are not affected.
3. Test log queries with `az monitor log-analytics query --workspace <customerId> --analytics-query "..."` and Resource
   Graph queries with `az graph query -q "..."` (replace `{TimeRange:grain}` with `5m` and `{TimeRange}` with
   `> ago(4h)`).
4. `terraform plan` should show one in-place update of `azurerm_application_insights_workbook.dr_lab`.

## Limitations

- **Probe resolution.** Everything in sections 1–3 is from the on-prem probe (every 30 s per path). RTO is ±30 s, and
  real client experience may differ (DNS TTL, client retries). Section 7 has the same 30-second resolution.
- **Identity visibility.** Section 7 sees the client app only through the probe. Entra sign-in failures of real
  clients (`AADServicePrincipalSignInLogs`) need Entra diagnostic settings, which the lab does not deploy.
- **Front Door / App Gateway logs** arrive with 1–5 minutes of delay; the probe is the fastest signal.
- **Resource Graph change tracking** does not include private DNS record sets or Front Door origins (the activity log
  grid covers them). Alerts are kept for 30 days.
- **Activity log grid** shows one resource group at a time (scope parameter) and the first page of results (fine for
  this lab: tens of events per hour).
- **`AzureActivity` is not in the workspace**, by design: the lab does not add a subscription-level diagnostic setting
  (subscriptions are often shared and limited to five settings). Correlating activity events in KQL would need one.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| Tiles say *No data* | No probe rows in the range: check `api-probe.timer` on the VM (`./scripts/validate.ps1`) and the `dr-lab-probe-telemetry-missing` alert |
| Front Door / App Gateway items empty | Lab deployed with `-SkipInternet`, or diagnostics still warming up (5–15 min after deploy) |
| Alerts / Chaos / changes grids empty or *access denied* | You need Reader on the lab resource groups; Resource Graph only returns what you can read |
| Activity log grid error | The ARM call needs `Microsoft.Insights/eventtypes/values/read` (Reader includes it); select another scope to confirm |
| My portal edits disappeared | `terraform apply` restores `files/workbook.json`; put the change in the template |
| Workbook missing after redeploy | It is in Terraform state: `terraform -chdir=infra/terraform state list | Select-String workbook`, then `./scripts/deploy.ps1` |
| Section 7 empty or *Stage* `(not ingested yet)` | No `client-app` rows yet: check `client-probe.timer` on the VM. Empty `AuthStage` / `SecretExpiresInDays` right after a deploy is data collection rule propagation lag on the new columns; it clears within minutes |
