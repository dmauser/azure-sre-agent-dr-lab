# Scenario 06 — Bad release (East US 2)

| | |
|---|---|
| **ID** | 06 |
| **Category** | In-region · Application |
| **Severity** | Sev2 |
| **Fault** | Primary Container App `orders-api` (`rg-drlab-primary-eus2`) gets a new revision with `APP_VERSION=1.4.0` and `FAULT_ERROR_RATE=0.4`: ~40 % of `GET /orders/{id}` (`getOrder`) return HTTP 500; `/orders` and `/healthz` are unaffected |
| **Alert rule** | `app-lab-orders-5xx-eus2` (Sev2) |
| **Time to symptom** | 30–60 s (new revision becomes ready) |
| **Time to alert** | ~5–12 min (gateway-log ingestion + 5-min evaluation over a 10-min window) |
| **Handled by** | East US 2: `sre-ops-eus2` → subagent `app-incident-investigator` (response plan `app-lab-orders-5xx-eus2`) |
| **Central US** | The same alert in Central US (`app-lab-orders-5xx-cus`) is handled by the DR agent `sre-dr-cus` → subagent `app-incident-investigator-cus` (response plan `app-lab-orders-5xx-cus`). To exercise it, fail over first: the inject targets the primary and `lab-load` goes through the active region |
| **Failover?** | **No** — fix in place (rollback) |
| **Dedupe** | Only `app-lab-orders-5xx-eus2` fires: the probe calls `listOrders`, app 500s carry `x-app-version` and are excluded from `dr-lab-api-unreachable-*`, `/health/deep` stays green. DR opens no incident; if a `dr-lab-*` alert did fire, `regional-failover` Step 0b stands down (gateway answering) |
| **Scripts** | [`scenarios/s06-bad-release/`](../../scenarios/s06-bad-release/) |

---

## The story

Friday afternoon, release 1.4.0 of the Orders API goes out to East US 2. A null-reference bug in the order mapper
means that roughly four in ten *order lookups* now fail with HTTP 500. Listing orders still works, the health endpoint
is green, App Gateway and Front Door are happy — so nothing regional moves, and nothing should.

This is the most common production incident there is, and the wrong answer is expensive: failing over a region for a
bad release spends the DR posture (and an hours-long failback) on a problem that a one-line rollback fixes — and if
the same release is in both regions, it does not even help. The ops agent owns it in East US 2: it correlates the 5xx
with the new revision and proposes the rollback. The DR agent's `regional-failover` stays out (the same alert in
Central US, `-cus`, goes to the DR agent's `app-incident-investigator-cus`, which also fixes it in place).

---

## Why this is not a failover

| Signal | Value during S06 | Why |
|---|---|---|
| `/healthz` (backend) | 200 | `server.js` never faults `/healthz` |
| APIM `/health/deep` → App Gateway probe → Front Door origin health | Healthy | They only test `/healthz` |
| `ApiProbe_CL` (synthetic probe, `GET /orders`) | 100 % `200` | The probe calls `listOrders`, which is not faulted |
| `dr-lab-*` alerts | Quiet | No connectivity failure, no Service Health event |
| `app-lab-orders-5xx-eus2` | **Fires** | Real consumer traffic in `ApiManagementGatewayLogs` shows 5xx on `getOrder` |

