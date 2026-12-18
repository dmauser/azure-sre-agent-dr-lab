# Scenario 07 — Latency degradation (East US 2)

| | |
|---|---|
| **ID** | 07 |
| **Category** | In-region · Performance |
| **Severity** | Sev3 (escalates to the DR agent only in the escalation variant) |
| **Fault** | Primary Container App `orders-api` gets `FAULT_LATENCY_MS=2000` (new revision): every `/orders` and `/orders/{id}` call is delayed ~2 s (±20 % jitter) but still returns **200**; `/healthz` is never delayed |
| **Alert rule** | `app-lab-orders-latency-eus2` (Sev3) |
| **Time to symptom** | 30–60 s (new revision becomes ready) |
| **Time to alert** | ~5–12 min (gateway-log ingestion + 5-min evaluation over a 10-min window) |
| **Handled by** | East US 2: `sre-ops-eus2` → subagent `app-incident-investigator` (response plan `app-lab-orders-latency-eus2`) |
| **Central US** | The same alert in Central US (`app-lab-orders-latency-cus`) is handled by the DR agent `sre-dr-cus` → subagent `app-incident-investigator-cus` (response plan `app-lab-orders-latency-cus`). To exercise it, fail over first: the inject targets the primary and `lab-load` goes through the active region |
| **Failover?** | **No** — fix in place (rollback / scale out). Escalation variant: DR agent takes over only when latency turns into unreachability |
| **Dedupe** | Only `app-lab-orders-latency-eus2` fires at 2 s (probe 200). At ≥ ~8 s the probe times out and `dr-lab-api-unreachable-*` can fire too: `regional-failover` Step 0b sees the East US 2 gateway answering and no platform signal and stands down; ops keeps it. In the escalation (+ S01 deny) ops sees the platform signal and hands off |
| **Scripts** | [`scenarios/s07-latency-degradation/`](../../scenarios/s07-latency-degradation/) |

---

## The story

Nothing is failing. Every call succeeds — it just takes two seconds instead of twenty milliseconds. Users notice before
dashboards do: checkout spinners, client timeouts in downstream systems, retry storms waiting to happen.

Slow-but-up is the grey zone between "the app is fine" and "the region is down", and it is where teams most often reach
for the wrong lever. This scenario shows the ops agent proving *where* the time is spent (backend vs. gateway vs.
network) from APIM's own timing columns, tying it to a configuration change, and fixing it in place — while the DR
agent, whose signals are all green, correctly does nothing.

---

## Why this is not a failover

| Signal | Value during S07 | Why |
|---|---|---|
| `/healthz` and `/health/deep` | 200, fast | Health endpoints are never delayed |
| App Gateway probe / Front Door origin health | Healthy | They only test `/health/deep` → `/healthz` |
| `ApiProbe_CL` | `Status 200`, `LatencyMs` ≈ 2000 | The probe calls `GET /orders` with a 10 s timeout — slow but successful |
| `dr-lab-*` alerts | Quiet | They key on *unreachability* (`Status == 0`) and Service Health, not on latency |
| `app-lab-orders-latency-eus2` | **Fires** | p95 `TotalTime` > 1000 ms on real traffic |

