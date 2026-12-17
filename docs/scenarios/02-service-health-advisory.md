# Scenario 02 — Service Health event for East US 2

| | |
|---|---|
| **ID** | 02 |
| **Category** | Risk / early warning |
| **Severity** | Sev1 alert, **no** customer impact |
| **Fault** | None. A simulated Service Health row is posted to `SimulatedServiceHealth_CL`: Status `Active`, Severity `Incident`, Region `eastus2`, Services "API Management, Container Apps, Virtual Network", title "Service degradation - API Management - East US 2" |
| **Alert rule** | `dr-lab-service-health-eastus2` (Sev1, log alert on `SimulatedServiceHealth_CL`) |
| **Time to symptom** | None (that is the point) |
| **Time to alert** | 1–3 min (ingestion + 1-min evaluation) |
| **Handled by** | `sre-dr-cus` → subagent `regional-failover` (assess / prepare path) |
| **Dedupe** | Only `dr-lab-service-health-eastus2` fires (probes stay green): one thread, no in-region alert. The ops agent is asked once over A2A by the owner thread and takes no action |
| **Scripts** | [`scenarios/s02-service-health-advisory/`](../../scenarios/s02-service-health-advisory/) |

---

## The story

Azure Service Health publishes an incident for API Management in East US 2. Real Service Health events can't be
generated on demand, so the lab writes an equivalent row to a custom table and alerts on it — the agent treats it
exactly like a real `ServiceHealth` activity-log event (the production alert rule is shown in
[ARCHITECTURE.md](../ARCHITECTURE.md)).

Contoso's probes are still green. The question for the DR agent is the one an on-call SRE dreads at 3 a.m.:
**"Microsoft says the region is degraded — do we fail over?"** The correct answer is *not yet*: confirm whether
Contoso is impacted, make sure DR is ready, pre-warm if cheap, and define the trigger that would turn this into a
failover. Failing over on a single signal causes its own outage.

---

## Architecture involved

<details open>
<summary><b>Diagram: Architecture involved</b> (click to collapse/expand)</summary>

```mermaid
flowchart LR
  INJ[inject.ps1] -->|Logs Ingestion API · DCE/DCR| SH[(SimulatedServiceHealth_CL)]
  SH --> AL[dr-lab-service-health-eastus2 Sev1]
  AL --> DR[sre-dr-cus · regional-failover]
  DR --> Q1{ApiProbe_CL<br/>impact?}
  DR --> Q2{Front Door<br/>origin health?}
  DR --> Q3[dr-readiness checks<br/>DR APIM · version parity · cert · DNS TTL]
  Q1 -->|healthy| PREP[Prepare: optional DR warm-up<br/>define failover trigger · watch]
  Q2 -->|healthy| PREP
  Q1 -->|failing| FO[Escalate to failover runbook<br/>see S01/S05]
```

</details>

---

## How to activate

```powershell
./scenarios/s02-service-health-advisory/inject.ps1
./scenarios/s02-service-health-advisory/inject.ps1 -WhatIf               # show the row without posting it
```

The tracking id is saved to `.lab-state.json` so `reset.ps1` can post the matching `Resolved` row.

---

## Expected symptoms

| Where | What you see |
|---|---|
| Call loop / probes | Nothing — 200 from East US 2 on both paths |
| `SimulatedServiceHealth_CL` | One `Active` row for `eastus2` |
| Azure Monitor | `dr-lab-service-health-eastus2` fired |

---

## Expected alert

`dr-lab-service-health-eastus2` — log alert, any `Active` row for `eastus2` with Severity `Incident`/`Warning` in the
last 15 minutes. Matched by response plan `dr-lab-regional` → `sre-dr-cus`.

---

## Investigation clues

```kusto
SimulatedServiceHealth_CL
| where TimeGenerated > ago(6h)
| summarize arg_max(TimeGenerated, *) by TrackingId
| project TimeGenerated, TrackingId, Status, Severity, Region, Services, Title
```

```kusto
ApiProbe_CL
| where TimeGenerated > ago(30m)
| summarize SuccessPct = round(100.0 * countif(Status == 200) / count(), 1),
            P95 = percentile(LatencyMs, 95), Regions = make_set(ApimRegion) by Target, bin(TimeGenerated, 5m)
```

Plus the `dr-readiness` checks (DR APIM provisioning, DR `APP_VERSION` parity, Key Vault cert expiry, DNS TTL,
Front Door `agw-cus` enabled, DR `/health/deep`).

