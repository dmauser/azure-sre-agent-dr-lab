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
gateway TLS certificate and the orders-client secret `orders-client-secret`, all `dr-lab-*` (regional), `app-lab-*`
(in-region) and `app-lab-client-*` (global identity) alert rules.

Simulated on-premises (`rg-drlab-onprem`, West US 3): `vnet-drlab-onprem` 10.0.0.0/16 peered to both regions (stands
in for ExpressRoute/VPN), Ubuntu VM `vm-drlab-onprem` running the synthetic probe (`internal`/`internet`) and the
client-app probe (app registration end to end) every 30 s.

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
| Primary recovers | Traffic returns to `agw-eus2` automatically (≈1 min after its probes pass) | Stays on DR until an approved failback |

No origin toggle: the runbook never touches Front Door. While internal clients wait for the approved failback,
the internet path may already be back on East US 2 — two regions serving at once is harmless because the API is
stateless. (Rehearsal: a manual disable took ~12 min to apply and flapped traffic after the primary had healed.)

Shared state: none. Both gateways have identical APIs, policies, certificate and Entra configuration, so clients keep
URL, trust and token after a failover. Terraform ignores the DNS record values, the APIM SKU and the Front Door origin
`enabled`/`priority`, so out-of-band failovers are not reverted by `terraform apply`.

Origin lock-down: App Gateway NSGs allow port 80 only from `AzureFrontDoor.Backend`, and the `orders-api` policy rejects
App-Gateway-sourced requests whose `X-Azure-FDID` is not this lab's Front Door profile id (403).

## In-region vs regional: who acts

Not every bad signal is a regional event. Front Door, App Gateway and the deep health probe only test
`/healthz`, so an application that *answers badly* keeps its region healthy and is never failed over automatically.

| Symptom | Alert | Owner | Correct response |
|---|---|---|---|
| 5xx on some operations right after a release | `app-lab-orders-5xx-<region>` | region-local: eus2 → ops agent, cus → DR agent (`app-incident-investigator-cus`) | Roll back the release in place (revision copy / env rollback) |
| p95 latency up, still HTTP 200 | `app-lab-orders-latency-<region>` | region-local (as above) | Roll back the change or scale out; escalate only if the region is unreachable |
| HTTP 429 from APIM, backend not called | `app-lab-orders-throttled-<region>` | region-local (as above) | Remove/raise the out-of-band rate-limit policy |
| orders-api replica restarting 3+ times in 15 min (crash loop, OOM) | `app-lab-orders-restarts-<region>` | region-local (as above) | Correlate with the latest revision and `ContainerAppSystemLogs_CL`; roll back or raise resources in place |
| Primary orders-api running fewer replicas than its floor (min 1) for 15 min | `app-lab-orders-replicas-eus2` | ops agent | Check revision health and `minReplicas`; restore in place. Hand off to DR only if the region itself is unreachable |
| Gateway or backend unreachable, probes fail to connect | `dr-lab-*` | DR agent | Confirm regional, propose the approved failover |
| Client app cannot get a token or call the API (bad secret rotation, revoked/expired credential, role removed) | `app-lab-client-auth-failures` (global) | ops agent | Roll back the Key Vault secret version or rotate the credential properly — **never** fail over |
| Client secret in Key Vault expires in ≤14 days, calls still succeed | `app-lab-client-secret-expiring` (global) | ops agent | Plan a rotation before expiry |

Separation of duties: each agent writes only in its own region (DR agent also owns failover/failback and DNS). During a
regional event the `-eus2` in-region alerts fire too; the ops agent records "regional event owned by the DR agent" and
takes no action. Agent-to-Agent calls are read-only questions answered by `dr-status` / `ops-status`, asked once per
event by the owner thread, time-boxed and never retried; no answer is itself evidence. Neither agent asks the other to act.

### Application identity is global

The Orders API is protected by Entra ID: app registration `drlab-orders-api-<s>` exposes app role `Orders.Read`;
the confidential client `drlab-orders-client-<s>` holds password credential `lab-client-credentials`, whose value lives
in Key Vault `kv-drlab-<s>` as secret `orders-client-secret` (`contentType` `entra-client-secret;appId=<id>`, expiry =
credential end date). Consumers read the **latest** version and exchange it for a client-credentials token.

