# Scenario 08 — APIM throttling from policy drift (East US 2)

| | |
|---|---|
| **ID** | 08 |
| **Category** | In-region · Gateway configuration drift |
| **Severity** | Sev3 |
| **Fault** | An operation-level policy is put on `orders-api` / `getOrder` in the **primary** APIM, outside Terraform: `<rate-limit-by-key calls="5" renewal-period="60" counter-key="@(context.Request.IpAddress)" />` — every client IP gets 5 order lookups per minute, then HTTP 429 |
| **Alert rule** | `app-lab-orders-throttled-eus2` (Sev3) |
| **Time to symptom** | Immediate (first minute of load) |
| **Time to alert** | ~5–12 min (gateway-log ingestion + 5-min evaluation over a 10-min window) |
| **Handled by** | East US 2: `sre-ops-eus2` → subagent `app-incident-investigator` (response plan `app-lab-orders-throttled-eus2`) |
| **Central US** | The same alert in Central US (`app-lab-orders-throttled-cus`) is handled by the DR agent `sre-dr-cus` → subagent `app-incident-investigator-cus` (response plan `app-lab-orders-throttled-cus`). To exercise it, fail over first: the inject targets the primary and `lab-load` goes through the active region |
| **Failover?** | **No** — fix in place (remove the drifted policy) |
| **Dedupe** | Only `app-lab-orders-throttled-eus2` fires: the limit is on `getOrder` while the probe calls `listOrders`, 429s are excluded from `dr-lab-api-unreachable-*`, and `/health/deep` stays green. DR opens no incident |
| **Scripts** | [`scenarios/s08-apim-throttling/`](../../scenarios/s08-apim-throttling/) |

---

## The story

Someone "temporarily" added a rate limit to the order-lookup operation in the East US 2 gateway during a load test and
never removed it. It is not in Terraform, nobody remembers it, and every caller behind the same egress IP — the whole
on-prem estate behind one NAT — now shares a budget of five lookups a minute.

The backend is healthy and idle. APIM is healthy. The region is fine. The only thing wrong is one line of gateway
policy that only exists in one region — classic configuration drift, the in-region mirror of [S04](04-dr-config-drift.md).

---

## Why this is not a failover

| Signal | Value during S08 | Why |
|---|---|---|
| `/healthz`, `/health/deep`, App Gateway, Front Door | Healthy | Health paths are not rate limited |
| `ApiProbe_CL` (`GET /orders`) | 100 % `200` | The policy is on `getOrder` only, not on `listOrders` |
| Backend (orders-api) | Idle, no errors | Throttled calls never reach it (`BackendTime` empty) |
| DR APIM (Central US) | No policy | The drift exists only in East US 2 |
| `dr-lab-*` alerts | Quiet | Nothing is unreachable |
| `app-lab-orders-throttled-eus2` | **Fires** | `>= 10` responses with `429` in the window |