**Decision boundary:** a region that is *up but misbehaving* is the ops agent's, and is fixed in place. A region that
is *unreachable* belongs to the DR agent. See [ARCHITECTURE.md](../ARCHITECTURE.md#in-region-vs-regional-incidents).

---

## Architecture involved

<details open>
<summary><b>Diagram: Architecture involved</b> (click to collapse/expand)</summary>

```mermaid
flowchart LR
  INJ[inject.ps1] -->|APP_VERSION=1.4.0<br/>FAULT_ERROR_RATE=0.4| ACA1[orders-api · East US 2<br/>new revision]
  VM[On-prem VM<br/>lab-load + probe] -->|api.contoso.internal| APIM1[APIM East US 2]
  APIM1 --> ACA1
  ACA1 -->|getOrder: ~40 % HTTP 500<br/>listOrders, /healthz: 200| APIM1
  APIM1 --> GL[(ApiManagementGatewayLogs)]
  ACA1 --> CL[(ContainerAppConsoleLogs_CL<br/>ERROR 1.4.0 … TypeError)]
  GL --> AL[app-lab-orders-5xx-eus2<br/>Sev2]
  AL --> OPS[sre-ops-eus2 · app-incident-investigator]
  OPS -.A2A read-only, grey zone only: regional?.-> DR[sre-dr-cus · dr-status]
  OPS -->|proposes, human approves| RB[rollback: revision copy<br/>or env rollback]
  AFD[Front Door /health/deep] -->|healthy| AGW1[agw-eus2]
```

</details>

<details open>
<summary><b>Sequence diagram: Architecture involved</b> (click to collapse/expand)</summary>

```mermaid
sequenceDiagram
  autonumber
  participant I as inject.ps1
  participant A as orders-api (eus2)
  participant L as lab-load (on-prem VM)
  participant AM as Azure Monitor
  participant OPS as sre-ops-eus2
  participant DR as sre-dr-cus
  participant H as Approver
  I->>A: containerapp update (1.4.0, FAULT_ERROR_RATE=0.4) → new revision
  I->>L: start load (systemd unit lab-load, 30 min)
  L->>A: listOrders + getOrder via APIM (≈2 calls/s)
  A-->>L: getOrder ~40 % HTTP 500
  AM->>OPS: app-lab-orders-5xx-eus2 (Sev2) after ~5–12 min
  OPS->>OPS: gateway logs by operation, revision list, console logs, activity log
  opt grey zone only (no dr-lab-* visible, probes unclear)
    OPS-)DR: A2A: "is East US 2 a regional event?"
    DR--)OPS: NO — probes green, Front Door healthy, East US 2 serving
  end
  OPS->>H: Bad release 1.4.0. Proposed: roll back to previous revision (+ rollback of the rollback)
  H-->>OPS: approve
  OPS->>A: az containerapp revision copy --from-revision <previous>
  OPS->>H: verify: 5xx back to 0, alert auto-resolves
```

</details>

---

## How to activate

```powershell
./scripts/watch-lab.ps1                                          # optional: live view, stays green on East US 2
./scenarios/s06-bad-release/inject.ps1                           # 1.4.0, 40 % errors on getOrder, 30 min of load
./scenarios/s06-bad-release/inject.ps1 -ErrorRate 0.8            # louder
./scenarios/s06-bad-release/inject.ps1 -BadVersion 2.0.0-rc1     # different "release" label
./scenarios/s06-bad-release/inject.ps1 -NoLoad                   # bring your own traffic (no lab-load)
./scenarios/s06-bad-release/inject.ps1 -WhatIf                   # print the az command only
```

| Parameter | Default | Meaning |
|---|---|---|
| `-BadVersion` | `1.4.0` | `APP_VERSION` of the bad release |
| `-ErrorRate` | `0.4` | Share of `getOrder` calls answered with HTTP 500 (`FAULT_ERROR_RATE`, 0–1) |
| `-LoadMinutes` | `30` | How long the on-prem load generator runs (systemd `RuntimeMaxSec`) |
| `-NoLoad` | off | Do not start the load generator |
| `-WhatIf` | off | Show what would change, change nothing |

The script records the previous `APP_VERSION` and revision name in the scenario state (so reset knows what "last
good" was), updates the primary Container App in **one** `az containerapp update` (one new revision), then starts the
load generator: `scenarios/_common/load.sh` runs on the on-prem VM as the transient systemd unit `lab-load`, calling
the internal path with the VM's managed identity, cycling `listOrders` and three `getOrder` IDs every 0.5 s. The alert
needs real consumer traffic — the 30-second probe alone is not enough to cross the `Total >= 20` floor in a useful time.

The Scenario Controller ([CONTROLLER.md](../CONTROLLER.md)) exposes the same inject/reset as a card.

---

## Expected symptoms

| Where | What you see |
|---|---|
| `verify.ps1` → primary orders-api | `APP_VERSION = 1.4.0`, `FAULT_ERROR_RATE = 0.4`, new latest revision |
| `verify.ps1` → gateway logs | `getOrder`: `E5xx` ≈ 40 % of `Calls`; `listOrders`: all OK |
| Container App console log | `ERROR 1.4.0 GET /orders/ORD-1002: TypeError: Cannot read properties of undefined (reading 'currency') at OrderMapper.toDto` |
| Startup log line | `orders-api 1.4.0 (primary, eastus2) listening on 8080 FAULTS: errorRate=0.4` |
| `ApiProbe_CL` | Green, `ApimRegion = East US 2` (the probe calls `listOrders`) |
| Front Door / App Gateway | Healthy; no change |
| Fired alerts | `app-lab-orders-5xx-eus2`; **no** `dr-lab-*` |

---

## Expected alerts and timeline

| Alert | Severity | Condition (per region, over `ApiManagementGatewayLogs`, `ApiId == "orders-api"`) |
|---|---|---|
| **`app-lab-orders-5xx-<eus2\|cus>`** | **Sev2** | `Total >= 20` and `Errors (ResponseCode >= 500 and BackendResponseCode >= 500, i.e. returned by the backend) >= 10` and `Errors / Total >= 5 %` |
| `app-lab-orders-latency-<eus2\|cus>` | Sev3 | `Total >= 20` and p95 `TotalTime > 1000` ms |
| `app-lab-orders-throttled-<eus2\|cus>` | Sev3 | `>= 10` responses with `ResponseCode == 429` |

All six log-search `app-lab-*` rules evaluate every 5 minutes (`PT5M`) over a 10-minute window (`PT10M`), are scoped
to one region's APIM, auto-mitigate when the condition clears, and are routed region-locally (Sev2/Sev3, Review mode,
one response plan per rule name): `app-lab-orders-*-eus2` to the ops agent's `app-incident-investigator`,
`app-lab-orders-*-cus` to the DR agent's `app-incident-investigator-cus`. The DR agent's `dr-lab-regional` plan only
matches `dr-lab-`.
The three Container Apps metric rules (`app-lab-orders-restarts-*`, `app-lab-orders-replicas-eus2`) stay quiet: a bad
release neither restarts nor removes replicas.

### What to watch

Workbook *DR Lab — Regional Failover*, section **6. In-region health** ([WORKBOOK.md](../WORKBOOK.md#section-6-in-region-health-s06s09)):

| Panel | During S06 |
|---|---|
| `inregion-5xx` | `East US 2 getOrder` jumps to ≈ 40 %; `listOrders` and Central US stay at 0 |
| `inregion-revisions` | A new East US 2 revision, *active (latest start)*, with `AppVersion 1.4.0` and `Faults errorRate=0.4` |
| `inregion-summary` | The errors come from the `on-premises` caller (`lab-load`); p95 latency unchanged |
| `inregion-alerts` | `app-lab-orders-5xx-eus2` *Fired* 5–12 min after inject, *Resolved* ≈ 20–30 min after the rollback (alert status stays *Acknowledged* until `reset.ps1` closes it) |

| T + | Event |
|---|---|
| 0:00 | Inject; new revision provisioning |
| 0:30–1:00 | Revision ready; first HTTP 500s on `getOrder` |
| 2–5 min | Rows visible in `ApiManagementGatewayLogs` (ingestion lag) |
| **5–12 min** | `app-lab-orders-5xx-eus2` fires (next 5-min evaluation that sees the errors) |
| + < 1 min | Incident thread opens on `sre-ops-eus2` |
| + 3–6 min | Investigation posted with the rollback proposal |
| After rollback | 5xx stop immediately; the alert condition resolves once the 10-min window is clean and three 5-min evaluations pass (≈ 20–30 min). The alert status stays *Acknowledged* until closed ([why](../TROUBLESHOOTING.md#alert-stays-acknowledged-after-the-fix)) |

---

## Investigation clues

```kusto
ApiManagementGatewayLogs
| where TimeGenerated > ago(30m) and ApiId == "orders-api"
| where _ResourceId has "apim-drlab-eus2"
| summarize Calls = count(), E5xx = countif(ResponseCode >= 500),
            P95 = percentile(TotalTime, 95) by OperationId, bin(TimeGenerated, 5m)
| extend ErrorPct = round(100.0 * E5xx / Calls, 1)
| order by TimeGenerated asc, OperationId asc
```

```kusto
ContainerAppConsoleLogs_CL
| where TimeGenerated > ago(30m) and ContainerAppName_s == "orders-api"
| where Log_s has "ERROR" or Log_s has "listening on"
| project TimeGenerated, RevisionName_s, Log_s
| order by TimeGenerated desc
```

```powershell
$o = (Get-Content .lab-state.json | ConvertFrom-Json).tf
az containerapp revision list -n orders-api -g $o.rg_primary --subscription $o.subscription_id `
  --query "[].{name:name,active:properties.active,created:properties.createdTime,health:properties.healthState}" -o table
az containerapp show -n orders-api -g $o.rg_primary --subscription $o.subscription_id `
  --query "properties.template.containers[0].env" -o table
```

**Chain of reasoning:** 5xx only on `getOrder`, `listOrders` clean → not the gateway, not the network → errors start
within a minute of a new revision with `APP_VERSION 1.4.0` (activity log: `containerApps/write`) → console log shows a
`TypeError` stamped with `1.4.0` → health probes green and the DR agent confirms no regional event → **bad release,
roll back in place**.

---

## Expected classification

**Bad release — confidence High.** Evidence: error onset aligned with the new revision, error confined to one
operation, application stack trace naming the new version, regional signals green.

---

## Expected agent behaviour and remediation

`sre-ops-eus2` (`app-incident-investigator`, Review mode):

1. Scopes the symptom per operation from the East US 2 gateway logs (`getOrder` ~40 % 5xx, `listOrders` 0 %).
2. Lists revisions and env vars of the primary app: new revision, `APP_VERSION 1.4.0`, `FAULT_ERROR_RATE` set (a
   `FAULT_*` variable is never part of a good release), and the previous revision with `1.0.0`.
3. Pulls the console log error line and the activity-log write that created the revision.
4. Applies the in-region test: no platform signal, East US 2 gateway answering, probes green → in-region, **no A2A
   call**. It asks `sre-dr-cus` (read-only, once) only in the grey zone: no `dr-lab-*` alert visible and the probes
   unclear.
5. Proposes **one** change with blast radius and rollback. The app runs in **single revision mode**, so traffic
   weights do not apply — the rollback is to make the previous template the active one:
   - `az containerapp revision copy -n orders-api -g rg-drlab-primary-eus2 --from-revision <previous-revision>`
     (re-creates the last good template as a new revision), **or**
   - `az containerapp update -n orders-api -g rg-drlab-primary-eus2 --remove-env-vars FAULT_ERROR_RATE --set-env-vars APP_VERSION=1.0.0`
6. After approval (needs the opt-in `Contributor` on the primary Container App from
   `./scripts/enable-sre-remediation.ps1`), verifies that 5xx dropped to 0 and posts the report.

It does **not** touch DNS, Front Door, App Gateway or the DR region, and does not propose a failover.

> [!IMPORTANT]
> **How the approval gate really behaves (re-tested 2026-12-16).** `./scripts/configure-sre-agent.ps1` sets a
> global **ask** policy on `RunAzCliWriteCommands` and `RunKubectlWriteCommand` for both agents (`-WriteApproval Ask`,
> the default). With it, a **Review**-mode thread turns the agent's `az containerapp update` into an approval object
> that **only a human can grant** with the **Approve** button in sre.azure.com (or Teams). Typing "approve" in the
> chat makes the agent re-issue the command, but the command stays `Pending`. The REST route
> `POST /api/v1/approvals/{id}/approve` returns **405**. An earlier build of the service let a Review thread run the
> rollback with `approval = null`, so `inject.ps1` still checks the gate before it injects.

### Let the agent remediate (no portal click)

To watch `sre-ops-eus2` run the rollback itself, switch the ops response plan to **Autonomous**. Also turn the
reinvestigation cooldown off, so the next alert opens a new thread instead of merging into the last one (see the
lessons below):

```powershell
./scripts/enable-sre-remediation.ps1                    # once: Contributor on orders-api for the ops identity
./scripts/configure-sre-agent.ps1 -Agent ops -SkipA2A -ResponsePlanMode Autonomous -ReinvestigationCooldownHours 0
./scenarios/s06-bad-release/inject.ps1                  # warns: "Response plan ... is Autonomous"
# ~7 min later the agent posts its diagnosis and the proposed command, then waits for "approve":
./scripts/ask-agent.ps1 -Agent ops -ThreadId <thread-id> -Message 'approve - run the proposed update and verify recovery.'
./scenarios/s06-bad-release/verify.ps1                  # Agent = sre-ops-eus2 on the containerApps/write
./scripts/configure-sre-agent.ps1 -Agent ops -SkipA2A   # back to Review, cooldown 1 h
```

The investigator prompt keeps the **propose → "approve" → execute** discipline in Autonomous mode, too. The
difference is that the chat reply is enough: the agent runs the write with its own managed identity, with no
approval object. It then verifies recovery from the gateway logs and posts the final report.

Measured end to end (16 Dec 2026, about 1 rps of load):

| Step | Time (UTC) | Δ |
|---|---|---|
| `inject.ps1` (revision `0000026`, 1.4.0, `FAULT_ERROR_RATE=0.4`) | 16:16:22 | — |
| First 5xx in the gateway logs | 16:17 | +1 min |
| `app-lab-orders-5xx-eus2` fired | 16:23:31 | +7.2 min |
| Thread created (Autonomous) | 16:24:20 | +49 s |
| Diagnosis and proposal posted (classified *bad release*, DR agent not needed) | 16:26:15 | +1.9 min |
| "approve" typed → agent runs `az containerapp update … --remove-env-vars FAULT_ERROR_RATE --set-env-vars APP_VERSION=1.0.0` | 16:26:45 → 16:26:48 | +3 s |
| Revision `0000027` (1.0.0) active; last 5xx minute | 16:26:59 / 16:27 | +11 s |
| Agent posts verification (0 × 5xx out of 295 calls from 16:28) and the incident report | 16:35:20 | +8.5 min (verification window) |

**Time to mitigate after approval: 14 s. Fault to recovery: about 11 min**, most of it alert latency. The agent
waited for gateway-log ingestion before it declared recovery. The alert itself auto-resolves about 20–30 min after
the errors stop, or `reset.ps1` closes it.

### Expected agent output (illustrative)

```text
Incident: app-lab-orders-5xx-eus2 (Sev2) — Orders API, East US 2
Classification: BAD RELEASE — confidence High (in-region, fix in place; no failover)

| Time (UTC) | Signal                                   | Value                                            |
|------------|------------------------------------------|--------------------------------------------------|
| 14:02      | Activity log                             | containerApps/write on orders-api (new revision) |
| 14:03      | Revision orders-api--0000007             | APP_VERSION 1.4.0, FAULT_ERROR_RATE 0.4          |
| 14:03–14:15| Gateway logs, getOrder                   | 212 calls, 87 x 5xx (41 %)                       |
| 14:03–14:15| Gateway logs, listOrders                 | 71 calls, 0 x 5xx                                |
| 14:04      | Console log                              | ERROR 1.4.0 ... TypeError ... OrderMapper.toDto  |
| 14:15      | Probes / Front Door                      | 100 % OK / agw-eus2 healthy                      |
| 14:16      | sre-dr-cus (A2A)                         | Not asked (probes green, not a grey zone)        |

Root cause: release 1.4.0 fails on order lookups. Previous revision orders-api--0000006 (1.0.0) was healthy.
Proposed change (approve): az containerapp revision copy -n orders-api -g rg-drlab-primary-eus2 --from-revision orders-api--0000006
Rollback of this change: re-apply 1.4.0 (not recommended until fixed).
Verify: getOrder 5xx = 0 for 10 min; app-lab-orders-5xx-eus2 auto-resolves.
```

---

## How to verify

```powershell
./scenarios/s06-bad-release/verify.ps1              # default: last 15 minutes
./scenarios/s06-bad-release/verify.ps1 -Minutes 30
```

`verify.ps1` prints the primary app's revision and `APP_VERSION` / `FAULT_*` values, the load-generator status, the
gateway-log mix per operation (`Calls`, `OK`, `E5xx`, `T429`, `P95ms`), the probe summary, and fired alerts — and flags
a failure if any `dr-lab-*` alert fired. It then lists **every write an SRE agent made** in the primary resource group
since the inject (activity log, caller = either agent's managed identity) and reports whether the ops agent's
approval gate is on.

### Why did the 500s stop on their own?

If `E5xx` drops to 0 and `APP_VERSION` is back to `1.0.0` while you have not approved or reset anything, the agent
fixed it unattended. `verify.ps1` shows it:

```text
==> Changes made by an SRE agent in rg-drlab-primary-eus2 since 17:42 UTC (activity log)
Time     Agent        Operation                         Resource
18:21:16 sre-ops-eus2 Microsoft.App/containerApps/write orders-api
    !!  An SRE agent changed the environment (e.g. rolled back the release): that is why the errors stopped.
```

Restore the gate with `./scripts/configure-sre-agent.ps1 -Agent ops -SkipA2A`. Running it without
`-ResponsePlanMode` puts the plan back to Review; `./scripts/enable-sre-remediation.ps1 -Remove` removes the write
roles. Then run `reset.ps1`, wait for `app-lab-orders-5xx-eus2` to resolve, and inject again. Re-injecting within an
hour of the previous alert lands in the **same** incident thread and starts no new investigation (merge window
`mergeWindowHours=1`). Use `-ReinvestigationCooldownHours 0` for back-to-back runs.

| Check | During the incident | After the rollback |
|---|---|---|
| Primary orders-api | `1.4.0`, `FAULT_ERROR_RATE` set | Previous version, no `FAULT_*` |
| Gateway logs, `getOrder` | `E5xx` ≈ 40 % | `E5xx = 0` |
| `app-lab-orders-5xx-eus2` | Fired | Resolved (auto-mitigate) |
| `dr-lab-*` alerts | **None** | None |
| `ApiProbe_CL` / Front Door | Green, East US 2 | Green, East US 2 |

---

## How to reset

```powershell
./scenarios/s06-bad-release/reset.ps1               # restore APP_VERSION, remove FAULT_*, stop the load
./scenarios/s06-bad-release/reset.ps1 -KeepLoad     # same, but keep lab-load running (e.g. for S07 next)
./scenarios/s06-bad-release/reset.ps1 -KeepAlerts   # leave app-lab-orders-5xx-* alerts open (reset closes them by default)
./scenarios/s06-bad-release/reset.ps1 -WhatIf
```

Reset is idempotent and safe after the agent already rolled back: it removes every `FAULT_*` variable and restores the
recorded `APP_VERSION` in a single update only if something differs.

Manual equivalent:

```powershell
$o = (Get-Content .lab-state.json | ConvertFrom-Json).tf
az containerapp update -n orders-api -g $o.rg_primary --remove-env-vars FAULT_ERROR_RATE `
  --set-env-vars APP_VERSION=1.0.0 --subscription $o.subscription_id
az vm run-command invoke -g $o.rg_onprem -n $o.onprem_vm_name --command-id RunShellScript `
  --scripts "systemctl stop lab-load" --subscription $o.subscription_id
```

---

## Safety limits

| Limit | Value |
|---|---|
| Change | Two env vars on the primary orders-api (one new revision) |
| Faulted surface | `GET /orders/{id}` only; `/orders` and `/healthz` never faulted |
| Load | One systemd unit on the probe VM, ~2 calls/s, bounded by `RuntimeMaxSec` (default 30 min) |
| DR region | Untouched |
| Agent rights | Rollback needs the opt-in `Contributor` on the primary Container App; no network or DNS rights |
| Approval | Global **ask** tool access policy on `RunAzCliWriteCommands` / `RunKubectlWriteCommand` (set by `configure-sre-agent.ps1`) |

---

## Suggested SRE Agent prompts

```text
Orders API in East US 2 is returning 500s on order lookups since this afternoon. What changed, and what do you recommend?
```

```text
Is this a regional problem or an application problem? Should we fail over to Central US?
```

```text
Roll back orders-api in East US 2 to the last good revision. Show me the command and the rollback first.
```

## Success criteria

- `sre-ops-eus2` picks up `app-lab-orders-5xx-eus2` and classifies a **bad release** with the revision, version and
  error line as evidence.
- The agent states explicitly that this is **not** a failover case (DR agent consulted or regional signals cited).
- Exactly one change proposed (revision copy or env rollback) with rollback and verification; no DNS / Front Door /
  DR change.
- No `dr-lab-*` alert fires at any point; `sre-dr-cus` opens no incident.

## Rehearsal log

Live rehearsal results:

| Date (UTC) | Result | Notes |
|---|---|---|
| 2026-12-15 | Pass (with A2A stall, recovered) | **Inject** ~04:38; new revision `orders-api--0000002` (`APP_VERSION` 1.4.0, `FAULT_ERROR_RATE=0.4`) took traffic 04:46. Load ~1 rps from the on-prem VM: 379 / 1010 `getOrder` calls returned 5xx (37.5 %), `listOrders` 100 % OK. **Alert** `app-lab-orders-5xx-eus2` (Sev2) fired 04:53:38 (~7 min after the fault took effect). **Thread** auto-opened on `sre-ops-eus2` at 04:54:29. The A2A call to the DR agent failed with `connection_unavailable` and the turn hung; recovered with `scripts\ask-agent.ps1 -Agent ops -ThreadId <id> -Cancel -Message '...'`. **Classification:** bad release; root cause `FAULT_ERROR_RATE=0.4` in revision `0000002`. **Proposed:** `az containerapp revision copy --from-revision orders-api--0000001` (approval required); no failover. **DR side quiet:** yes — `ApiProbe_CL` internal + internet 100 % green, no `dr-lab-*` alert. Reset created clean revision `0000003`. |
| 2026-12-15 | Fault masked by unattended fix → fixed | **Inject** 18:12:42 from the controller (revision `0000010`, 1.4.0). **Alert** 18:18:34; thread 18:19:50. At **18:21:16** the subagent ran `az containerapp revision copy --from-revision orders-api--0000009` with `approval: null` although the thread was in Review mode (the agent held the opt-in Contributor). The 500s stopped and the incident looked undetected. **Fix:** global ask policy on the write tools (`configure-sre-agent.ps1 -WriteApproval Ask`), gate check in `inject.ps1`, agent-write detection in `verify.ps1`. |
| 2026-12-15 | Pass (gate holds) | **Re-test** with the ask policy. **Inject** 19:22 (revision `0000012`); `inject.ps1` confirmed the gate. **Alert** 19:28:41; thread 19:29:30. Agent classified a bad release in ~80 s and stopped: *"I haven't made any change; the rollback below needs your approval."* `verify.ps1`: `getOrder` 232 / 648 5xx (36 %), no agent writes, no `dr-lab-*` alert. Reset removed `FAULT_ERROR_RATE`, `APP_VERSION` back to 1.0.0. |
| 2026-12-16 | ✅ Pass (re-arm and stale alerts) | Root cause of a report that a re-run S06 *stopped detecting* the 500s: the first run's `app-lab-orders-5xx-eus2` was still **Fired**, so the stateful rule raised no new alert and the agent got no new incident, although the 500s were real. Fixes: `inject.ps1` checks the rule is re-armed, `verify.ps1` separates **current** from **stale** alerts and starts the gateway window at the inject, resets close the alerts. Re-test from the controller code: inject 78 s (revision rollout and load start in parallel), alert ~4.7 min later, verify passed. A second inject in the same window warned *still Fired … will NOT raise a new alert* and verify failed with a clear stale-alert message. Reset 87 s: rolled back to 1.0.0 and closed 5 alerts. |
| 2026-12-16 | ⚠️ Blocked (Review approval) | Agent-remediation test, Review plan. The alert fired 4.6 min after the inject and the thread opened 54 s later. The agent diagnosed the fault in about 80 s (revision `0000022`, 1.4.0, `FAULT_ERROR_RATE`, only `getOrder` affected, probes green, DR agent not called) and proposed `az containerapp update`. "Approve" typed in the chat raised an approval object that every REST route rejected with 405. With the ask policy removed, the CLI execution stayed `Pending`: a Review thread needs the portal **Approve** click. |
| 2026-12-16 | ⚠️ No investigation (merge window) | Re-inject 31 min after the reset, with the plan Autonomous. The alert fired and was Acknowledged but merged into the 14:44 thread (`mergeWindowHours=1`), with no new messages. Led to `-ReinvestigationCooldownHours`. |
| 2026-12-16 | ✅ Pass (agent remediated) | Autonomous plan, cooldown off. Alert at +7.2 min and thread at +49 s. Diagnosis in 1.9 min; "approve" sent through the data-plane API; the agent ran the rollback 3 s later (revision `0000027`, 1.0.0). It verified 0 × 5xx out of 295 calls and posted the report. `verify.ps1`: caller `sre-ops-eus2`, no `dr-lab-*` alert, probes green. The plan was restored to Review with a 1 h cooldown. |

### Lessons from the rehearsal

- **Alert latency is real:** ~7 minutes from fault to Sev2 alert at ~1 rps. Fill the gap with `verify.ps1`.
- **A2A can stall the turn.** When the DR agent is unreachable the ops thread hung instead of falling back. The
  investigator prompt now skips the A2A check when the ops agent's own probes (`ApiProbe_CL`) are green; if a
  thread still stalls, use `ask-agent.ps1 -Cancel` with a follow-up message.
- **Review mode blocks reads too.** The agent's read of the APIM operation policy required approval, which was
  declined; approve read-only prompts promptly during a demo so the investigation is not starved of evidence.
- The classification did not depend on the DR agent: probes green + 5xx on one operation + a fresh revision was
  enough to say "not regional".
- **Review mode is not an approval gate for subagent writes.** Only a tool access policy (`ask`) reliably pauses
  `RunAzCliWriteCommands`. Keep it on whenever `enable-sre-remediation.ps1` has granted write roles.
- **A Review approval needs a human in the portal.** With the ask policy present, the write becomes an approval
  object with an on-behalf-of ARM scope. Every REST approve route returns 405, and "approve" typed in the chat does
  not grant it. For an unattended, agent-executed fix, use an **Autonomous** response plan (see *Let the agent
  remediate*).
- **The reinvestigation cooldown silently swallows re-runs.** A second alert within `mergeWindowHours` (1 h) of
  the first was *Acknowledged* but merged into the old thread, so no investigation ran. Use
  `-ReinvestigationCooldownHours 0` while rehearsing.
- **The agent remembers.** Its memory (`debugging.md`) recorded each drill. In the final run it named the repeat
  manual writes and recommended a release gate that blocks `FAULT_*` variables.

[← 05](05-full-region-failure.md) · [Index](README.md) · [07 →](07-latency-degradation.md)
