---
name: frontdoor-origin-health
description: How to verify the internet path of the Contoso Orders API (Azure Front Door -> regional Application Gateway -> internal APIM), read origin health and health-probe logs, and confirm the automatic failover to Central US. Read-only; the origin enable/disable step belongs to the regional-failover runbook.
tools: RunAzCliReadCommands, QueryLogAnalyticsByWorkspaceId, QueryAppInsightsByAppId
---

# Front Door origin health (internet path)

```
Internet client ─► Front Door endpoint {{frontdoor_endpoint_hostname}}
                     └─ origin group {{frontdoor_origin_group_name}} (probe GET /health/deep, every 15 s,
                        sample size 4 / 2 successes, restore delay 10 min)
                          ├─ agw-eus2  priority 1 ─► {{agw_primary_name}} ({{agw_primary_fqdn}}) ─► APIM {{apim_primary_private_ip}} ─► orders-api /healthz (eastus2)
                          └─ agw-cus   priority 2 ─► {{agw_dr_name}} ({{agw_dr_fqdn}})       ─► APIM {{apim_dr_private_ip}}      ─► orders-api /healthz (centralus)
```

- **Deep health.** `/health/deep` is an anonymous operation of the `gateway-health` API: the regional APIM calls
  its regional backend `/healthz` and returns 200 only if the backend answers (503 otherwise). Front Door and the
  App Gateway probes use it, so an origin is unhealthy when **either** the regional gateway **or** the regional
  backend is down — not only on gateway loss. Side effect: the probes keep the DR Container App warm.
- Front Door sends all traffic to `agw-eus2` while it is healthy and to `agw-cus` when its probes fail
  (sample size 4, 2 successes required → typically 30–90 s). **Failback is automatic**: once `agw-eus2` passes
  its probes, traffic returns within ≈1 min (the 10-min `restore_traffic_time_to_healed_or_new_endpoint_in_minutes`
  setting did not delay it in rehearsal — do not promise a 10-min hold).
- The runbook **never** toggles origins: an enable/disable is a config change that takes 3–20 min to reach all
  edges. `enabledState == Disabled` on `agw-eus2` means someone pinned it manually (`failover.ps1 -ForceFrontDoor`)
  — report it; `scripts/failback.ps1` re-enables it. Terraform ignores `enabled`/`priority` drift on the origins.
- Only **our** Front Door profile is accepted: the App Gateway NSGs (`{{agw_primary_nsg}}`, `{{agw_dr_nsg}}`) allow port
  80 only from the `AzureFrontDoor.Backend` service tag (rule `allow-frontdoor-http`), and the `orders-api` APIM
  policy rejects requests coming from the App Gateway subnets whose `X-Azure-FDID` header is not this profile's id
  (HTTP 403). A 403 on the internet path with healthy origins = header check, not an outage.

**You only verify.** Do not change origins (other than the approved runbook step), priorities, weights, routes,
App Gateways, policies or their NSGs.

## Configuration
```
az afd origin list -g {{rg_global}} --profile-name {{frontdoor_profile_name}} --origin-group-name {{frontdoor_origin_group_name}} --query "[].{name:name,enabled:enabledState,priority:priority,weight:weight,host:hostName}" -o table --subscription {{subscription_id}}
az afd origin-group show -g {{rg_global}} --profile-name {{frontdoor_profile_name}} -n {{frontdoor_origin_group_name}} --query "{probe:healthProbeSettings,lb:loadBalancingSettings}" -o json --subscription {{subscription_id}}
```

## Origin health (Azure Monitor metric)
```
az monitor metrics list --resource $(az afd profile show -g {{rg_global}} -n {{frontdoor_profile_name}} --query id -o tsv --subscription {{subscription_id}}) --metric OriginHealthPercentage --dimension Origin --interval PT5M --offset 1h --aggregation Average -o table --subscription {{subscription_id}}
```
`agw-eus2` < 90% while `agw-cus` ≈ 100% = Front Door is (or should be) serving from Central US. The alert
`dr-lab-internet-origin-degraded` (Sev2) fires on the same metric.

## App Gateway backend health (why an origin is unhealthy)
```
az network application-gateway show-backend-health -n {{agw_primary_name}} -g {{rg_primary}} --query "backendAddressPools[].backendHttpSettingsCollection[].servers[].{ip:address,health:health,log:healthProbeLog}" -o table --subscription {{subscription_id}}
az network nsg rule list -g {{rg_primary}} --nsg-name {{agw_primary_nsg}} --query "[?access=='Deny'].{name:name,priority:priority,src:sourceAddressPrefixes,srcTag:sourceAddressPrefix}" -o table --subscription {{subscription_id}}
```
- Backend `Unhealthy` → APIM unreachable from the App Gateway subnet (e.g. a `chaos-*` deny rule on `{{apim_primary_nsg}}`),
  or APIM reachable but `/health/deep` returns 503 because the regional backend (`orders-api`) is down.
- A deny rule on `{{agw_primary_nsg}}` (e.g. `s05-deny-frontdoor`) → Front Door itself cannot reach the App Gateway.
- If the East US 2 control plane does not answer, rely on the metric and the probe instead.

## Which region served the internet probe
```kusto
ApiProbe_CL
| where TimeGenerated > ago(1h) and Target == "internet"
| summarize Total=count(), Ok=countif(Status==200), Regions=make_set(ApimRegion) by bin(TimeGenerated, 1m)
| order by TimeGenerated asc
```
Expected during a primary outage: a short burst of failures (< 2 minutes), then `Regions == ["Central US"]` and `Ok == Total`.

## Front Door and App Gateway logs (diagnostic settings → Log Analytics)

Diagnostic settings send APIM, App Gateway, Front Door and Container Apps logs to `{{law_name}}`. Table names depend
on the destination type: resource-specific (`ApiManagementGatewayLogs`, `AGWAccessLogs`, `ContainerAppConsoleLogs_CL`,
`ContainerAppSystemLogs`) or `AzureDiagnostics` (Front Door `FrontDoorAccessLog` / `FrontDoorHealthProbeLog`). Use
`search in (AzureDiagnostics) Category startswith "FrontDoor"` if unsure.

```kusto
AzureDiagnostics
| where TimeGenerated > ago(1h) and Category == "FrontDoorHealthProbeLog"
| summarize Probes=count(), Failed=countif(toint(httpStatusCode_d) != 200 or result_s != "OriginHealthy") by originName_s, bin(TimeGenerated, 5m)
| order by TimeGenerated asc
```
```kusto
ApiManagementGatewayLogs
| where TimeGenerated > ago(1h)
| summarize Calls=count(), Fail=countif(ResponseCode >= 500), Rejected403=countif(ResponseCode == 403) by Region, ApiId, bin(TimeGenerated, 5m)
```
(Column names in `AzureDiagnostics` vary slightly by schema version — run `| getschema` first if a column is missing.)

## Availability test
`AppAvailabilityResults | where Name == "avail-internet-health"` (App Insights `{{appinsights_name}}`), multiple Azure
test locations, `https://{{frontdoor_endpoint_hostname}}/health/` (anonymous, response JSON includes `region`).

## Report line
`Internet path: Front Door served by <region> since <time>; origin agw-eus2 <x%>, agw-cus <y%>; customer-visible failures <n> over <m> s; no action required.`
