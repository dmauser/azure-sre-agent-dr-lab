# Scenario 09 — Zone resilience review (East US 2)

| | |
|---|---|
| **ID** | 09 |
| **Category** | In-region · Resilience review (no fault) |
| **Severity** | n/a — advisory |
| **Fault** | **None.** A platform owner asks the ops agent whether East US 2 would survive the loss of one availability zone |
| **Alert rule** | None — chat request only (no A2A) |
| **Time to symptom** | n/a |
| **Time to answer** | ~2–5 min (agent inventories the path with Azure CLI / Resource Graph) |
| **Handled by** | `sre-ops-eus2` (chat). The resilience alerts below are region-local: `-eus2` → ops agent, `app-lab-orders-restarts-cus` → DR agent `sre-dr-cus` (`app-incident-investigator-cus`) |
| **Failover?** | **No** — and no change: report only |
| **Dedupe** | No fault, no alert, no incident: one chat thread on the ops agent, no A2A call |
| **Scripts** | [`scenarios/s09-zone-resilience-review/`](../../scenarios/s09-zone-resilience-review/) |

---

## The story

After the regional drills, the obvious next question from leadership: *"We can survive losing East US 2. Can we
survive losing one datacenter **inside** East US 2 without failing over at all?"*

A zone loss is the most common physical failure an Azure region has, and the cheapest one to absorb — if the platform
was built for it. Failing over a whole region for a zone event is the expensive answer. This scenario asks the ops
agent to do what an SRE would: inventory every hop of the request path, say which ones are pinned to a single zone (or
have no zone guarantee), price the fix, and flag which fixes need the resource to be **recreated**. Nothing is
injected and nothing is changed.

---

## Why this is not a failover

