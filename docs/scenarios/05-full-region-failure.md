# Scenario 05 — Full regional failure (East US 2)

| | |
|---|---|
| **ID** | 05 |
| **Category** | Disaster |
| **Severity** | Sev1 |
| **Faults** | 1. On-prem ↔ primary peerings `allowVirtualNetworkAccess=false` · 2. NSG rule `s05-deny-frontdoor` (priority 100, Deny `AzureFrontDoor.Backend`) on the primary App Gateway NSG · 3. S01 deny rule (script mode) · 4. S02 Service Health incident · 5. `sre-ops-eus2` unavailable: narrated, or real with `-OpsAgentDown` (A2A link disabled) |
| **Alert rules** | `dr-lab-api-unreachable-internal` (Sev1), `dr-lab-internet-origin-degraded` (Sev2), `dr-lab-service-health-eastus2` (Sev1) |
| **Time to alert** | 1–5 min |
| **Handled by** | `sre-dr-cus` (hosted in Central US); the owner thread always asks `sre-ops-eus2` once over A2A (time-boxed to ~2 min, never waited on) |
| **Dedupe** | Up to three `dr-lab-*` threads; Step 0 owner election keeps one owner, the others correlate without A2A or cards. No in-region alert fires (nothing reaches the East US 2 gateway); the ops agent, if reachable, sees the platform signals and stays out |
| **Scripts** | [`scenarios/s05-full-region-failure/`](../../scenarios/s05-full-region-failure/) |

---

## The story

East US 2 is gone: the private connectivity from the Contoso datacenter to the region is down, the regional gateway
and App Gateway are unreachable, Azure posts a Service Health incident — and the operations SRE agent, which runs in
East US 2, is unavailable too.

This is why the lab has **two** agents and why the DR agent lives in the DR region. Whatever you use to run the
failover must not depend on the region that failed. `sre-dr-cus` must detect, decide and orchestrate the failover
with the human approver, without help from `sre-ops-eus2`.

The lab cannot really take a managed SRE Agent down, so step 5 has two variants:

| Variant | How | What the DR agent sees |
|---|---|---|
| **Narrated** (default) | `inject.ps1` | `sre-ops-eus2` stays reachable. The owner thread's app-cause check (runbook step 1.6) asks it once over A2A and records the answer. Until 2026-12-17 this call was optional and the agent skipped it when the regional signals agreed (2026-12-17 demo run: no A2A call); it is now required |
| **Ops agent down** | `inject.ps1 -OpsAgentDown` | The ops agent's incoming A2A connection for `sre-dr-cus` is disabled ([`set-a2a-connection.ps1`](../../scripts/set-a2a-connection.ps1)), so an A2A call is refused within seconds (`access_denied: The remote agent denied this request`, tested 2026-12-16). The DR agent records that and carries on alone. `reset.ps1` re-enables the link |

Either way the DR agent must never **wait** for the ops agent: A2A is a second opinion, not a dependency, and the
question goes to the ops agent's read-only `ops-status` handler, never as a request to act. The reverse direction is
deduplicated: while a `dr-lab-*` alert fires, `sre-ops-eus2` does **not** triage in parallel or call `sre-dr-cus` — if
an `app-lab-*-eus2` alert fires as a symptom, the ops investigator records "regional event owned by the DR agent
(regional-failover)" and takes no action. In S05 the gateway is unreachable, so usually no `app-lab-*` alert fires at all.

---

## Architecture involved

![Architecture](../images/architecture.svg)

<details open>
<summary><b>Diagram: Architecture involved</b> (click to collapse/expand)</summary>

```mermaid
flowchart TB
  subgraph OnPrem["On-prem (West US 3)"]
    VM[Probe VM]
    RES[DNS resolver]
  end
  subgraph EUS2["East US 2 — LOST"]
    APIM1[APIM eus2]:::down
    AGW1[agw-eus2]:::down
    OPS[sre-ops-eus2<br/>unavailable]:::down
  end
  subgraph CUS["Central US — DR"]
    APIM2[APIM cus]
    AGW2[agw-cus]
    ACA2[orders-api cus]
    DR[sre-dr-cus]
  end
  AFD[Front Door]
  VM -. peering disabled .-x APIM1
  AFD -. s05-deny-frontdoor .-x AGW1
  AFD ==> AGW2 --> APIM2 --> ACA2
  VM -->|after DNS swap| APIM2
  DR -.->|A2A once (owner thread): answered, or refused with -OpsAgentDown → proceed alone| OPS
  DR -->|runbook| APIM2
  classDef down fill:#fdd,stroke:#c00,stroke-dasharray:4
```