Entra ID is a global service and both APIM gateways validate the same tokens (same tenant, audience and role), and the
Key Vault and app registration are shared by both regions. A broken credential therefore fails identically in East US 2
and Central US: **failing over cannot help** and would only spend the DR posture. Identity incidents are owned by the
ops agent and fixed at the source (Key Vault version rollback, proper rotation: new Entra credential → new Key Vault
version → consumers → remove the old credential, or restore the app role assignment). The DR agent ignores them.

RBAC for this: the probe VM identity has Key Vault Secrets User on that one secret; both SRE agents have Key Vault Reader
on the vault (metadata only — versions, created, expiry, tags; never values). Listing Entra credentials needs Graph
`Application.Read.All` and failed client sign-ins need `AADServicePrincipalSignInLogs` (Entra diagnostic settings) —
production guidance, not deployed in the lab.

Zone posture: in this lab App Gateway v2 and its Standard public IP have no zones pinned, which makes them
zone-redundant by platform default (they survive a zone loss; pinning them to one zone would be worse). The Container
Apps environments (`zoneRedundant=false`, a creation-time property) and APIM (Developer tier; zones need Premium) are
not zone-redundant (cost). Production should close those two gaps so a zone failure is absorbed inside the region
instead of triggering a regional failover.
## Telemetry

- `ApiProbe_CL` (synthetic probe, both paths: `Target` `internal`/`internet`, managed-identity tokens cached up to 24 h)
  and `SimulatedServiceHealth_CL` in `law-drlab-<s>`.
- `ApiProbe_CL` rows with `Target == "client-app"` (`client-probe.timer` on the on-prem VM, every 30 s): latest Key Vault
  secret → **fresh** Entra client-credentials token → `/orders-api/orders`. Columns `AuthStage`
  (`keyvault`|`token`|`api`|`ok`) and `SecretExpiresInDays`; `Error` carries the AADSTS code. Detects identity breakage
  within one interval, which the cached managed-identity probes cannot.
- App Insights standard availability test `avail-internet-health` on Front Door `/health/deep` (gateway + backend).
- Front Door `OriginHealthPercentage`, App Gateway backend health.
- Diagnostic settings: APIM gateway logs, App Gateway access/health logs, Front Door access/health-probe logs,
  Container Apps console/system logs → the same workspace.
- Alerts `dr-lab-*` (incl. `dr-lab-probe-telemetry-missing` when the probe stops reporting) → Azure Monitor incident
  platform of `sre-dr-cus`.
- Alerts `app-lab-*` (5xx ratio, p95 latency, 429s per region, from `ApiManagementGatewayLogs`; plus orders-api
  `RestartCount` per region and primary `Replicas` below its floor, Container Apps metrics, all Sev3 except 5xx Sev2) →
  Azure Monitor incident platform of the agent that owns the region: `-eus2` → `sre-ops-eus2` (response plan
  `app-lab-eus2`), `-cus` → `sre-dr-cus` (response plan `app-lab-cus`, subagent `app-incident-investigator-cus`).
- Global identity alerts `app-lab-client-auth-failures` (Sev2, ≥3 and ≥50% client-app runs in 5 min rejected on a credential error;
  `Status 0`/5xx/429 connectivity failures excluded) and
  `app-lab-client-secret-expiring` (Sev3, ≤14 days left), tagged `regionRole=global`, from the client-app probe → same
  ops response plan. The `dr-lab-api-unreachable-*` alerts filter `Target` `internal`/`internet`, so identity failures
  never trip a DR alert.
- Workbook *DR Lab — Regional Failover*, section 6 *In-region health*: per-region 5xx %, p95 total vs backend, 429s,
  active revision / `APP_VERSION`, replicas and restarts, `app-lab-*` alert history and live zone posture; section
  *Application identity*: client-app success %, failures by `AuthStage`/`Error`, `SecretExpiresInDays` and
  `app-lab-client-*` alert state.
