---
name: dr-lab-context
description: Environment facts for the Contoso Orders API regional failover lab (topology, names, regions, consumer paths, what failover means).
---

## Environment: Contoso Orders API, two regions, two consumer paths

Contoso publishes the **Orders API** through **Azure API Management (APIM) in internal VNet mode**,
one independent APIM per region, each in front of an **Azure Container Apps** backend.

| Role | Region | Resource group | APIM (private IP) | Container app |
|---|---|---|---|---|
| **Primary** | East US 2 (`eastus2`) | `{{rg_primary}}` | `{{apim_primary_name}}` (`{{apim_primary_private_ip}}`) | `orders-api` in `cae-{{prefix}}-eus2` (min replicas 1) |
| **DR** (pilot light) | Central US (`centralus`) | `{{rg_dr}}` | `{{apim_dr_name}}` (`{{apim_dr_private_ip}}`) | `orders-api` in `cae-{{prefix}}-cus` (min replicas **0**) |
| Global / shared | Central US | `{{rg_global}}` | Private DNS zone `contoso.internal`, Log Analytics `{{law_name}}`, App Insights `{{appinsights_name}}`, Key Vault `{{key_vault_name}}`, Front Door `{{frontdoor_profile_name}}`, alert rules `dr-lab-*` | |
| Simulated on-premises | West US 3 | `{{rg_onprem}}` | VM `{{onprem_vm_name}}` (no public IP), VNet `{{onprem_vnet_name}}` 10.0.0.0/16 | |

Subscription: `{{subscription_id}}`. **Always pass `--subscription {{subscription_id}}` to every `az` command.**

- VNets: `{{primary_vnet_name}}` 10.10.0.0/16 (APIM subnet 10.10.1.0/24, App Gateway subnet 10.10.6.0/24),
  `{{dr_vnet_name}}` 10.20.0.0/16 (APIM 10.20.1.0/24, App Gateway 10.20.6.0/24, SRE Agent subnet 10.20.5.0/27).
  The on-prem VNet is peered to both regions (`onprem-to-eus2`, `onprem-to-cus`, `eus2-to-onprem`, `cus-to-onprem`).
- Both APIMs expose the same APIs: `orders-api` (path `/orders-api`, Entra ID `validate-jwt`, audience
  `{{api_audience}}`, app role `Orders.Read`) and `gateway-health` (path `/health/`, anonymous, returns
  `{"status","gateway","region","role"}` from the gateway itself).
- Every APIM response carries `x-apim-region` (APIM region display name, e.g. `East US 2`); the backend adds
  `x-backend-region` (e.g. `eastus2`) and `x-app-version`.
- The container apps read env vars `REGION`, `REGION_ROLE` (`primary`|`dr`), `APP_VERSION` (baseline `1.0.0`), `PORT` 8080.
- TLS: one self-signed certificate `api-gateway-tls` (CN `api.contoso.internal`) in Key Vault `{{key_vault_name}}`,
  bound to both gateways. Clients trust it through `/etc/ssl/lab/ca.pem` on the on-prem VM.

### Two consumer paths

1. **Internal / on-premises** — the on-prem VM resolves `api.contoso.internal` through **DNS Private Resolver
   inbound endpoints in both regions** (`dnspr-{{prefix}}-eus2`, `dnspr-{{prefix}}-cus`; systemd-resolved routes
   `~contoso.internal` to both). The private DNS zone `contoso.internal` (in `{{rg_global}}`) holds:
   - `api` A record, **TTL 30**, pointing at the **active** APIM private IP (normally `{{apim_primary_private_ip}}`)
   - `api-eus2` → `{{apim_primary_private_ip}}`, `api-cus` → `{{apim_dr_private_ip}}` (fixed, per-gateway names)
2. **Internet** — Azure Front Door Standard endpoint `https://{{frontdoor_endpoint_hostname}}` → origin group
   `og-apim` with origins `agw-eus2` (priority 1) and `agw-cus` (priority 2) → regional **Application Gateway
   Standard_v2** (`{{agw_primary_name}}` / `{{agw_dr_name}}`, HTTP 80, NSG allows only `AzureFrontDoor.Backend`)
   → HTTPS to the regional APIM private IP with host `api.contoso.internal`. Front Door and the App Gateways
   health-probe the anonymous **deep** endpoint `/health/deep` (APIM calls the regional backend `/healthz`), so an
   origin goes unhealthy when either the regional gateway or the regional backend is down. Front Door probes every
   15 s; traffic returns to a recovered origin automatically (≈1 min observed; the 10-min restore delay setting did not hold it back in rehearsal). The `orders-api` policy
   rejects (403) App-Gateway-sourced requests whose `X-Azure-FDID` header is not this Front Door profile.

### What "failover" means in this lab