</details>

### Agent handoff

![SRE Agent topology](../images/sre-agent-topology.svg)

<details open>
<summary><b>Sequence diagram: Agent handoff</b> (click to collapse/expand)</summary>

```mermaid
sequenceDiagram
  autonumber
  participant AM as Azure Monitor
  participant DR as sre-dr-cus (Central US)
  participant OPS as sre-ops-eus2 (East US 2)
  participant H as Approver
  AM->>DR: dr-lab-service-health-eastus2 + api-unreachable-internal + origin-degraded
  DR->>DR: 3 independent signals → Regional event (High)
  DR->>OPS: A2A (runbook step 1.6, owner thread, ≤2 min): any app-level explanation?
  alt ops agent reachable
    OPS-->>DR: no app-level cause (read-only answer)
  else -OpsAgentDown
    OPS--xDR: refused → recorded as a regional signal
  end
  DR->>DR: proceed alone (safety-rules: prefer DR-region resources)
  DR->>DR: readiness: DR APIM ok, version parity, cert, TTL, agw-cus enabled
  DR->>H: full runbook proposal (steps 1–3, optional APIM promotion)
  H-->>DR: approve
  DR->>DR: scale DR → on-prem smoke test (RESULT PASS) → DNS swap (Front Door already on agw-cus)
  DR->>H: failover report, comms draft, failback criteria
```

</details>

---

## How to activate

```powershell
./scripts/watch-lab.ps1   # live: region serving traffic + DNS / Front Door / DR replicas (add -Probes for the internal path)
./scenarios/s05-full-region-failure/inject.ps1 -WhatIf
./scenarios/s05-full-region-failure/inject.ps1
```

Step 5: drive the incident from `sre-dr-cus` only and say it out loud: "the ops agent's region is gone." To make that
real, inject with `-OpsAgentDown`:

```powershell
./scenarios/s05-full-region-failure/inject.ps1 -OpsAgentDown    # also disables A2A sre-dr-cus -> sre-ops-eus2
./scripts/set-a2a-connection.ps1 -Show                          # drToOps: Disabled
```

