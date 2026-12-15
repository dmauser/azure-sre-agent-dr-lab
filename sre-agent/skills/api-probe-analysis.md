---
name: api-probe-analysis
description: KQL library for the synthetic Orders API probe (ApiProbe_CL) and simulated Service Health (SimulatedServiceHealth_CL) in the Contoso DR lab. Use to measure impact, find the start time, tell regional from application failures and verify a failover.
tools: QueryLogAnalyticsByWorkspaceId, QueryAppInsightsByAppId
---

# API probe analysis

Workspace: `{{law_name}}` (customer id `{{law_customer_id}}`). The probe runs on `{{onprem_vm_name}}` every 30 s and
writes one row per path (`Target` = `internal` | `internet`). Rows reach Log Analytics within ~1–3 minutes.
A second probe on the same VM writes `Target` = `client-app` every 30 s: it tests the orders-client **app
registration** (`{{client_app_id}}`) end to end — latest Key Vault secret `{{client_secret_kv_name}}` → fresh Entra
client-credentials token → `/orders-api/orders` on the private hostname. `internal`/`internet` use managed-identity
tokens cached up to 24 h, so only `client-app` sees a broken client secret quickly.

| Column | Meaning |
|---|---|
| `Status` | HTTP status; **0 = connection failure / timeout** (no HTTP response). `client-app`: the HTTP status of the stage that failed (Key Vault, Entra token endpoint or API) |
| `LatencyMs` | total request time |
| `ApimRegion` | `x-apim-region` header: `East US 2` or `Central US` (empty when no response) |
| `BackendRegion` | `x-backend-region` header: `eastus2` / `centralus` |
| `AppVersion` | `x-app-version` header from the backend |
| `ResolvedIp` | internal path only: what `api.contoso.internal` resolved to |
| `Error` | curl error or first 300 bytes of a non-200 body. `client-app`: prefixed `keyvault:`, `token: <AADSTS… description>` or `api:` |
| `AuthStage` | `client-app` only: `keyvault` (secret unreadable) · `token` (Entra rejected the client) · `api` (token issued, API call failed) · `ok` (all three passed). Empty on the other targets |
| `SecretExpiresInDays` | `client-app` only: days until the latest Key Vault version expires; `-1` = unknown (secret not read or no expiry) |

Interpretation:
- `Status == 0` and `Error` contains `curl exit 28` (timeout) or `7` (connect) → network / gateway unreachable.
- `Status == 0` with `curl exit 6` → name resolution failed (resolvers or peering).
- 401/403 → token / Entra ID (not regional).
- 5xx with `ApimRegion` set → gateway reached, backend failed.
- `ApimRegion` changes on the internet target while internal fails → Front Door failed over, internal did not.
- `client-app` failing at `AuthStage` `keyvault`/`token` (or `api` with 401) while `internal`/`internet` are green →
  **application identity, global** (Entra and the vault are shared by both regions): never a failover signal. AADSTS
  codes: 7000215 invalid secret, 7000222 expired secret, 700016 app not found, 7000112 app disabled, 500011 resource
  principal not found. `client-app` at `AuthStage == "api"` with `Status == 0`/5xx is a gateway/backend problem instead.
- Region-level queries (failover decisions, DNS answers) should filter `Target in ("internal", "internet")`.

## 1. Success rate per path (5-minute bins)
```kusto
ApiProbe_CL
| where TimeGenerated > ago(1h)
| summarize Total=count(), Ok=countif(Status==200) by Target, bin(TimeGenerated, 5m)
| extend SuccessPct = round(100.0 * Ok / Total, 1)
| order by TimeGenerated asc
```

## 2. Failure breakdown
```kusto
ApiProbe_CL
| where TimeGenerated > ago(1h) and Status != 200
| extend Kind = case(Status == 0 and Error has "exit 6", "dns",
                     Status == 0 and Error has "exit 28", "timeout",
                     Status == 0, "connect",
                     Status in (401, 403), "auth",
                     Status >= 500, "5xx", "other")
| summarize Count=count(), First=min(TimeGenerated), Last=max(TimeGenerated), Sample=take_any(Error) by Target, Kind
```

