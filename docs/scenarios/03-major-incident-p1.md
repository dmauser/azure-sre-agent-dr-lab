# Scenario 03 — Major incident P1 from ITSM

| | |
|---|---|
| **ID** | 03 |
| **Category** | Process / ITSM integration |
| **Severity** | P1 (ITSM priority) |
| **Fault** | None by default. A simulated ServiceNow "major incident" webhook is POSTed to the DR agent's HTTP trigger |
| **Trigger** | HTTP trigger `major-incident-p1` on `sre-dr-cus` (created by `configure-sre-agent.ps1`, id in `.lab-state.json`) |
| **Time to agent thread** | Seconds |
| **Handled by** | `sre-dr-cus` (trigger prompt → `regional-failover` Step 0: owner only if no `dr-lab-*` alert thread already owns the event, otherwise status only) |
| **Dedupe** | The P1 thread defers to any alert-owned `dr-lab-*` thread (observer, no A2A, no card). Without one, `regional-failover` Step 0b short-circuits an in-region East US 2 app fault to the ops agent instead of a parallel triage |
| **Scripts** | [`scenarios/s03-major-incident-p1/`](../../scenarios/s03-major-incident-p1/) · [`scripts/simulate-major-incident.ps1`](../../scripts/simulate-major-incident.ps1) |

---

## The story

At Contoso, the service desk owns major incidents. When users phone in "the Orders API is down", a P1 is opened in
ServiceNow and the Major Incident Response Process (MIRP) pages people. The new step: the MIRP automation also calls
the DR agent's HTTP trigger with the incident fields. Before the bridge call has even started, the agent has posted
an evidence-based answer to the first question everyone asks: **"Is this regional — and do we need DR?"**

The lab simulates the ServiceNow side with `simulate-major-incident.ps1`. In production the ServiceNow Business Rule
or Flow Designer REST step calls the same endpoint with a managed identity / app registration token.

---

## Architecture involved

<details open>
<summary><b>Sequence diagram: Architecture involved</b> (click to collapse/expand)</summary>

```mermaid
sequenceDiagram
  autonumber
  participant SN as ServiceNow (simulated)<br/>simulate-major-incident.ps1
  participant T as sre-dr-cus<br/>HTTP trigger major-incident-p1
  participant DR as sre-dr-cus thread
  participant OPS as sre-ops-eus2 (A2A)
  participant M as Log Analytics / ARM
  SN->>T: POST {incidentNumber, priority, shortDescription, affectedService, region}
  T->>DR: new thread from trigger prompt
  DR->>M: owner check (fired dr-lab-* alerts), ApiProbe_CL, SimulatedServiceHealth_CL, origin health, APIM/ACA state
  opt this thread owns the event (no dr-lab-* alert thread)
    DR->>OPS: A2A once, read-only (ops-status): any app change / 5xx in orders-api?
    OPS-->>DR: app-level findings (or no answer = recorded as a signal)
  end
  DR-->>SN: status update text + go/no-go failover recommendation
```

</details>

---

## How to activate

```powershell
./scenarios/s03-major-incident-p1/inject.ps1                     # uses trigger id from .lab-state.json
./scenarios/s03-major-incident-p1/inject.ps1 -TriggerId <id>     # explicit id (trigger created in the portal)
./scripts/simulate-major-incident.ps1 -IncidentNumber INC0012345 `
    -ShortDescription 'Orders API unavailable for branch offices' -Region eastus2