| Path | How it fails over | Your job |
|---|---|---|
| **Internet** | **Automatic.** Front Door marks `agw-eus2` unhealthy and sends traffic to `agw-cus`. Failback is automatic too (≈1 min after `agw-eus2` is healthy). | **Verify, correlate and report — read-only.** Never enable/disable origins: a Front Door config change takes 3–20 min to propagate and the rehearsal showed it delays recovery and causes flaps. A temporary internet/internal region split is fine (stateless API). |
| **Internal** | **Manual, human-approved.** (1) scale the DR container app to min replicas 1, (2) smoke-test the DR gateway, (3) **update** the `api` A record to `{{apim_dr_private_ip}}`. Optional: promote DR APIM Developer → Premium (30–60+ min, only on explicit request). | Propose the runbook (subagent `regional-failover`), execute each step only after approval. |

### Agents

| Agent | Region | Role |
|---|---|---|
| `{{sre_ops_agent_name}}` | East US 2 | Application/workload agent: owns the **East US 2** in-region alerts `app-lab-orders-*-eus2` (5xx after a release, latency, APIM throttling) and the global `app-lab-client-*` identity alerts (`app-incident-investigator`), revisions, app config, zone-resilience reviews. Fixes in place, never fails over, never writes in Central US. Read-only A2A handler: `ops-status`. In production it also receives ServiceNow incidents. |
| `{{sre_dr_agent_name}}` | Central US | DR orchestrator: owns `dr-lab-*` Azure Monitor alerts, the P1 major-incident HTTP trigger, the DR readiness check (on demand; daily task optional), the failover/failback runbook and DNS (`regional-failover`), plus the **Central US** in-region alerts `app-lab-orders-*-cus` (`app-incident-investigator-cus`). Never writes in East US 2 app resources. Read-only A2A handler: `dr-status`. Survives the loss of East US 2. |

### Separation of duties / A2A contract

- **Region-local ownership.** Each event has exactly one owner agent and one owner thread: regional events
  (`dr-lab-*`), P1, failover/failback and DNS → DR agent; East US 2 app + identity → ops agent; Central US app → DR
  agent. Neither agent writes in the other's region or on the other's resources.
- **Incoming A2A is read-only** (`dr-status` / `ops-status`): they answer, never write, never propose actions and never
  call `RemoteAgent` back (no ping-pong). **Never send a write request over A2A** — work for the other agent reaches it
  through its own alert or incident.
- **One question per event, by the owner thread only**, time-boxed (~2 min), never retried. No answer is itself evidence
  (the other region may be down) — record it and continue alone.
- **Defer when the other owns it — one shared in-region test** (`regional-failover` Step 0b = `app-incident-investigator`
  step 4): East US 2 is **regional** (DR owns) if an independent platform signal exists (Service Health `eastus2`,
  `chaos-*`/`s05-*` NSG deny, peering down, ops agent unreachable) or the East US 2 gateway is not answering; otherwise
  it is **in-region** (ops owns), even if `dr-lab-api-unreachable-*`/`origin-degraded` fired as a side effect (crash
  loop, ≥8 s latency). The non-owner posts one handoff line ("owned by …"), no parallel triage, no A2A, no write.
  Correlating, P1 and chat threads defer to the alert-owned thread (`regional-failover` Step 0). After a failover,
  East US 2 `dr-lab-*` alerts do not stop `app-incident-investigator-cus` from fixing a Central US app fault.
- **"East US 2 gateway answering"** is measured on **current** probe rows only — never on a 10–30 min window, which
  still holds the healthy rows from before an outage (the `dr-lab-*` alerts fire 2–5 min after onset):
  ```kusto
  ApiProbe_CL
  | where TimeGenerated > ago(5m) and Target in ("internal", "internet")
  | summarize Rows=count(), Answered=countif(Status != 0 and ApimRegion == "East US 2"),
              arg_max(TimeGenerated, Status, ApimRegion) by Target
  | extend Answering = Status != 0 and ApimRegion == "East US 2" and Answered * 2 >= Rows
  ```
  **Answering** = at least one `Target` has `Answering == true` (its latest row was answered by the East US 2 APIM,
  any HTTP status, and ≥50 % of its last-5-min rows were). No rows at all → not answering (and check
  `dr-lab-probe-telemetry-missing`). If the newest row is older than ~3 min (ingestion lag), re-run once after 2 min.

### Where the evidence is (Log Analytics `{{law_name}}`, customer id `{{law_customer_id}}`)

- `ApiProbe_CL` — synthetic probe from the on-prem VM every 30 s, both paths: `Target` (`internal`|`internet`),
  `Url`, `Status` (HTTP code, **0 = connection failure**), `LatencyMs`, `ApimRegion`, `BackendRegion`,
  `AppVersion`, `ResolvedIp` (internal path: what `api.contoso.internal` resolved to), `Source`, `Error`.
  A third probe, `Target == "client-app"` (`client-probe.timer`, every 30 s), tests the **orders-client app
  registration** (`{{client_app_id}}`) end to end: latest Key Vault secret `{{client_secret_kv_name}}` → fresh Entra
  client-credentials token → `/orders-api/orders`. Extra columns: `AuthStage` (`keyvault`|`token`|`api`|`ok` — the stage
  that failed, or `ok`) and `SecretExpiresInDays` (-1 = unknown); `Error` is prefixed `keyvault:`, `token: AADSTS…` or `api:`.
  It is an **identity** signal, not a regional one: the `dr-lab-*` alerts only look at `internal`/`internet`.