## 3. Impact start (first failure after ≥5 healthy minutes)
```kusto
ApiProbe_CL
| where TimeGenerated > ago(6h)
| summarize Ok=countif(Status==200), Total=count() by Target, bin(TimeGenerated, 1m)
| order by Target asc, TimeGenerated asc
| extend Healthy = Ok == Total
| serialize
| extend PrevHealthy = prev(Healthy, 1), PrevTarget = prev(Target, 1)
| where Target == PrevTarget and PrevHealthy == true and Healthy == false
| summarize ImpactStart = max(TimeGenerated) by Target
```

## 4. Which region served each path (timeline)
```kusto
ApiProbe_CL
| where TimeGenerated > ago(2h) and Status == 200
| summarize Rows=count() by Target, ApimRegion, BackendRegion, bin(TimeGenerated, 5m)
| order by TimeGenerated asc
```

## 5. Internal DNS answers over time (failover/failback)
```kusto
ApiProbe_CL
| where TimeGenerated > ago(2h) and Target == "internal"
| summarize Rows=count(), Ok=countif(Status==200) by ResolvedIp, bin(TimeGenerated, 1m)
| order by TimeGenerated asc
```
`{{apim_primary_private_ip}}` = East US 2, `{{apim_dr_private_ip}}` = Central US.

## 6. Latency per region
```kusto
ApiProbe_CL
| where TimeGenerated > ago(1h) and Status == 200
| summarize P50=percentile(LatencyMs,50), P95=percentile(LatencyMs,95), Max=max(LatencyMs) by Target, ApimRegion, bin(TimeGenerated, 5m)
```

## 7. App version seen per region (config drift)
```kusto
ApiProbe_CL
| where TimeGenerated > ago(24h) and Status == 200
| summarize Last=max(TimeGenerated), Rows=count() by BackendRegion, AppVersion
| order by BackendRegion asc, Last desc
```

## 8. Probe pipeline health (is the probe itself alive?)
```kusto
ApiProbe_CL
| where TimeGenerated > ago(30m)
| summarize LastRow=max(TimeGenerated), Rows=count() by Target, Source
| extend MinutesSinceLast = datetime_diff('minute', now(), LastRow)
```
No rows for >5 minutes = probe/VM/ingestion problem, **not** API impact (cannot be used as a failover signal).

## 9. Simulated Service Health (latest state per event)
```kusto
SimulatedServiceHealth_CL
| where TimeGenerated > ago(7d)
| summarize arg_max(TimeGenerated, *) by TrackingId
| project TimeGenerated, TrackingId, Region, Services, Severity, Status, Title, Description
| order by TimeGenerated desc
```

## 10. Correlate probe failures with Service Health
```kusto
let sh = SimulatedServiceHealth_CL
  | where TimeGenerated > ago(6h) and Region =~ "eastus2"
  | summarize arg_max(TimeGenerated, *) by TrackingId
  | project ShTime=TimeGenerated, TrackingId, Severity, Status, Title;
ApiProbe_CL
| where TimeGenerated > ago(6h)
| summarize Failures=countif(Status != 200), Total=count() by Target, bin(TimeGenerated, 5m)
| where Failures > 0
| extend k=1
| join kind=leftouter (sh | extend k=1) on k
| project TimeGenerated, Target, Failures, Total, TrackingId, Severity, Status, Title
```

## 11. Internet availability test (App Insights `{{appinsights_name}}`)
```kusto
AppAvailabilityResults
| where TimeGenerated > ago(1h) and Name == "avail-internet-health"
| summarize Runs=count(), Success=countif(Success == true) by Location, bin(TimeGenerated, 5m)
```
(Use `availabilityResults` / `timestamp` / `success` when querying App Insights directly by app id `{{appinsights_app_id}}`.)

## 12. Client app (app registration) health — stage, AADSTS code, secret expiry
```kusto
ApiProbe_CL
| where TimeGenerated > ago(2h) and Target == "client-app"
| extend Aadsts = extract(@"(AADSTS\d+)", 1, Error)
| summarize Runs=count(), Ok=countif(AuthStage == "ok"), Stages=make_set(AuthStage), Codes=make_set(Aadsts),
            Sample=take_anyif(Error, Status != 200), DaysLeft=min(SecretExpiresInDays) by bin(TimeGenerated, 5m)
| extend SuccessPct = round(100.0 * Ok / Runs, 1)
| order by TimeGenerated asc
```
Latest row only: `ApiProbe_CL | where Target == "client-app" | top 1 by TimeGenerated | project TimeGenerated, Status, AuthStage, SecretExpiresInDays, Error`.
An empty `AuthStage` on a recent row is ingestion lag of the new columns (DCR propagation), not a failure.