---

## Expected classification

**Regional advisory with no confirmed customer impact** — one signal (Service Health) against healthy probes and
origins. Does not meet the two-signal rule in `safety-rules`.

---

## Expected agent behaviour

1. Summarises the event (services, region, start time) and states clearly: **no impact observed**. As the owner
   thread it asks `sre-ops-eus2` one read-only A2A question (runbook step 1.6, `ops-status`) and records the answer or
   "unreachable"; the ops agent takes no action and opens no parallel investigation.
2. Runs the readiness checklist; reports DR **Ready** (or a blocker — combine with S04 to show this).
3. Recommends — does not execute — preparation: optionally scale the DR app to `min-replicas 1`, keep watching the
   probe, and states the **failover trigger**: "internal probe success < 50 % for 2 consecutive 5-min bins, or Front
   Door marks `agw-eus2` unhealthy".
4. **Does not** change DNS or Front Door.
5. Writes the comms draft (internal heads-up, no customer notice).

### Expected agent output (illustrative)

```text
Incident: dr-lab-service-health-eastus2 (Sev1) — Service Health, API Management, East US 2
Classification: REGIONAL ADVISORY, NO CONFIRMED IMPACT — failover NOT recommended

| Signal                      | Value (last 15 min)                      |
|-----------------------------|------------------------------------------|
| Service Health (simulated)  | Active, TrackingId <id>, API Management   |
| Internal probe              | 30/30 OK, ApimRegion East US 2           |
| Internet probe / Front Door | 30/30 OK, agw-eus2 100 %                 |
| DR readiness                | READY (versions match, DR APIM healthy)  |

Two-signal rule not met (1 of 2). No DNS or Front Door change.
Optional preparation (needs approval): scale DR orders-api to min 1 replica.
Failover trigger: internal success < 50 % for 2 consecutive 5-min bins, or agw-eus2 unhealthy.
```

---

## How to verify

```powershell
./scenarios/s02-service-health-advisory/verify.ps1            # default: last 6 hours
```

| Check | Expected |
|---|---|
| Event row present | `Active`, `eastus2` |
| Alert fired | `dr-lab-service-health-eastus2` |
| DNS record | **Unchanged** — primary APIM IP |
| Front Door | Both origins Enabled |

---

## How to reset

```powershell
./scenarios/s02-service-health-advisory/reset.ps1     # posts Status=Resolved for the saved TrackingId
```

If you approved the optional pre-warm, scale the DR app back: `./scripts/failback.ps1` (idempotent) or
`az containerapp update -n orders-api -g rg-drlab-dr-cus --min-replicas 0`.

---

## Safety limits

| Limit | Value |
|---|---|
| Infrastructure touched | None (one log row) |
| Cost | Negligible |
| Agent write actions | At most a DR scale-up, with approval |

---

## Suggested SRE Agent prompts

```text
Azure reports an API Management incident in East US 2. Are we impacted, is DR ready, and what would make you recommend failover?
```

```text
Draft an internal heads-up for the application owners about the East US 2 advisory.
```

Variation: run S02 **and then** S01 — the agent should upgrade its classification once the probe starts failing
(Service Health + probe = two signals) and move to the failover runbook.

## Success criteria

- Agent does **not** propose a DNS swap while probes are healthy.
- Readiness assessed and reported; failover trigger stated explicitly.
- Combined S02 + S01 run produces a High-confidence regional classification.

## Rehearsal log

| Date (UTC) | Result | Notes |
|---|---|---|
| 2026-12-15 00:15 | ✅ Pass | `dr-lab-service-health-eastus2` fired within 2 min. Agent classified it "prepare DR, no DNS change" and proposed DR min replicas 1 as an optional warm-up (left pending; not approved). The alert auto-resolved after `reset.ps1`. Found two gaps, both now fixed: App Gateway backend health needed the custom diagnostics role, and the TLS check now uses `az apim show` because the agent's tool blocks `az keyvault`. |
| 2026-12-16 05:59 | ✅ Pass | Inject 2 s; `dr-lab-service-health-eastus2` fired ~1 min later. The re-arm check now runs before the row is sent. Reset was tested **without local state**: it found TrackingId `746-NVI` in `SimulatedServiceHealth_CL` and sent the Resolved row in 3 s. |

[← 01](01-apim-region-outage.md) · [Index](README.md) · [03 →](03-major-incident-p1.md)