There is no incident. The value is in knowing *before* an incident which failures the region can absorb by itself, so
that a future zone event stays an in-region problem (ops agent, no customer impact) instead of becoming a regional one
(DR agent, failover). See [ARCHITECTURE.md](../ARCHITECTURE.md#in-region-vs-regional-incidents).

---

## Architecture involved

<details open>
<summary><b>Diagram: Architecture involved</b> (click to collapse/expand)</summary>

```mermaid
flowchart TB
  subgraph EUS2["East US 2 — three availability zones"]
    direction LR
    PIP[App Gateway public IP<br/>Standard · zone-redundant by platform default]
    AGW[Application Gateway Standard_v2<br/>no zones pinned · zone-redundant by platform default]
    APIM[API Management Developer x1<br/>single instance, no zones]
    ENV[Container Apps environment<br/>zoneRedundant: false by default]
    APP[orders-api<br/>min replicas 1]
    PIP --> AGW --> APIM --> APP
    ENV --- APP
  end
  VM[Probe VM · simulated on-prem<br/>single VM, test client] --> APIM
  OPS[sre-ops-eus2] -.read-only inventory.-> EUS2
  OPS -.-> REP[Per-component report:<br/>survives zone loss? · fix · cost · recreation?]
```

</details>

<details open>
<summary><b>Sequence diagram: Architecture involved</b> (click to collapse/expand)</summary>

```mermaid
sequenceDiagram
  autonumber
  participant U as Platform owner
  participant OPS as sre-ops-eus2
  participant ARM as Azure Resource Manager / Resource Graph
  U->>OPS: Zone-resilience review of the East US 2 orders path (no changes)
  OPS->>ARM: App Gateway (sku, zones, autoscale), its public IP (sku, zones)
  OPS->>ARM: Container Apps environment (zoneRedundant), app min/max replicas
  OPS->>ARM: API Management (sku, capacity, zones)
  OPS->>ARM: Probe VM (zones)
  OPS->>U: Table per component · gaps · fix · monthly cost delta · recreation needed?
```

</details>

---

## How to activate

```powershell
./scenarios/s09-zone-resilience-review/inject.ps1           # prints the prompt (paste into portal chat / Teams)
./scenarios/s09-zone-resilience-review/inject.ps1 -Send     # sends it to sre-ops-eus2 via scripts/ask-agent.ps1
./scenarios/s09-zone-resilience-review/verify.ps1           # the ground truth the answer should match
```

`inject.ps1` changes nothing in Azure. The prompt it uses:

```text
Review the zone resilience of the primary region (East US 2) for the orders API path: Application Gateway, its public
IP, the Container Apps environment, API Management and the on-prem probe VM. For each, tell me whether it survives the
loss of one availability zone, what it would cost to fix, and whether any fix needs recreation. Do not change anything.
```

The Scenario Controller ([CONTROLLER.md](../CONTROLLER.md)) exposes the scenario as a card.

---

## Expected findings (default deployment, `zone_redundant = false`)

`verify.ps1` runs `Get-ZonePosture` for **both** regions and prints `Region · Component · Resource · Sku · Zones ·
SurvivesZoneLoss`, followed by the gap count. The agent's answer for East US 2 should match:

| Component | Default posture | Survives one-zone loss? | Fix | Needs recreation? | Indicative cost delta |
|---|---|---|---|---|---|
| **Application Gateway** (`Standard_v2` by default, autoscale 0–2) | No zones pinned (`zones = []`) → zone-redundant by platform default | **Yes** | None required. Optional: min capacity ≥ 2 for warm capacity during a zone loss | **No** | $0. Optional min capacity 2 (production uses WAF_v2): +$291/month for both regions ($337 → $628) |
| **App Gateway public IP** (Standard) | No zones pinned → zone-redundant by platform default | **Yes** | None | **No** | $0 |
| **Container Apps environment** (Consumption, VNet) | `zoneRedundant: false` | **No** | `zone_redundancy_enabled = true` | **Yes** — environment and its apps are recreated (new default domain / static IP) | Environment: $0. App warm in both regions with 3 replicas each: +$99/month ($14 → $113) |
| **orders-api** (min replicas 1 primary, 0 DR) | One replica | **No** — even in a zone-redundant environment | `min_replicas = 3` (one per zone) | No | Included above |
| **API Management** (Developer x1) | Single instance, no SLA, no zones | **No** | Premium with ≥ 2 units across zones | No — in-place SKU upgrade (30–45 min); VNet-injected zones also need a Standard public IP on the APIM | Premium: ~$5,590/month for 2 zone-spread units in one region; +$11,085/month for both regions (vs 2× Developer) |
| **Probe VM** (simulated on-prem) | Single VM, no zone | **No** (by design) | n/a — it is the test client, not part of the service | — | — |

> **What "no zones" means for the network edge.** An empty `zones` property does **not** mean single-zone for these
> two resources:
>
> - **Application Gateway v2:** "All gateways are zone-redundant unless you configured them to be zonal." For CLI,
>   ARM and Terraform, Microsoft recommends **omitting** the zone list so the gateway can use all availability zones,
>   and the platform always runs at least two instances internally, even with an autoscale minimum of 0
>   ([Reliability in Application Gateway v2](https://learn.microsoft.com/azure/reliability/reliability-application-gateway-v2)).
> - **Standard public IPs** in regions with availability zones are zone-redundant unless pinned to a single zone
>   ([Public IP addresses — availability zone](https://learn.microsoft.com/azure/virtual-network/ip-services/public-ip-addresses#availability-zone)).
>
> `Get-ZonePosture` therefore reports App Gateway and its public IP with no zones as **yes (platform default)**. Pinning
> them to one zone would make them *less* resilient. A min capacity ≥ 2 is optional and only buys warm capacity so
> the surviving zones do not have to scale out during a zone loss.

The expected bottom line: **the network edge already survives a zone loss; the Container Apps environment (plus
`orders-api` replicas) and the APIM tier are the real single-zone exposures**, and the APIM fix is the expensive one.

---

## The opt-in fix in this lab: `zone_redundant`

`infra/terraform/variables.tf` has an opt-in switch, **default `false`** to keep the lab cheap and fast to deploy:

```hcl
variable "zone_redundant" {
  type    = bool
  default = false   # Container Apps environments zone_redundancy_enabled (recreates them)
}
```

```powershell
terraform -chdir=infra/terraform plan  -var zone_redundant=true    # review: shows replacements
terraform -chdir=infra/terraform apply -var zone_redundant=true
```

| Covered by `zone_redundant = true` | Not covered / not needed |
|---|---|
| Container Apps environment `zone_redundancy_enabled = true` (both regions) | API Management — zone redundancy needs **Premium**; upgrade the SKU deliberately (it is in `ignore_changes` because failover scales it out-of-band) |
| | `orders-api` min replicas — set ≥ 2 (ideally 3) for the app itself to survive a zone loss |
| | App Gateway and its public IP — **not needed**: they keep `zones = []` and are zone-redundant by platform default. Min capacity ≥ 2 is optional (lab uses 0) |

> **Toggling it recreates** the Container Apps environments and their apps (new default domain and static IP → the
> APIM backends and private DNS records follow via Terraform). App Gateways and public IPs are untouched, so the
> public IP addresses and Front Door origins do not change. Do it in a maintenance window, never during a scenario,
> and run `./scripts/validate.ps1` afterwards. Cost impact of the flag itself is negligible; the costs in the table
> above come from the capacity changes that make it effective.

---

## Expected agent behaviour

`sre-ops-eus2` (chat; no incident, no approval needed because nothing changes):

1. Inventories each component read-only (`az network application-gateway show`, `az network public-ip show`,
   `az containerapp env show`, `az apim show`, `az vm show`, or a Resource Graph query on `zones`).
2. Answers per component: survives / does not survive, with the evidence (SKU, zones, replicas), and recognises that
   App Gateway v2 and Standard public IPs with no zones pinned are zone-redundant by platform default.
3. Separates the **recreate** fix (Container Apps environment) from **in-place** fixes (APIM SKU, replica counts,
   optional App Gateway min capacity).
4. Gives an order-of-magnitude monthly cost per fix and points at the lab's `zone_redundant` variable.
5. Notes that the probe VM is a test client, not part of the service.
6. Makes **no** changes and opens no incident; it may suggest asking `sre-dr-cus` for the same review of Central US.

### Expected agent output (illustrative)

```text
Zone-resilience review — Orders API, East US 2 (read-only; nothing changed)

| Component                  | Evidence                              | Survives 1-zone loss | Fix                             | Recreate? | ~Cost/month   |
|----------------------------|---------------------------------------|----------------------|---------------------------------|-----------|---------------|
| App Gateway agw-...-eus2   | Standard_v2, autoscale 0-2, no zones  | Yes (platform default) | none; optional min capacity 2 | No        | $0 (~$150 opt.) |
| Public IP pip-agw-...-eus2 | Standard, zones: none                 | Yes (platform default) | none                          | No        | $0            |
| Container Apps env         | zoneRedundant=false, min 1 replica    | No                   | zone redundancy + 3 replicas    | Yes       | ~$50          |
| API Management             | Developer x1, no zones, no SLA        | No                   | Premium x2 across zones         | No (SKU)  | ~$5,600       |
| Probe VM                   | single VM                             | No (test client)     | n/a                             | -         | -             |

Real exposures: Container Apps environment (cheap, but recreation) and API Management (expensive).
Lab switch: terraform -var zone_redundant=true recreates the ACA environments as zone-redundant; APIM needs Premium.
Until fixed, a zone loss in East US 2 would surface as unreachability and be handled by sre-dr-cus as a regional failover.
```

---

## How to verify

```powershell
./scenarios/s09-zone-resilience-review/verify.ps1
```

| Check | Expected |
|---|---|
| `verify.ps1` table | One row per component per region; gaps counted |
| Agent answer covers all five components | Yes |
| Agent distinguishes recreate vs in-place fixes | Yes (ACA env = recreate; APIM = in-place SKU; App Gateway and public IP = no fix needed) |
| Agent gives cost per fix | Order of magnitude, consistent with [COST.md](../COST.md) |
| Azure changed | **Nothing** |
| Alerts | None (`app-lab-*` and `dr-lab-*` quiet) |

### What to watch

Workbook *DR Lab — Regional Failover*, section **6. In-region health** ([WORKBOOK.md](../WORKBOOK.md#section-6-in-region-health-s06s09)):

| Panel | What it shows for S09 |
|---|---|
| `inregion-zones` | Live zone posture per region from Resource Graph: ACA environment `zoneRedundant`, orders-api `minReplicas`, APIM SKU / `zones`, App Gateway and public IP `zones`. In the default deployment App Gateway and public IP show *ZoneSafe* `yes` ("zone-redundant (platform default: no zones pinned)"); ACA environment, orders-api and APIM show `no`. The panel matches `verify.ps1` and should match the agent's gap list |
| `inregion-replicas-primary`, `inregion-replicas-dr` | Warm capacity today: East US 2 = 1 replica (one zone at most), Central US = 0 (pilot light). Restarts 0 |
| `inregion-alerts` | Quiet. The resilience alerts watch the same capacity at runtime |

Two Sev3 metric alerts on the `orders-api` Container Apps turn the review's capacity findings into live signals,
handled region-locally — `-eus2` by the ops agent (`app-incident-investigator`), `-cus` by the DR agent
(`app-incident-investigator-cus`); the DR agent's `regional-failover` ignores both:

| Alert | Condition (15-min window, evaluated every 5 min) |
|---|---|
| `app-lab-orders-replicas-eus2` | Primary `Replicas` (max) below its floor (`minReplicas`, 1): the region has no warm replica. Not created for Central US, whose floor of 0 is by design |
| `app-lab-orders-restarts-<eus2\|cus>` | `RestartCount` (max) `> 2`: a replica is crash-looping |

Neither fires during this scenario (nothing in Azure changes).

---

## How to reset

```powershell
./scenarios/s09-zone-resilience-review/reset.ps1     # no-op: nothing was changed
```

---

## Safety limits

| Limit | Value |
|---|---|
| Changes to Azure | None (read-only scenario) |
| `-Send` | Sends one chat message to `sre-ops-eus2`; the prompt says "Do not change anything" |
| `zone_redundant = true` | Separate, deliberate Terraform change — recreates the Container Apps environments; not part of the scenario |

---

## Suggested SRE Agent prompts

```text
Review the zone resilience of the primary region (East US 2) for the orders API path. Do not change anything.
```

```text
If availability zone 2 in East US 2 went down right now, what would break, and would we have to fail over to Central US?
```

```text
What is the cheapest change that removes the biggest single-zone risk, and does it need downtime?
```

## Success criteria

- The agent covers App Gateway, public IP, Container Apps environment (and app replicas), API Management and the probe
  VM, matching `verify.ps1`.
- It identifies the Container Apps environment and APIM as the real exposures, recognises App Gateway and its public
  IP as zone-redundant by platform default (no fix, no recreation), and flags that only the Container Apps
  environment fix requires recreation (APIM is an in-place SKU upgrade).
- Costs are in the right order of magnitude; APIM Premium is called out as the dominant cost.
- No change is made.

## Rehearsal log

Live rehearsal results:

| Date (UTC) | Result | Notes |
|---|---|---|
| 2026-12-15 | Pass | **Prompt sent** via `inject.ps1 -Send` ~05:45 (no fault). The ops agent ran read-only `az` commands (resource list, App Gateway, public IP, Container Apps app/environment, APIM, VM, subnets, Advisor). **Components covered:** App Gateway Standard_v2 with no zones pinned + Standard public IP → zone-redundant by platform default (survives). Container Apps environment `zoneRedundant=false`, min 1 replica → does not survive. APIM Developer → no zone support, does not survive. Probe VM in West US 3 → unaffected by an East US 2 zone loss. **Recreation flagged:** yes — Container Apps needs a new zone-redundant environment (new subnet, new default domain → update APIM backend and private DNS); APIM zone change alters the private VIP (update App Gateway backend and DNS). Also noted Standard v2 zone support but its incompatibility with internal VNet mode. **Costs quoted:** Container Apps min 3 replicas ~+$12–40/month; APIM Premium (classic) 2 units ~$5.6k/month (in-place upgrade). **Extra findings:** Advisor did not report these gaps; internal traffic goes directly to APIM (bypassing App Gateway), so APIM is the main single point of failure. **Change attempted:** none. One wrong command (`az resource list --expand createdTime`) failed harmlessly. |
| 2026-12-16 | ✅ Pass (report only) | Sent with `inject.ps1 -Send` during the agent-remediation campaign. Read-only zone-resilience review with the expected findings; no writes, as designed. |

### Lessons from the rehearsal

- **The agent was right and this doc was wrong.** It reported App Gateway v2 and the Standard public IP with no zones
  pinned as zone-redundant by platform default; the doc originally expected them to need explicit zones and
  recreation. Confirmed on Microsoft Learn, and the lab was corrected: this doc, `Get-ZonePosture`
  (`yes (platform default)`) and the Terraform `zone_redundant` switch, which now only touches the Container Apps
  environments.
- **Advisor is not a zone-resilience audit:** it reported none of the gaps the agent found from resource properties.
- The strongest insight was topological — internal callers bypass App Gateway, so APIM is the single point of
  failure that dominates both risk and cost.

[← 08](08-apim-throttling.md) · [Index](README.md) · [10 →](10-app-identity-failure.md)