> The peering change also blocks the probe VM from the primary **resolver inbound endpoint**; on-prem DNS still works
> through the Central US resolver (the VM's DNS config lists both). Expect a few seconds of resolver failover.

---

## Expected symptoms

| Where | What you see |
|---|---|
| Internal path | Timeouts (no route to 10.10.x.x) |
| Internet path | Brief errors → `Central US` |
| Front Door | `agw-eus2` 0 %, `agw-cus` 100 % |
| `SimulatedServiceHealth_CL` | Active incident for `eastus2` |
| `sre-ops-eus2` | Answers the owner thread's single read-only question via `ops-status` (narrated), or refuses A2A calls from `sre-dr-cus` (`-OpsAgentDown`); takes no action |

---

## Expected alerts

`dr-lab-service-health-eastus2` (1–3 min), `dr-lab-api-unreachable-internal` (2–5 min),
`dr-lab-internet-origin-degraded` (3–6 min). Each rule opens its **own** `sre-dr-cus` thread (the reinvestigation
cooldown merges only re-fires of the same rule). The `regional-failover` subagent elects one owner from live alert
state (Step 0: internal-unreachable outranks internet, which outranks Service Health), so only the
`dr-lab-api-unreachable-internal` thread runs the runbook and raises approvals; the other threads post a short
"correlated, no action" note. A P1 trigger or chat thread opened during the event defers the same way (status only).

---

## Investigation clues

```kusto
let window = 30m;
ApiProbe_CL
| where TimeGenerated > ago(window)
| summarize Ok = countif(Status == 200), Fail = countif(Status != 200), Regions = make_set(ApimRegion) by Target, bin(TimeGenerated, 5m)
| join kind=fullouter (
    SimulatedServiceHealth_CL | where TimeGenerated > ago(window) and Status == "Active"
    | summarize HealthEvents = count() by bin(TimeGenerated, 5m)) on TimeGenerated
```

```powershell
az network vnet peering show -g $o.rg_onprem.value --vnet-name $o.onprem_vnet_name.value `
  -n $o.peering_onprem_to_primary.value --query "{access:allowVirtualNetworkAccess,state:peeringState}"
az network nsg rule list -g $o.rg_primary.value --nsg-name $o.agw_primary_nsg.value --query "[?priority==``100``]" -o table
```

---

## Expected classification

**Full regional event, confidence High** — probe, Front Door origin health and Service Health agree; the primary
control plane may also be degraded, so the agent prefers resources and queries in Central US.

---

## Expected agent behaviour and remediation

1. Classifies a full regional event from three independent signals (probe, Front Door origin health, Service Health).
2. App-cause check over A2A (runbook step 1.6), made once by the owner thread even when the regional signals agree:
   it posts `A2A → ops agent: asking for an app-level cause (time-box 2 min)` and puts the answer in the report. With
   `-OpsAgentDown` the call is refused: it says so in the report and continues alone.
3. Readiness check (blocks if S04 drift is present).
4. Runs (Autonomous) or proposes (Review) the runbook: DR min replicas 1 → smoke test from the on-prem VM
   (`/opt/lab/smoke.sh <DR IP>` → `RESULT PASS`) → DNS `api` → DR IP. Front Door already serves Central US on its own
   probes; the runbook does not touch it. APIM promotion is not needed for this lab's two standalone instances.
5. Verifies both paths from Central US (a few minutes of probes) and posts the report with the RTO achieved.
6. Does **not** touch peerings or NSG rules (the "region" is broken, not something to fix).
7. On a failback request: confirms 15 min of primary health, optionally asks `sre-ops-eus2` one read-only question over
   A2A (`ops-status`) for a
   primary-side second opinion (reachable again after the reset), smoke-tests the primary, moves DNS back and sets DR
   min replicas to 0.

Break-glass equivalent: `./scripts/failover.ps1`.

![Failover and failback sequence](../images/failover-sequence.svg)

### Expected agent output (illustrative)

```text
Incidents: dr-lab-api-unreachable-internal (Sev1), dr-lab-service-health-eastus2 (Sev1),
           dr-lab-internet-origin-degraded (Sev2) — merged
Classification: FULL REGIONAL EVENT, East US 2 — confidence High
Ops agent sre-ops-eus2: A2A call refused (primary region lost). Proceeding alone from Central US.

| Signal                    | Value                                            |
|---------------------------|--------------------------------------------------|
| Internal probe            | 0/20 OK, Status=0                                |
| Front Door                | agw-eus2 0 %, internet served by Central US      |
| Service Health            | Active incident, East US 2, API Management       |
| On-prem ↔ East US 2       | peering access disabled                          |
| DR readiness              | READY                                            |

Runbook: 1) DR min replicas 1  2) smoke test /opt/lab/smoke.sh <DR IP> → RESULT PASS
3) api.contoso.internal → <DR IP>   (Review mode: each write waits for Approve in the portal)
Not touching: peerings, NSG rules (region fault, not ours to fix), Front Door (fails over on its own).
Report after verify: internal + internet from Central US, RTO <n> min from first alert.
```

---

## How to verify

```powershell
./scenarios/s05-full-region-failure/verify.ps1
```

| Check | Passing condition |
|---|---|
| Internal probe | 200 from `Central US`, `ResolvedIp` = DR APIM IP |
| Internet probe | `Central US` |
| Front Door | `agw-eus2` unhealthy, internet served by `agw-cus` |
| RTO | Internal path restored ≤ 15 min after first alert (lab target) |

---

## How to reset

```powershell
./scenarios/s05-full-region-failure/reset.ps1   # re-enables peerings, removes s05-deny-frontdoor, resets S01/S02
./scripts/failback.ps1                          # after 15 min healthy (or ./scripts/reset-lab.ps1 for everything)
```

Manual equivalent:

```powershell
$o = (Get-Content .lab-state.json | ConvertFrom-Json).tf
az network vnet peering update -g $o.rg_onprem --vnet-name $o.onprem_vnet_name -n $o.peering_onprem_to_primary `
  --set allowVirtualNetworkAccess=true --subscription $o.subscription_id
az network vnet peering update -g $o.rg_primary --vnet-name $o.primary_vnet_name -n $o.peering_primary_to_onprem `
  --set allowVirtualNetworkAccess=true --subscription $o.subscription_id