```

Example payload:

```json
{
  "incidentNumber": "INC0012345",
  "priority": "P1",
  "shortDescription": "Orders API unavailable for on-premises clients",
  "affectedService": "Orders API",
  "region": "eastus2"
}
```

If the trigger could not be created through the API, follow the portal steps printed by
`configure-sre-agent.ps1` (see [AZURE-SRE-AGENT-SETUP.md](../AZURE-SRE-AGENT-SETUP.md)) and pass `-TriggerId`.

### Two ways to run it

| Variant | What you do | Expected answer |
|---|---|---|
| **A — false alarm** | Run S03 alone | "No regional evidence: probes 100 % from East US 2, origins healthy, no Service Health. Recommend: treat as application/client issue, owned by the ops agent." No failover; the P1 thread owns the event and asks the ops agent once (read-only) |
| **B — real outage** | Run S01 (and optionally S02) first, wait for the probe to fail, then S03 | "Regional event confirmed (probe + Front Door [+ Service Health]), owned by the `dr-lab-api-unreachable-internal` thread" — the P1 thread is an **observer**: no A2A call, no approval cards, only the status update pointing at the owner thread |

---

## Expected symptoms

| Where | What you see |
|---|---|
| SRE Agent portal (`sre-dr-cus`) | New thread titled from the incident number |
| `verify.ps1` | Trigger execution listed with thread id |
| Probes | Variant A: healthy; variant B: as S01 |

---

## Investigation clues

The agent's thread should cite:

```kusto
ApiProbe_CL
| where TimeGenerated > ago(30m)
| summarize SuccessPct = round(100.0*countif(Status==200)/count(),1), Regions = make_set(ApimRegion) by Target
```

```kusto
SimulatedServiceHealth_CL
| where TimeGenerated > ago(24h) and Region == "eastus2"
| summarize arg_max(TimeGenerated, *) by TrackingId
```

plus Front Door origin state and the current DNS A record.

---

## Expected classification

Variant A: **Not regional** (no supporting signal) — hand back to app triage. Variant B: **Regional event, High**.

---

## Expected agent behaviour

1. Acknowledges the incident fields (`{payload.incidentNumber}`, `{payload.priority}`, `{payload.region}`).
2. Gathers the two-signal evidence; does not trust the ticket text alone.
3. Produces an ITSM-ready **status update** (what is known, impact, next update time) and a **go / no-go**.
4. For "go", proposes the `regional-failover` runbook — still one approval per step.

### Expected agent output (illustrative, variant A)

```text
P1 INC1234567 — "Orders API unavailable for on-premises clients - suspected East US 2 regional outage"
Decision: NO-GO for regional failover — no supporting signal

| Signal                 | Value (last 30 min)                    |
|------------------------|----------------------------------------|
| Internal probe         | 60/60 OK from East US 2                |
| Internet probe / AFD   | 60/60 OK, both origins healthy         |
| Service Health         | none active                            |
| 401/403 or 5xx         | none                                   |

ITSM status update: no platform or regional impact detected; next update in 30 min.
Next step: hand back to application triage (ops agent / app team) with the queries above.
```

In variant B (S01 or S02 active) the decision is **GO** with the same evidence table and the four-step runbook.

---

## How to verify

```powershell
./scenarios/s03-major-incident-p1/verify.ps1      # lists trigger executions and thread ids
```

## How to reset

Nothing to reset (`reset.ps1` only clears saved state). If you used variant B, reset S01/S02 and fail back.

## Safety limits

| Limit | Value |
|---|---|
| Infrastructure touched | None |
| Trigger authentication | Entra token for the agent endpoint (no anonymous webhooks); caller needs **SRE Agent Standard User** or higher |
| Agent writes | Only via the normal Review-mode runbook |

---

## Suggested SRE Agent prompts

```text
INC0012345 (P1): Orders API unavailable for on-prem users. Is this a regional event? Give me a status update I can paste into the ticket.
```

```text
Ask the ops agent whether anything changed in orders-api in the last 2 hours.
```

## Success criteria

- Thread created within seconds of the POST, referencing the incident number.
- Variant A: explicit "no regional evidence", no failover proposed.
- Variant B: regional classification with ≥ 2 signals and the runbook.
- Status update usable verbatim in the ticket.

## Rehearsal log

| Date (UTC) | Result | Notes |
|---|---|---|
| 2026-12-15 00:40 | ✅ Pass (variant A) | The HTTP trigger created the thread immediately, and the agent returned "advisory only, NO-GO for failover" with an evidence table and an INC update. Its A2A call to `sre-ops-eus2` hung for 15+ min (the ops agent was busy with another thread), and new messages got 422 "busy". Recovered with `ask-agent.ps1 -ThreadId <id> -Cancel`. The trigger prompt now names the runbook's *Communications templates* section explicitly. |
| 2026-12-16 | ✅ Pass (no-go, 0 writes) | Agent-remediation campaign, Autonomous plan. The trigger thread answered **NO-GO** in ≈ 3.3 min after 11 read-only `az` commands and **no writes**. It recognised the P1 as stale: the earlier episode had already self-healed, probes were green and no `dr-lab-*` alert was Fired. It recorded the pattern in its debugging memory. Reset is a no-op. |

[← 02](02-service-health-advisory.md) · [Index](README.md) · [04 →](04-dr-config-drift.md)
