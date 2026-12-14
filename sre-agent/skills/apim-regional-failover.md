---
name: apim-regional-failover
description: How to fail the internal (private DNS) path of the Contoso Orders API between the East US 2 and Central US internal APIM gateways, how to verify, and how to fail back. Use for any request to fail over, fail back, warm DR, or check which APIM region is active.
tools: RunAzCliReadCommands, RunAzCliWriteCommands, QueryLogAnalyticsByWorkspaceId
---

# APIM regional failover (internal path)

The two APIM instances are **independent** internal-VNet gateways with identical APIs, policies, identity
configuration and TLS certificate. Nothing is replicated at runtime and there is no shared state, so failover is
purely a **traffic switch**: change which private IP the name `api.contoso.internal` resolves to.

| Name | Points at | TTL | Meaning |
|---|---|---|---|
| `api.contoso.internal` | active gateway | 30 s | what clients use |
| `api-eus2.contoso.internal` | `{{apim_primary_private_ip}}` | 300 s | always the East US 2 gateway |
| `api-cus.contoso.internal` | `{{apim_dr_private_ip}}` | 300 s | always the Central US gateway |

Clients keep their URL, certificate trust and Entra ID token (same audience on both gateways).

## Read the current state

```
az network private-dns record-set a show -g {{rg_global}} -z {{dns_zone_name}} -n {{dns_record_name}} --query "{ip:aRecords[0].ipv4Address,ttl:ttl}" -o json --subscription {{subscription_id}}
az containerapp show -n orders-api -g {{rg_dr}} --query "{min:properties.template.scale.minReplicas,running:properties.runningStatus}" -o json --subscription {{subscription_id}}
az apim show -n {{apim_dr_name}} -g {{rg_dr}} --query "{state:provisioningState,sku:sku.name,capacity:sku.capacity}" -o json --subscription {{subscription_id}}
```

## Fail over (approval per step)

| Step | Command | Expected time |
|---|---|---|
| 1. Warm DR backend | `az containerapp update -n orders-api -g {{rg_dr}} --min-replicas 1 --subscription {{subscription_id}}` | ~30–60 s |
| 2. Smoke test DR gateway | VM run command `--scripts "/opt/lab/smoke.sh {{apim_dr_private_ip}}"` → `RESULT PASS` (see subagent `regional-failover`) | ~30 s |
| 3. Swap DNS | `az network private-dns record-set a update -g {{rg_global}} -z {{dns_zone_name}} -n {{dns_record_name}} --set "aRecords[0].ipv4Address={{apim_dr_private_ip}}" --subscription {{subscription_id}}` | instant + TTL 30 s |
| 4. (Optional) Promote DR APIM | `az apim update -n {{apim_dr_name}} -g {{rg_dr}} --sku-name Premium --sku-capacity 1 --no-wait --subscription {{subscription_id}}` | 30–60+ min |

Notes:
- The private DNS zone and the resolvers' Central US endpoint do not depend on East US 2, so step 3 works during a
  full East US 2 outage. Use the DR resolver's view if in doubt.
- Step 4 is a production-capacity decision (Developer has no SLA and limited throughput). It is **not** required
  for the lab to serve traffic and is off by default.
- Terraform ignores changes to the DNS record values and the APIM SKU, so a later `terraform apply` does not
  undo an out-of-band failover.
- Clients that cached the old answer move within TTL (30 s) + the probe interval (30 s). Long-lived HTTP keep-alive
  connections may stay on the old gateway until they are recycled.

## Verify

```kusto
ApiProbe_CL
| where TimeGenerated > ago(10m) and Target == "internal"
| summarize Ok=countif(Status==200), Total=count(), Ips=make_set(ResolvedIp), Apim=make_set(ApimRegion) by bin(TimeGenerated, 1m)
| order by TimeGenerated desc
```

Done when the last 3 one-minute bins show `Ips == ["{{apim_dr_private_ip}}"]`, `Apim == ["Central US"]` and `Ok == Total`.

## Fail back

Only after East US 2 has been healthy for 15 minutes and a human asks for it:
1. `az network private-dns record-set a update -g {{rg_global}} -z {{dns_zone_name}} -n {{dns_record_name}} --set "aRecords[0].ipv4Address={{apim_primary_private_ip}}" --subscription {{subscription_id}}`
2. Verify 5 minutes on East US 2.
3. `az containerapp update -n orders-api -g {{rg_dr}} --min-replicas 0 --subscription {{subscription_id}}`
4. If promoted: `az apim update -n {{apim_dr_name}} -g {{rg_dr}} --sku-name Developer --sku-capacity 1 --no-wait --subscription {{subscription_id}}`

## Never

- delete or recreate record sets (use `update` only),
- change the `api-eus2` / `api-cus` records,
- change Front Door or App Gateway configuration (the internet path fails over on its own; the single exception
  is the approved `agw-eus2` enable/disable step of the `regional-failover` runbook),
- downgrade an APIM instance that is serving traffic.