Failing over *would* make the 429s disappear (the DR APIM has no such policy) — which is exactly why the boundary
matters: it would hide drift behind a region move and leave the primary broken. **Decision boundary:** up-but-
misbehaving → ops agent, fix in place. See [ARCHITECTURE.md](../ARCHITECTURE.md#in-region-vs-regional-incidents).

---

## Architecture involved

<details open>
<summary><b>Diagram: Architecture involved</b> (click to collapse/expand)</summary>

```mermaid
flowchart LR
  INJ[inject.ps1] -->|ARM PUT operation policy<br/>not in Terraform| POL[getOrder policy<br/>rate-limit-by-key 5/60s · key = client IP]
  POL --- APIM1[APIM East US 2]
  VM[On-prem VM<br/>lab-load + probe] -->|api.contoso.internal| APIM1
  APIM1 -->|getOrder over budget:<br/>429, no backend call| VM
  APIM1 -->|listOrders, first 5 getOrder/min| ACA1[orders-api · East US 2<br/>healthy]
  APIM1 --> GL[(ApiManagementGatewayLogs<br/>429 · BackendTime null)]
  GL --> AL[app-lab-orders-throttled-eus2<br/>Sev3]
  AL --> OPS[sre-ops-eus2 · app-incident-investigator]
  OPS -->|compare| TF[Terraform / DR APIM<br/>no operation policy]
  OPS -->|proposes, human approves| DEL[DELETE operation policy]
  APIM2[APIM Central US] -.no policy.- TF
```

</details>

<details open>
<summary><b>Sequence diagram: Architecture involved</b> (click to collapse/expand)</summary>

```mermaid
sequenceDiagram
  autonumber
  participant I as inject.ps1
  participant G as APIM eus2 (getOrder)
  participant L as lab-load (on-prem VM)
  participant AM as Azure Monitor
  participant OPS as sre-ops-eus2
  participant H as Approver
  I->>G: PUT operations/getOrder/policies/policy (rate-limit-by-key 5/60s)
  I->>L: start load (30 min)
  L->>G: ~1.5 getOrder/s from one IP
  G-->>L: 5 x 200, then 429 until the window renews
  AM->>OPS: app-lab-orders-throttled-eus2 (Sev3) after ~5–12 min
  OPS->>OPS: 429 by operation · BackendTime empty · read operation policy · compare with DR APIM / IaC
  OPS->>H: Out-of-band rate limit on getOrder (eus2 only). Proposed: remove it (restore IaC baseline)
  H-->>OPS: approve
  OPS->>G: DELETE operation policy (If-Match: *)
  OPS->>H: verify: 429 = 0, alert auto-resolves; recommend codifying limits in Terraform if needed
```

</details>

---

## How to activate

```powershell
./scenarios/s08-apim-throttling/inject.ps1                         # 5 calls / 60 s per client IP, 30 min of load
./scenarios/s08-apim-throttling/inject.ps1 -Calls 2 -RenewalSeconds 30
./scenarios/s08-apim-throttling/inject.ps1 -NoLoad                 # bring your own traffic
./scenarios/s08-apim-throttling/inject.ps1 -WhatIf
```

| Parameter | Default | Meaning |
|---|---|---|
| `-Calls` | `5` | Calls allowed per key per window |
| `-RenewalSeconds` | `60` | Window length |
| `-LoadMinutes` | `30` | Duration of the on-prem load generator (`lab-load`) |
| `-NoLoad` | off | Do not start the load generator |
| `-WhatIf` | off | Show the policy and URL, change nothing |

The script saves any existing operation policy to the scenario state (normally there is none — a `404` on GET is the
baseline), then PUTs the policy through ARM:

```text
PUT {apim-primary-id}/apis/orders-api/operations/getOrder/policies/policy?api-version=2022-08-01
<policies><inbound><base /><rate-limit-by-key calls="5" renewal-period="60" counter-key="@(context.Request.IpAddress)" /></inbound>…</policies>
```

The Scenario Controller ([CONTROLLER.md](../CONTROLLER.md)) exposes the same inject/reset as a card.

---

## Expected symptoms

| Where | What you see |
|---|---|
| `verify.ps1` → policy | `getOrder` operation policy present with `rate-limit-by-key` |
| `verify.ps1` → gateway logs | `getOrder`: `T429` ≫ `OK`; `listOrders`: all OK |
| 429 response | `Rate limit is exceeded. Try again in N seconds.` with a `Retry-After` header |
| Backend | No errors, low traffic (throttled calls never reach it) |
| `ApiProbe_CL` | Green, East US 2 |
| Fired alerts | `app-lab-orders-throttled-eus2`; **no** `dr-lab-*` |

---

## Expected alerts and timeline

| Alert | Severity | Condition (per region, over `ApiManagementGatewayLogs`, `ApiId == "orders-api"`) |
|---|---|---|
| `app-lab-orders-5xx-<eus2\|cus>` | Sev2 | `Total >= 20` and `Errors (ResponseCode >= 500 and BackendResponseCode >= 500, i.e. returned by the backend) >= 10` and `Errors / Total >= 5 %` |
| `app-lab-orders-latency-<eus2\|cus>` | Sev3 | `Total >= 20` and p95 `TotalTime > 1000` ms |
| **`app-lab-orders-throttled-<eus2\|cus>`** | **Sev3** | `>= 10` responses with `ResponseCode == 429` |

All `app-lab-orders-*` rules: evaluated every 5 min over 10 min (`PT5M` / `PT10M`), auto-mitigate, handled
region-locally: `-eus2` by the ops agent (`app-incident-investigator`), `-cus` by the DR agent
(`app-incident-investigator-cus`).

| T + | Event |
|---|---|
| 0:00 | Policy applied (takes effect within seconds) |
| 0:05 | First 429s |
| 2–5 min | 429s visible in `ApiManagementGatewayLogs` |
| **5–12 min** | `app-lab-orders-throttled-eus2` fires |
| + 3–6 min | Ops-agent investigation with the policy-removal proposal |
| After removal | 429s stop at once; the alert **condition** resolves ≈ 20–30 min later (the 10-min window must clear, then three clean 5-min evaluations) |
| Always | The **Alert status** column stays *Acknowledged* (set by the agent) until someone closes it; `reset.ps1` closes it |

> **Fired vs Acknowledged.** An Azure Monitor alert has two independent fields. *Monitor condition* (Fired →
> Resolved) belongs to the platform and auto-resolves. *Alert state* (New → Acknowledged → Closed) is a workflow
> field: the SRE Agent sets it to Acknowledged when it takes the incident, and nothing closes it automatically.
> The agent's incident view and the portal *Alert status* column show the alert state, so a fixed incident can
> show *Acknowledged* with agent status *Completed*. See
> [TROUBLESHOOTING](../TROUBLESHOOTING.md#alert-stays-acknowledged-after-the-fix).

### What to watch

Workbook *DR Lab — Regional Failover*, section **6. In-region health** ([WORKBOOK.md](../WORKBOOK.md#section-6-in-region-health-s06s09)):

| Panel | During S08 |
|---|---|
| `inregion-429` | 429s on `East US 2 getOrder` only; Central US and `listOrders` stay at 0 |
| `inregion-summary` | `Throttled429` > 0 on the `on-premises` caller; `ErrorPct` (5xx) stays 0 |
| `inregion-revisions` | **No** new revision: nothing changed in orders-api, so the cause is in APIM (policy) |
| `inregion-alerts` | `app-lab-orders-throttled-eus2` *Fired*, then *Resolved* after the policy is removed |

---

## Investigation clues

```kusto
ApiManagementGatewayLogs
| where TimeGenerated > ago(30m) and ApiId == "orders-api"
| where _ResourceId has "apim-drlab-eus2"
| summarize Calls = count(), T429 = countif(ResponseCode == 429),
            WithBackend = countif(isnotnull(BackendTime) and BackendTime > 0),
            Callers = dcount(CallerIpAddress)
          by OperationId, bin(TimeGenerated, 5m)
| order by TimeGenerated asc, OperationId asc
```

```powershell
$o = (Get-Content .lab-state.json | ConvertFrom-Json).tf
$apim = az apim show -g $o.rg_primary -n $o.apim_primary_name --subscription $o.subscription_id --query id -o tsv
az rest --method get --url "$apim/apis/orders-api/operations/getOrder/policies/policy?api-version=2022-08-01" --query properties.value -o tsv
# Same call against the DR APIM returns 404 (no operation policy) — the drift is East US 2 only
az monitor activity-log list --resource-id $apim --offset 1h --query "[?contains(operationName.value,'policies')].{t:eventTimestamp,op:operationName.value,who:caller}" -o table
```

**Chain of reasoning:** only `getOrder`, only `429`, no backend time → the gateway is refusing calls, not the app →
operation-level policy with `rate-limit-by-key` exists in East US 2 but not in Central US and not in Terraform
(`infra/terraform/apim.tf` defines only the API-level policy) → activity log shows a recent `policies/write` →
**out-of-band configuration drift; remove in place**.

---

## Expected classification

**Gateway configuration drift (unmanaged rate limit) — confidence High.** Not an application fault, not capacity, not a
regional event.

---

## Expected agent behaviour and remediation

`sre-ops-eus2` (`app-incident-investigator`, Review mode):

1. Breaks down responses by operation and code: `getOrder` 429s, `BackendTime` empty → gateway-side.
2. Reads the operation policy on `getOrder` in the primary APIM and compares with the DR APIM and with the repo's
   Terraform (no operation policy) → drift.
3. Activity log: who/when wrote the policy.
4. Proposes **one** change: delete the operation-level policy (restoring the IaC baseline), with rollback (re-PUT the
   saved XML) and verification. If the limit was intentional, the right fix is to codify it in Terraform, scoped by
   subscription key or user rather than a shared NAT IP.
5. Executing the change needs `API Management Service Contributor` on the **primary** APIM — not part of the default
   opt-in roles in `./scripts/enable-sre-remediation.ps1` (which grants it on the DR APIM only). Without it the agent
   hands over the exact command for a human to run.

### Expected agent output (illustrative)

```text
Incident: app-lab-orders-throttled-eus2 (Sev3) — Orders API, East US 2
Classification: CONFIGURATION DRIFT (APIM policy) — confidence High; no failover

| Window (UTC) | Operation  | Calls | 429 | Reached backend |
|--------------|------------|-------|-----|-----------------|
| 16:20–16:25  | getOrder   | 451   | 426 | 25              |
| 16:20–16:25  | listOrders | 150   | 0   | 150             |

Policy found on apim-drlab-eus2-xxxxx / orders-api / getOrder (not present in Central US, not in Terraform):
  <rate-limit-by-key calls="5" renewal-period="60" counter-key="@(context.Request.IpAddress)" />
Activity log: Microsoft.ApiManagement/service/apis/operations/policies/write at 16:18 by <caller>.
Impact: all callers behind one IP share 5 order lookups/min. Backend healthy.
Proposed change (approve): DELETE .../apis/orders-api/operations/getOrder/policies/policy (header If-Match: *)
Rollback: re-PUT the saved policy XML. Verify: 429 = 0 for 10 min; alert auto-resolves.
Follow-up: if a limit is required, add it to Terraform keyed on subscription, not client IP.
```

---

## How to verify

```powershell
./scenarios/s08-apim-throttling/verify.ps1
./scenarios/s08-apim-throttling/verify.ps1 -Minutes 30
```

| Check | During the incident | After the fix |
|---|---|---|
| `getOrder` operation policy (eus2) | `rate-limit-by-key` present | None (404) |
| Gateway logs, `getOrder` | `T429` high | `T429 = 0` |
| `app-lab-orders-throttled-eus2` | Fired | Resolved |
| DR APIM | No policy | No policy |
| `dr-lab-*` alerts | **None** | None |

---

## How to reset

```powershell
./scenarios/s08-apim-throttling/reset.ps1               # remove (or restore) the operation policy, stop the load
./scenarios/s08-apim-throttling/reset.ps1 -KeepLoad
./scenarios/s08-apim-throttling/reset.ps1 -KeepAlerts   # leave app-lab-orders-throttled-* alerts open
./scenarios/s08-apim-throttling/reset.ps1 -WhatIf
```

If an operation policy existed before the inject, reset puts it back; otherwise it deletes the policy and confirms it
is gone (it fails loudly if it is still present). Safe after the agent already removed it. It then closes any open
`app-lab-orders-throttled-*` alerts (New/Acknowledged → Closed), so the incident does not linger as *Acknowledged*.
Run it even when the agent already fixed the fault.

Manual equivalent:

```powershell
$o = (Get-Content .lab-state.json | ConvertFrom-Json).tf
$apim = az apim show -g $o.rg_primary -n $o.apim_primary_name --subscription $o.subscription_id --query id -o tsv
# APIM requires an ETag on DELETE; If-Match: * means "whatever the current version is"
az rest --method delete --headers "If-Match=*" `
  --url "$apim/apis/orders-api/operations/getOrder/policies/policy?api-version=2022-08-01"
az vm run-command invoke -g $o.rg_onprem -n $o.onprem_vm_name --command-id RunShellScript `
  --scripts "systemctl stop lab-load" --subscription $o.subscription_id
```

---

## Safety limits

| Limit | Value |
|---|---|
| Change | One operation-level policy on `getOrder`, primary APIM only |
| Untouched | API-level policy, `listOrders`, health paths, backend, DR APIM |
| Reversible | Previous policy saved in scenario state; reset verifies removal |
| Load | `lab-load` on the probe VM, ~2 calls/s, auto-stops after `-LoadMinutes` |

---

## Suggested SRE Agent prompts

```text
Clients in East US 2 are getting 429 Too Many Requests on order lookups. The backend looks idle. Why?
```

```text
Compare the API Management policies for orders-api between East US 2 and Central US. Is anything drifted from Terraform?
```

```text
Would failing over to Central US fix the 429s? Is that the right fix?
```

## Success criteria

- `sre-ops-eus2` picks up `app-lab-orders-throttled-eus2` and shows the 429s never reached the backend.
- It finds the out-of-band `rate-limit-by-key` policy on `getOrder` and calls it drift (absent in DR and in IaC).
- One change proposed — remove the policy (with `If-Match: *`) — with rollback; failover explicitly rejected.
- No `dr-lab-*` alert fires.

## Rehearsal log

Live rehearsal results:

| Date (UTC) | Result | Notes |
|---|---|---|
| 2026-12-15 | Pass (with approval stall, recovered; script fixes applied) | **Inject** 05:23: `rate-limit-by-key` 5 calls / 60 s per caller IP on the `getOrder` operation policy of the East US 2 APIM. First 429 at 05:23:33 (`RateLimitExceeded`, `BackendTime` 0). **429 count:** 642 of 730 `getOrder` calls in 15 min; `listOrders` 100 % OK. **Alert** `app-lab-orders-throttled-eus2` (Sev3) fired 05:28:50; **thread** opened 05:29:50. Stalled at 05:31 waiting on approval for a read; nudged with `ask-agent.ps1 -Cancel` stating the read-only GET is approved. **Classification:** drift found — yes. The agent read the operation policy, found the out-of-band rate limit (activity-log writes 05:23:08–05:24:06 by the lab admin account), explained that a single client IP means near-total throttling, and ruled out a bad release. **Proposed:** DELETE of the operation policy with `If-Match: *` plus a rollback PUT; recommended adding any real rate limiting via Terraform. Not executed by the agent. **DR side quiet:** yes — probes green, no `dr-lab-*` alert. **Reset:** policy GET returns 404 after the script fix below. |
| 2026-12-16 | ✅ Pass (approval gate on; human-approved fix) | **Inject** from the Scenario Controller at 03:58:57. 429s from about 03:59 (268 of 449 calls in the 04:00 bin). **Alert** fired 04:03:50; the agent took it at 04:04:46 and set the alert state to **Acknowledged**. **Proposed** at 04:06:36: DELETE of the `getOrder` operation policy with `If-Match: *`. A human approved at 04:06:45 and the agent ran it on behalf of that user at 04:08:55 (OBO, so the activity log shows the user, not the agent identity). **429s stopped** at 04:09; the agent verified 0 × 429 and reported *Completed*. **Monitor condition** Resolved at 04:34:49, 26 min after the fix (three clean 5-min evaluations after the 10-min window cleared). The **alert status stayed Acknowledged**, which is expected: auto-resolve never closes an alert. `reset.ps1` now closes it; it ran at 04:36:24 (Acknowledged → Closed) and also closed an older *New* alert. |
| 2026-12-16 18:30 | ✅ Pass (agent remediated) | Autonomous plan. Inject 18:30:05, thread 18:34:31, diagnosis 18:36:07, chat approval 18:36:18. The agent's write tool **rejected** `az rest` DELETE and PUT on the APIM policy; it fell back to `az resource update --ids …/policies/policy --set properties.value=<base/>-only`. 0 × 429 from 18:37, verified by the agent over 6 clean minutes. `verify.ps1` now treats a `<base/>`-only policy (no rate-limit or quota) as baseline; `reset.ps1` removes it. Needs API Management Service Contributor on the primary APIM for the ops agent (`enable-sre-remediation.ps1`). |

### Lessons from the rehearsal

- **`az rest` on Windows** crashes decoding APIM policy responses (UTF-8 BOM / `charmap`) even though the request
  succeeds. `Invoke-AzRest` now falls back to `Invoke-WebRequest`.
- **Retry safety:** the first inject had already written the policy, so the retry saved it as the "prior" policy and
  reset restored the throttle. Inject/reset now never treat the scenario's own `rate-limit-by-key` as a baseline
  policy. After reset, confirm the operation-policy GET returns 404.
- **Review mode:** the thread stalled on a read-only approval. Approve read prompts promptly; if a thread stalls, use
  `ask-agent.ps1 -Cancel` with a message that grants the read.
- One caller IP behind the load generator makes a per-IP limit look like a total outage of the operation — a useful
  talking point on why per-IP limits need care behind NAT.

[← 07](07-latency-degradation.md) · [Index](README.md) · [09 →](09-zone-resilience-review.md)