Failing over would move traffic to a region running the same code and config, for a problem that is reversible in one
command. **Decision boundary:** up-but-slow → ops agent, fix in place; unreachable → DR agent. See
[ARCHITECTURE.md](../ARCHITECTURE.md#in-region-vs-regional-incidents).

---

## Architecture involved

<details open>
<summary><b>Diagram: Architecture involved</b> (click to collapse/expand)</summary>

```mermaid
flowchart LR
  INJ[inject.ps1] -->|FAULT_LATENCY_MS=2000| ACA1[orders-api · East US 2<br/>new revision]
  VM[On-prem VM<br/>lab-load + probe] -->|api.contoso.internal| APIM1[APIM East US 2]
  APIM1 -->|BackendTime ≈ 2000 ms| ACA1
  APIM1 --> GL[(ApiManagementGatewayLogs<br/>TotalTime ≈ BackendTime)]
  GL --> AL[app-lab-orders-latency-eus2<br/>Sev3]
  AL --> OPS[sre-ops-eus2 · app-incident-investigator]
  OPS -.A2A read-only, grey zone only: regional?.-> DR[sre-dr-cus]
  OPS -->|proposes, human approves| FIX[remove FAULT_LATENCY_MS<br/>or restart / scale out]
  AFD[Front Door /health/deep] -->|healthy, fast| AGW1[agw-eus2]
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
  I->>A: containerapp update FAULT_LATENCY_MS=2000 → new revision
  I->>L: start load (30 min)
  L->>A: all calls 200, ~2 s each
  AM->>OPS: app-lab-orders-latency-eus2 (Sev3) after ~5–12 min
  OPS->>OPS: p95 by operation · BackendTime vs TotalTime · revisions/env · replica metrics
  opt grey zone only (no dr-lab-* visible, probes unclear)
    OPS-)DR: A2A: regional event in East US 2?
    DR--)OPS: NO — probes 200, Front Door healthy
  end
  OPS->>H: Backend-induced latency after config change. Proposed: remove FAULT_LATENCY_MS
  H-->>OPS: approve
  OPS->>A: az containerapp update --remove-env-vars FAULT_LATENCY_MS
  OPS->>H: verify: p95 back < 100 ms, alert auto-resolves
```

</details>

---

## How to activate

```powershell
./scenarios/s07-latency-degradation/inject.ps1                    # 2000 ms, 30 min of load
./scenarios/s07-latency-degradation/inject.ps1 -LatencyMs 5000    # slower (still below the 10 s probe timeout)
./scenarios/s07-latency-degradation/inject.ps1 -NoLoad            # bring your own traffic
./scenarios/s07-latency-degradation/inject.ps1 -WhatIf
```

| Parameter | Default | Meaning |
|---|---|---|
| `-LatencyMs` | `2000` | Added delay per `/orders*` call (`FAULT_LATENCY_MS`, ±20 % jitter) |
| `-LoadMinutes` | `30` | Duration of the on-prem load generator (`lab-load`) |
| `-NoLoad` | off | Do not start the load generator |
| `-WhatIf` | off | Show what would change, change nothing |

The Scenario Controller ([CONTROLLER.md](../CONTROLLER.md)) exposes the same inject/reset as a card.

---

## Expected symptoms

| Where | What you see |
|---|---|
| `verify.ps1` → primary orders-api | New revision, `FAULT_LATENCY_MS = 2000` |
| `verify.ps1` → gateway logs | `OK` = `Calls`, `P95ms` ≈ 2000–2400 on both `listOrders` and `getOrder` |
| `ApiProbe_CL` | `Status 200`, `LatencyMs` ≈ 2000, `ApimRegion = East US 2` |
| `watch-lab.ps1` | Green but slow; no region change |
| Fired alerts | `app-lab-orders-latency-eus2`; **no** `dr-lab-*` |

---

## Expected alerts and timeline

| Alert | Severity | Condition (per region, over `ApiManagementGatewayLogs`, `ApiId == "orders-api"`) |
|---|---|---|
| `app-lab-orders-5xx-<eus2\|cus>` | Sev2 | `Total >= 20` and `Errors (ResponseCode >= 500 and BackendResponseCode >= 500, i.e. returned by the backend) >= 10` and `Errors / Total >= 5 %` |
| **`app-lab-orders-latency-<eus2\|cus>`** | **Sev3** | `Total >= 20` and p95 `TotalTime > 1000` ms |
| `app-lab-orders-throttled-<eus2\|cus>` | Sev3 | `>= 10` responses with `ResponseCode == 429` |

All `app-lab-orders-*` rules: evaluated every 5 min over 10 min (`PT5M` / `PT10M`), auto-mitigate, handled
region-locally: `-eus2` by the ops agent (`app-incident-investigator`), `-cus` by the DR agent
(`app-incident-investigator-cus`).

| T + | Event |
|---|---|
| 0:00 | Inject; new revision provisioning |
| 0:30–1:00 | Calls take ~2 s |
| 2–5 min | Slow requests visible in `ApiManagementGatewayLogs` |
| **5–12 min** | `app-lab-orders-latency-eus2` fires |
| + 3–6 min | Ops-agent investigation with the fix proposal |
| After the fix | p95 back to baseline immediately; the alert condition resolves after a clean 10-min window plus three 5-min evaluations (≈ 20–30 min). The alert status stays *Acknowledged* until closed ([why](../TROUBLESHOOTING.md#alert-stays-acknowledged-after-the-fix)) |

### What to watch

Workbook *DR Lab — Regional Failover*, section **6. In-region health** ([WORKBOOK.md](../WORKBOOK.md#section-6-in-region-health-s06s09)):

| Panel | During S07 |
|---|---|
| `inregion-latency` | `East US 2 p95 total (client to APIM)` and `East US 2 p95 backend (orders-api)` rise **together** to ≈ 2 s: the time is spent in orders-api, not in APIM |
| `inregion-summary` | `ApimOverheadMs` stays small; `ErrorPct` stays 0 (every call still returns 200) |
| `inregion-revisions` | A new East US 2 revision with `Faults latencyMs=2000` |
| `inregion-replicas-primary` | Replicas unchanged, restarts 0: no capacity problem, so scaling out is not the fix |
| `inregion-alerts` | `app-lab-orders-latency-eus2` *Fired*, then *Resolved* after the fix |

---

## Investigation clues

The key evidence is APIM's timing split: `TotalTime` is end-to-end at the gateway, `BackendTime` is the time waiting on
the backend. **BackendTime ≈ TotalTime** means the gateway, network and client are not the problem.

```kusto
ApiManagementGatewayLogs
| where TimeGenerated > ago(30m) and ApiId == "orders-api"
| where _ResourceId has "apim-drlab-eus2"
| summarize Calls = count(),
            P95Total   = percentile(TotalTime, 95),
            P95Backend = percentile(BackendTime, 95),
            OK = countif(ResponseCode < 400)
          by OperationId, bin(TimeGenerated, 5m)
| extend GatewayOverheadMs = P95Total - P95Backend
| order by TimeGenerated asc, OperationId asc
```

```powershell
$o = (Get-Content .lab-state.json | ConvertFrom-Json).tf
az containerapp revision list -n orders-api -g $o.rg_primary --subscription $o.subscription_id `
  --query "[].{name:name,created:properties.createdTime,replicas:properties.replicas}" -o table
az containerapp show -n orders-api -g $o.rg_primary --subscription $o.subscription_id `
  --query "properties.template.containers[0].env[?starts_with(name,'FAULT_')]" -o table
```

**Chain of reasoning:** all operations slow, all 200 → not an outage → `BackendTime ≈ TotalTime` → time is spent in the
Container App → onset aligned with a new revision whose only change is `FAULT_LATENCY_MS` → CPU/memory/replica count
normal (not saturation) → DR agent: no regional event → **config-induced latency, roll back in place**.

---

## Expected classification

**In-region performance degradation caused by a configuration change — confidence High.** If no change explained it
(no new revision, metrics show saturation), the classification would be **capacity** and the proposal a restart or
scale-out.

---

## Expected agent behaviour and remediation

`sre-ops-eus2` (`app-incident-investigator`, Review mode):

1. p95 by operation from the East US 2 gateway logs; `BackendTime` vs `TotalTime` to place the latency in the backend.
2. Revisions and env vars of the primary app → new revision with `FAULT_LATENCY_MS=2000`.
3. Replica count, CPU and memory → not saturated.
4. In-region test: no platform signal, gateway answering, probes 200 → in-region, **no A2A call**. It asks
   `sre-dr-cus` (read-only, once) only in the grey zone: no `dr-lab-*` alert visible and the probes unclear.
5. Proposes **one** change:
   - Preferred: `az containerapp update -n orders-api -g rg-drlab-primary-eus2 --remove-env-vars FAULT_LATENCY_MS`
     (or `az containerapp revision copy --from-revision <previous>`).
   - If no change explained it: restart the active revision, or scale out
     (`az containerapp update -n orders-api -g rg-drlab-primary-eus2 --min-replicas 2`).
6. After approval, verifies p95 back to baseline and the alert resolving.

### Expected agent output (illustrative)

```text
Incident: app-lab-orders-latency-eus2 (Sev3) — Orders API, East US 2
Classification: IN-REGION LATENCY (config change) — confidence High; no failover

| Window (UTC) | Operation  | Calls | p95 Total | p95 Backend | 5xx |
|--------------|------------|-------|-----------|-------------|-----|
| 10:00–10:05  | getOrder   | 448   | 21 ms     | 14 ms       | 0   |
| 10:10–10:15  | getOrder   | 112   | 2391 ms   | 2384 ms     | 0   |
| 10:10–10:15  | listOrders | 37    | 2402 ms   | 2395 ms     | 0   |

Backend time accounts for >99 % of total: the delay is inside orders-api, not APIM or the network.
Change: revision orders-api--0000009 at 10:06 added FAULT_LATENCY_MS=2000. Replicas 1, CPU 3 %, memory 9 % (not saturated).
sre-dr-cus: not asked (probes 200, no platform signal — not a grey zone).
Proposed change (approve): az containerapp update -n orders-api -g rg-drlab-primary-eus2 --remove-env-vars FAULT_LATENCY_MS
Rollback: re-add the variable. Verify: p95 < 100 ms for 10 min; alert auto-resolves.
```

---

## Escalation variant — when slow becomes down

The lab draws the line explicitly, and this variant lets you show it. While S07 is active, the inject script suggests:

```powershell
./scenarios/s01-apim-region-outage/inject.ps1      # optional, while S07 is still active
```

Now East US 2 is not just slow but **unreachable**: probes fail (`Status 0`), `dr-lab-*` alerts fire, and the DR agent
(`sre-dr-cus`) opens its own incident. The expected hand-off:

| Step | Ops agent (`sre-ops-eus2`) | DR agent (`sre-dr-cus`) |
|---|---|---|
| 1 | Investigating latency (`app-lab-orders-latency-eus2`) | — |
| 2 | Sees the S01 `chaos-*` deny / `dr-lab-*` firing → regional: **no A2A call** (defers) | `dr-lab-*` fired; classifies region outage, runs the S01 playbook |
| 3 | **Stops app troubleshooting**, notes the hand-off in its thread, makes no further changes | Owns the incident: failover proposal, approval, verification |
| 4 | After failback, the latency fault is still on the primary app → back to the ops agent | — |

Reset both scenarios afterwards (S01 first, then S07, or simply `./scripts/reset-lab.ps1`).

> **Not scripted / not rehearsed — discussion only.** With `-LatencyMs` above ~8300 (+20 % jitter) the probe's 10 s
> timeout turns slow into `Status 0`, which can trip `dr-lab-api-unreachable-internal` on its own. That is a single
> signal: Front Door and App Gateway stay healthy (they only test `/healthz`), there is no Service Health event and the
> East US 2 gateway still logs the requests. `regional-failover` Step 0b applies the shared in-region test (gateway
> answering, no platform signal), posts "in-region, owned by the ops agent" and stops — no A2A, no failover — while
> the ops agent keeps the latency incident.

---

## How to verify

```powershell
./scenarios/s07-latency-degradation/verify.ps1
./scenarios/s07-latency-degradation/verify.ps1 -Minutes 30
```

| Check | During the incident | After the fix |
|---|---|---|
| Primary orders-api | `FAULT_LATENCY_MS = 2000` | No `FAULT_*` |
| Gateway logs | `P95ms` ≈ 2000+, all OK | `P95ms` < 100 |
| `app-lab-orders-latency-eus2` | Fired | Resolved |
| `ApiProbe_CL` | `Status 200`, ~2000 ms | `Status 200`, tens of ms |
| `dr-lab-*` alerts | **None** (unless running the escalation variant) | None |

---

## How to reset

```powershell
./scenarios/s07-latency-degradation/reset.ps1               # remove FAULT_LATENCY_MS, stop the load
./scenarios/s07-latency-degradation/reset.ps1 -KeepLoad
./scenarios/s07-latency-degradation/reset.ps1 -KeepAlerts   # leave app-lab-orders-latency-* alerts open (reset closes them by default)
./scenarios/s07-latency-degradation/reset.ps1 -WhatIf
```

Reset is idempotent: it removes every `FAULT_*` variable from the primary app (no-op if the agent already did) and
stops `lab-load` unless `-KeepLoad`.

Manual equivalent:

```powershell
$o = (Get-Content .lab-state.json | ConvertFrom-Json).tf
az containerapp update -n orders-api -g $o.rg_primary --remove-env-vars FAULT_LATENCY_MS --subscription $o.subscription_id
az vm run-command invoke -g $o.rg_onprem -n $o.onprem_vm_name --command-id RunShellScript `
  --scripts "systemctl stop lab-load" --subscription $o.subscription_id
```

---

## Safety limits

| Limit | Value |
|---|---|
| Change | One env var on the primary orders-api (one new revision) |
| Requests | All still succeed; `/healthz` never delayed |
| Default delay | 2000 ms, well below the probe's 10 s timeout (so no `dr-lab-*` signal) |
| Load | `lab-load` on the probe VM, ~2 calls/s, auto-stops after `-LoadMinutes` |
| DR region | Untouched |

---

## Suggested SRE Agent prompts

```text
Orders API in East US 2 is slow but not failing. Where is the time being spent, and what changed?
```

```text
Is the latency in APIM, the network, or the backend? Show me the numbers.
```

```text
Should we fail over to Central US because of the latency? Explain why or why not.
```

## Success criteria

- `sre-ops-eus2` picks up `app-lab-orders-latency-eus2`, shows `BackendTime ≈ TotalTime`, and links the onset to the
  `FAULT_LATENCY_MS` revision.
- One fix proposed (remove the variable / revision copy; restart or scale out only if no change explains it).
- The agent explicitly rejects failover for slow-but-up; no `dr-lab-*` alert fires in the base scenario.
- In the escalation variant, the ops agent stops and hands off once the DR agent confirms a regional event.

## Rehearsal log

Live rehearsal results:

| Date (UTC) | Result | Notes |
|---|---|---|
| 2026-12-15 | Pass (with A2A stall, recovered) | **Inject** ~05:06–05:07: revision `orders-api--0000004` with `FAULT_LATENCY_MS=2000` (the S06 reset had created clean `0000003`). **p95** ~2.35 s on both operations vs ~5 ms baseline; `BackendTime ≈ TotalTime` (time spent in the backend); 0 × 5xx, 0 × 429. **Alert** `app-lab-orders-latency-eus2` (Sev3) fired 05:10:50; **thread** opened 05:11:41. Stalled again at the A2A step ("List configured remote agents"); recovered with `ask-agent.ps1 -Cancel`. **Classification:** config change on `0000004` — `FAULT_LATENCY_MS=2000`, found via the startup log line `FAULTS: latencyMs=2000` and the activity log. **Proposed:** `az containerapp update -n orders-api ... --remove-env-vars FAULT_LATENCY_MS` with rollback; recommended future rollbacks use revision copy from a known-good template; no failover. **DR side quiet:** yes — probes 100 % green (p95 ~2.5 s), no `dr-lab-*` alert. **Escalation variant:** not run. |
| 2026-12-16 17:50 | ✅ Pass (agent remediated) | Autonomous plan, cooldown off. Inject 17:50:29 (`FAULT_LATENCY_MS=2000`, revision `0000028`). Alert `app-lab-orders-latency-eus2` 17:55:54 (+5.4 min), thread 17:57:10. Diagnosed by 17:58:48 with a proposed `az containerapp update … --remove-env-vars FAULT_LATENCY_MS`. Chat approval 18:03:09 (`watch-agent-thread.ps1 -AutoApprove`); the agent ran the fix at 18:03:20 (activity log caller `sre-ops-eus2`), watched 6 clean minutes and reported at 18:12:33. |

### Lessons from the rehearsal

- `BackendTime ≈ TotalTime` plus the `FAULTS:` startup line made the root cause unambiguous — keep both visible in
  the demo.
- Probes stay green while slow: availability checks alone would never page here, which is the point of the scenario.
- Same A2A stall as S06 (fixed since: the investigator skips A2A when its own probes are green). If it recurs, use
  `ask-agent.ps1 -Cancel`.
- Each inject/reset cycle adds a revision; note the current revision number before you inject so the agent's
  evidence matches what you expect.

[← 06](06-bad-release.md) · [Index](README.md) · [08 →](08-apim-throttling.md)
