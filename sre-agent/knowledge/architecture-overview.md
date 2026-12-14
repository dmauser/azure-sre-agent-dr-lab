---
name: architecture-overview
description: Architecture of the Contoso Orders API regional failover lab - components, request paths, failure domains and what fails over how.
---

# Architecture overview — Contoso Orders API regional failover lab

## Components per region

| Component | East US 2 (primary) | Central US (DR) |
|---|---|---|
| VNet | `vnet-drlab-eus2` 10.10.0.0/16 | `vnet-drlab-cus` 10.20.0.0/16 |
| APIM (Developer, internal VNet mode) | `apim-drlab-eus2-<s>` in `snet-apim` 10.10.1.0/24 | `apim-drlab-cus-<s>` in `snet-apim` 10.20.1.0/24 |
| Container Apps (internal environment) | `cae-drlab-eus2`, app `orders-api`, min 1 replica | `cae-drlab-cus`, app `orders-api`, **min 0** (pilot light) |
| DNS Private Resolver inbound endpoint | `dnspr-drlab-eus2` (10.10.4.0/28) | `dnspr-drlab-cus` (10.20.4.0/28) |
| Application Gateway Standard_v2 (internet path) | `agw-drlab-eus2` (10.10.6.0/24) | `agw-drlab-cus` (10.20.6.0/24) |
| Azure SRE Agent | `sre-ops-eus2` (ops) | `sre-dr-cus` (DR, VNet-integrated in `snet-sre-agent` 10.20.5.0/27) |

Global (resource group `rg-drlab-global`, Central US): private DNS zone `contoso.internal` linked to both regional
VNets, Azure Front Door Standard, Log Analytics + App Insights, DCE/DCR for the custom tables, Key Vault with the
gateway TLS certificate, all `dr-lab-*` alert rules.

Simulated on-premises (`rg-drlab-onprem`, West US 3): `vnet-drlab-onprem` 10.0.0.0/16 peered to both regions (stands
in for ExpressRoute/VPN), Ubuntu VM `vm-drlab-onprem` running the synthetic probe every 30 s.

## Request paths

**Internal:** on-prem VM → systemd-resolved (`~contoso.internal` → both resolver inbound IPs) → private DNS
`api.contoso.internal` (A, TTL 30) → active APIM private IP (HTTPS, self-signed cert) → `validate-jwt` (Entra ID,
role `Orders.Read`) → Container App (internal FQDN) in the same region.

**Internet:** client → Front Door `api-drlab-<s>.z01.azurefd.net` (HTTPS, Microsoft-managed cert) → origin group `og-apim`
(priority 1 `agw-eus2`, priority 2 `agw-cus`) → App Gateway public IP (HTTP 80, NSG allows only `AzureFrontDoor.Backend`)
→ HTTPS to the regional APIM private IP with host `api.contoso.internal` → backend.

## Why Application Gateway between Front Door and APIM

An internal-mode APIM has no public endpoint, and Front Door Private Link origins do not support VNet-injected
APIM. A regional App Gateway (public frontend, private backend) is the supported way to publish an internal APIM
through Front Door.

## Failure domains and failover behaviour

| Failure | Internet path | Internal path |
|---|---|---|
| Primary APIM unreachable | Front Door → `agw-cus` automatically (≈1 min) | Fails until DNS is swapped (DR agent, approved) |
| Primary backend down | Front Door → `agw-cus` automatically: the deep health probe `/health/deep` (APIM → backend `/healthz`) fails, so `agw-eus2` goes unhealthy | APIM returns 5xx; the DR agent checks it is not an application change (ops agent) before proposing the DNS swap |
| East US 2 region lost | Automatic to Central US | DNS swap; resolvers + zone survive in Central US |
| One DNS resolver lost | n/a | Clients use the other resolver |
| On-prem ↔ East US 2 link lost | n/a | DNS swap (on-prem ↔ Central US link still up) |
| Primary recovers | Traffic returns only after the 10-min restore delay — and not at all while the runbook has `agw-eus2` disabled | Stays on DR until an approved failback |

Split-brain guard: after an approved internal failover the runbook disables Front Door origin `agw-eus2`, so both
paths are served from Central US; the failback runbook re-enables it after the DNS swap back.

Shared state: none. Both gateways have identical APIs, policies, certificate and Entra configuration, so clients keep
URL, trust and token after a failover. Terraform ignores the DNS record values, the APIM SKU and the Front Door origin
`enabled`/`priority`, so out-of-band failovers are not reverted by `terraform apply`.

Origin lock-down: App Gateway NSGs allow port 80 only from `AzureFrontDoor.Backend`, and the `orders-api` policy rejects
App-Gateway-sourced requests whose `X-Azure-FDID` is not this lab's Front Door profile id (403).

## Telemetry

- `ApiProbe_CL` (synthetic probe, both paths) and `SimulatedServiceHealth_CL` in `law-drlab-<s>`.
- App Insights standard availability test `avail-internet-health` on Front Door `/health/deep` (gateway + backend).
- Front Door `OriginHealthPercentage`, App Gateway backend health.
- Diagnostic settings: APIM gateway logs, App Gateway access/health logs, Front Door access/health-probe logs,
  Container Apps console/system logs → the same workspace.
- Alerts `dr-lab-*` (incl. `dr-lab-probe-telemetry-missing` when the probe stops reporting) → Azure Monitor incident
  platform of `sre-dr-cus`.