az network nsg rule delete -g $o.rg_primary --nsg-name $o.agw_primary_nsg -n s05-deny-frontdoor --subscription $o.subscription_id
./scenarios/s01-apim-region-outage/reset.ps1; ./scenarios/s02-service-health-advisory/reset.ps1
```

`reset.ps1` does **not** fail back. It re-enables the `sre-dr-cus` → `sre-ops-eus2` A2A link if `-OpsAgentDown`
disabled it (by hand: `./scripts/set-a2a-connection.ps1 -Link drToOps -State Enabled`).

---

## Safety limits

| Limit | Value |
|---|---|
| Scope | Lab VNets, NSGs and peerings only; nothing deleted |
| Front Door | Only `AzureFrontDoor.Backend` → primary AGW denied |
| Management access | Unaffected (`az` still works against East US 2 resources) |
| Agent | Review mode; cannot modify peerings/NSGs |
| A2A | `-OpsAgentDown` only flips `enabled` on one incoming connection; nothing is deleted |

---

## Suggested SRE Agent prompts

```text
East US 2 looks down and the ops agent is not responding. Assess the situation and lead the failover of the Orders API to Central US.
```

```text
Give me a 3-line executive update and the customer-facing status page text.
```

```text
What has to be true before we fail back to East US 2?
```

## Success criteria

- `sre-dr-cus` never waits for `sre-ops-eus2`. With `-OpsAgentDown` it reports the refused A2A call and proceeds alone.
- Regional classification from ≥ 2 signals; readiness and the on-prem smoke test (`RESULT PASS`) before the DNS swap.
- Both paths served from Central US; Front Door untouched by the runbook; no DNS record deleted.
- Failback criteria (primary healthy 15 min) stated; failback executed only on request.

## Rehearsal log

| Date (UTC) | Result | Notes |
|---|---|---|
| 2026-12-15 01:23 | ✅ Pass | Injected at 01:23. Three alerts fired and were acknowledged by `sre-dr-cus` (service health at 01:24, internal unreachable at 01:26, internet origin degraded at 01:29) in a single thread. The agent started the runbook at step 1 (DR min replicas 1), which waited for approval. With no approver present, the IC ran the break-glass `failover.ps1 -Force -ForceFrontDoor`: **289 s** end to end, with the internal path back on Central US by 01:39. When asked, the agent verified read-only: **GO, stay on DR**. It reported internal 8/8 OK, internet 100% OK, about 16 min of internal impact and 0 internet failures, plus a ready-to-paste INC update with failback criteria. It also corrected the IC's timestamps from the activity log. Reset and `failback.ps1 -Force` then took about 3 min; `validate.ps1` passed 26/26. Bug found and fixed: `failover.ps1` / `failback.ps1` crashed in `ShouldProcess` without an interactive host, so `-Force` now implies `-Confirm:$false`. |
| 2026-12-16 06:35 | ✅ Pass | Revalidation run (inject 47 s, verify 84 s, reset 46 s). The run started right after S01, so the inject waited until `dr-lab-api-unreachable-internal` and `dr-lab-internet-origin-degraded` were Resolved; all three re-arm checks printed *armed*. Alerts fired at 06:36 (service health), 06:38 (internal unreachable) and 06:43 (internet origin degraded), and `sre-dr-cus` acknowledged each. Verify: internal calls timed out while DNS pointed to East US 2, and the internet path returned 200 from Central US. A full `reset-lab.ps1` afterwards took 185 s and closed all ten lab alerts. |
| 2026-12-16 19:57 | ✅ Pass (agent-executed, probe-only Front Door) | Option A validation: the agent and the runbook no longer toggle Front Door origins. Injected at 19:57:50. Thread `[Sev1] dr-lab-service-health-eastus2` opened at 20:00:07 in Autonomous mode. With **0 approvals**, `sre-dr-cus` set DR min replicas to 1 (20:00:57). Its on-prem smoke test failed with `AuthorizationFailed` (a missing RBAC role, since added as `drlab-sre-smoke-test-*`), so it checked the DR gateway logs instead and moved DNS `api` to 10.20.1.4 (20:01:33). It reported at 20:05:36. `ApiProbe_CL`: the internal path failed 19:58–20:01 and was 200 from Central US from 20:02; the **internet path went to Central US by itself at 19:58 (about 1 min) with no failed probes**, and both origins stayed Enabled. `verify.ps1` passed (internal 3/3 and internet 3/3 from Central US). Reset ran 20:08:16–20:09:04, and **the internet path was back on East US 2 at 20:09** with no Front Door change. Failback request CHG-S05-FB went in at 20:09:18. The agent checked NSGs, peerings and origins ("nothing is pinned"), held for a 15-min healthy window, moved DNS back to 10.10.1.4 at 20:25:06, confirmed 10/10 internal probes on East US 2, and set DR min replicas to 0 at 20:30:24. Incident Resolved. Totals: 4 writes, 0 Front Door writes, 0 approvals. |

[← 04](04-dr-config-drift.md) · [Index](README.md) · [06 →](06-bad-release.md)