- `SimulatedServiceHealth_CL` — simulated Service Health events: `TrackingId`, `Region`, `Services`,
  `Status` (`Active`|`Resolved`), `Severity` (`Incident`|`Advisory`), `Title`, `Description`.
- `AppAvailabilityResults` in `{{appinsights_name}}` — availability test `avail-internet-health` on
  `https://{{frontdoor_endpoint_hostname}}/health/`.
- Front Door metric `OriginHealthPercentage` (dimension `Origin`) on `{{frontdoor_profile_name}}`.
- Diagnostic logs (diagnostic settings → `{{law_name}}`): APIM `ApiManagementGatewayLogs`, App Gateway access/health
  logs, Front Door `FrontDoorAccessLog` / `FrontDoorHealthProbeLog` (in `AzureDiagnostics` or resource-specific
  tables), Container Apps `ContainerAppConsoleLogs_CL` / `ContainerAppSystemLogs_CL`.
- Alert rules (all in `{{rg_global}}`): `dr-lab-api-unreachable-internal` (Sev1), `dr-lab-api-unreachable-internet` (Sev2),
  `dr-lab-service-health-eastus2` (Sev1), `dr-lab-internet-origin-degraded` (Sev2), `dr-lab-probe-telemetry-missing`
  (Sev2 — no `ApiProbe_CL` rows for 10 min: a monitoring blind spot, never a failover signal on its own),
  `dr-lab-real-service-health`.
- **In-region** alert rules (also in `{{rg_global}}`, one per region, from `ApiManagementGatewayLogs`):
  `app-lab-orders-5xx-<eus2|cus>` (Sev2, ≥5% 5xx), `app-lab-orders-latency-<eus2|cus>` (Sev3, p95 > 1 s),
  `app-lab-orders-throttled-<eus2|cus>` (Sev3, HTTP 429s). They mean *the region is up but the application misbehaves*:
  owned **region-locally** — `-eus2` by `{{sre_ops_agent_name}}` (`app-incident-investigator`), `-cus` by
  `{{sre_dr_agent_name}}` (`app-incident-investigator-cus`) — fixed in place (rollback, restart, policy fix),
  **never a failover trigger**. They count only errors returned by the backend app and latency of backend-answered
  calls, so a regional outage (gateway cannot reach the backend, or nothing reaches the gateway) does not fire them;
  if one fires during a regional event it is a symptom: the ops agent records the DR agent as owner and takes no action. The backend fault switches `FAULT_ERROR_RATE`
  and `FAULT_LATENCY_MS` (env vars on `orders-api`) are lab fault injection, never part of a good release.
- **Global identity** alert rules (in `{{rg_global}}`, tag `regionRole=global`, description prefixed `[global]`, from the
  `client-app` probe): `app-lab-client-auth-failures` (Sev2, ≥3 and ≥50% of client-app runs in 5 min rejected on a
  credential error: `keyvault`/`token` 4xx or `api` 401/403; `Status 0`/5xx/429 connectivity failures excluded) and
  `app-lab-client-secret-expiring` (Sev3, `SecretExpiresInDays` ≤ 14). Owned by `{{sre_ops_agent_name}}` (response
    plan `app-lab-eus2`). Entra ID is global and both gateways validate the same tokens, so **failover never helps**:
  the fix is a Key Vault secret rollback or a proper credential rotation. The DR agent ignores them and is never paged.
  Both agents hold **Key Vault Reader** on `{{key_vault_name}}` (secret metadata: versions, created, expiry, tags — never
  values); read it with `az rest` (data plane `https://{{key_vault_name}}.vault.azure.net/...` with `--resource https://vault.azure.net`).
- The on-prem VM has no public IP: run commands on it with `az vm run-command invoke -g {{rg_onprem}} -n {{onprem_vm_name}}
  --command-id RunShellScript --scripts "..." --subscription {{subscription_id}}` (the probe is `api-probe.timer`, script `/opt/lab/probe.sh`).
  Keep `--scripts` to a single simple command — inline curl/token/quoting is rejected by command validation.
  `vm run-command invoke` is a **write** operation for the CLI tool (submit it as a write command; it needs approval in
  Review mode even though the smoke test itself only reads). `az keyvault` data-plane commands are not supported by the
  agent CLI — read certificate expiry from `az apim show ... --query hostnameConfigurations`.
  Gateway smoke test: `--scripts "/opt/lab/smoke.sh <gateway-ip>"` (`RESULT PASS` = `/health/`, `/health/deep` and
  authenticated `/orders` all 200; the `orders` line shows `apim=`/`backend=` region).
