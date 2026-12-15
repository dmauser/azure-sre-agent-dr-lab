# Scenario Controller

The Scenario Controller is a web console for the lab. It shows the architecture live, traces the failover and
failback step by step, and lets a presenter inject and reset the five scenarios without a terminal. It runs as an
Azure Container App in **Central US**, so it stays up while East US 2 is down. Everyone must sign in with
**Microsoft Entra ID**.

| | |
|---|---|
| **URL** | `terraform -chdir=infra/terraform output -raw controller_url` (also printed by `deploy.ps1`) |
| **Deployed by** | [`infra/terraform/controller.tf`](../infra/terraform/controller.tf) + [`scripts/deploy-controller.ps1`](../scripts/deploy-controller.ps1), both run by `scripts/deploy.ps1` |
| **Source** | [`apps/scenario-controller/`](../apps/scenario-controller) (React + Vite frontend, Express + TypeScript backend, one image) |
| **Identity** | User-assigned managed identity `id-<prefix>-controller-<suffix>`, least-privilege RBAC ([below](#identity-and-rbac)) |
| **Cost** | About **$1.5 per day** (~$45 per month), see [Cost](#cost) |
| **Turn off** | `./scripts/deploy.ps1 -SkipController`, or `deploy_controller = false` in `terraform.auto.tfvars.json` |

The controller complements the other views of the lab:

- The **SRE Agent portal** (<https://sre.azure.com>) is where the agents reason and where a human approves actions.
- The **Azure Monitor workbook** ([WORKBOOK.md](WORKBOOK.md)) is the portal view of the same telemetry.
- The controller is the **presenter's screen**: one page that shows where traffic flows now, which runbook step the
  agents have reached, and who did it.

The agents are always the primary actors. The controller observes them; its manual buttons are a clearly labelled
fallback.

## Contents

- [What it shows](#what-it-shows)
- [Architecture](#architecture)
- [Runbook progress: how the steps are derived](#runbook-progress-how-the-steps-are-derived)
- [Client views](#client-views)
- [Scenarios and manual actions](#scenarios-and-manual-actions)
- [Sign-in](#sign-in)
- [Identity and RBAC](#identity-and-rbac)
- [Deploy, update, remove](#deploy-update-remove)
- [Configuration](#configuration)
- [Local development](#local-development)
- [Cost](#cost)
- [Troubleshooting](#troubleshooting)
- [Design decisions](#design-decisions)

## What it shows

The page refreshes itself (state every 15 seconds, telemetry every 45 seconds) and has a dark and a light theme.
From top to bottom:

| Panel | What you see | Source |
|---|---|---|
| **Header** | The current phase (*Normal*, *Incident*, *Mitigated – serving from Central US*, *Failing back*, *Restored*) and links to the SRE Agent portal, the workbook, Log Analytics, Front Door and Application Insights | Derived state |
| **Live architecture** | Animated diagram: internet and on-prem clients, Front Door, Private DNS, Azure Monitor, and both regions (App Gateway → internal APIM → orders-api) plus the two SRE agents. Nodes are coloured by health. The **internal path** follows the `api` A record. The **internet path** follows the enabled Front Door origins and the region that actually answered. Failing links are red; standby links are dimmed. The node involved in the current runbook step pulses (for example the DNS node during the DNS swap). | ARM reads, probes |
| **Runbook progress** | Failover steps 0–5 and failback steps 0–4, each *pending / in progress / done / failed*, with a timestamp and the **actor** (SRE agent, user, Chaos Studio, or the controller). An **RTO** timer is compared with the 15-minute target, then the total failover duration is shown. | Activity log, ARM, ApiProbe_CL |
| **Status gauges** | DNS target (PRIMARY / DR), Front Door origin states, DR orders-api `minReplicas` and running replicas, Chaos experiment status, active `dr-lab-*` alerts, DR APIM SKU (read-only), injected faults | ARM, Alerts Management |
| **Client views** | *Internet client* and *Internal (on-prem) client* side by side: last status, `x-apim-region`, `x-backend-region`, latency, resolved IP or origin, and a sparkline of status and region | Controller probes, ApiProbe_CL |
| **Probe charts** | Per-minute success and failure by target over the lookback window | ApiProbe_CL |
| **Scenarios** | Cards S01–S05 with **Inject**, **Verify** and **Reset** (each with a confirmation dialog), plus **Manual failover** and **Manual failback**. Live output of each action is streamed in the card. | ARM writes |
| **Timeline** | Chaos executions, alerts fired and resolved, and activity-log writes on the DNS record, Front Door origins, the DR container app, NSGs, peerings and the VM run command, each with its actor | Activity log, Alerts Management, Chaos |
| **SRE Agent threads** | Recent investigations on the DR agent `sre-dr-cus`, with status and whether one is waiting for approval | SRE Agent data plane |

## Architecture

```mermaid
flowchart LR
    user([Presenter / audience<br/>browser]) -->|HTTPS| auth[Container Apps<br/>built-in auth<br/>Microsoft Entra ID]
    subgraph rgc["rg-drlab-control-cus · Central US"]
        auth --> app["ca-drlab-controller<br/>Express API + React UI<br/>0.5 vCPU / 1 GiB, 1 replica"]
        acr[(ACR Basic<br/>scenario-controller:hash)] -.->|AcrPull, managed identity| app
        id[[UAMI<br/>id-drlab-controller]] --- app
    end
    app -->|ARM reads + scenario writes| arm[(Azure Resource Manager<br/>DNS, Front Door, Container Apps,<br/>NSGs, peerings, Chaos, activity log)]
    app -->|KQL| law[(Log Analytics<br/>ApiProbe_CL)]
    app -->|Logs Ingestion| dcr[(DCR<br/>SimulatedServiceHealth_CL)]
    app -->|GET /orders-api/orders<br/>Orders.Read token| afd[Azure Front Door]
    app -->|threads, HTTP trigger| sre[SRE Agent sre-dr-cus]
    app -->|stdout logs| law
```

- **One image.** The backend serves the built frontend from `/` and the JSON API from `/api/*`.
- **A collector polls Azure** in the background and keeps the latest snapshot in memory, at three speeds:
  - fast: DNS, Front Door, replicas, Chaos;
  - slow: activity log, alerts, Log Analytics, SRE threads;
  - probe: its own Front Door calls.

  Browsers only read that snapshot, so ten people watching the demo cost the same Azure calls as one.
- **Actions** (inject, reset, manual failover) run in the backend and are audited. Each one is logged to the
  container log with the signed-in user, taken from the `X-MS-CLIENT-PRINCIPAL-NAME` header that Easy Auth sets.
- **No secrets in the app.** Every Azure call uses the user-assigned managed identity (`DefaultAzureCredential` with
  `AZURE_CLIENT_ID`). The only secret is the Entra sign-in client secret, which Easy Auth holds.

| Path | File |
|---|---|
| HTTP server, routes, `/healthz` | `backend/src/index.ts` |
| Polling, snapshot | `backend/src/collector.ts`, `state.ts` |
| Runbook progress tracker | `backend/src/runbook.ts` |
| Activity log, actor mapping | `backend/src/activity.ts`, `config.ts` |
| Controller probes (internet client) | `backend/src/probes.ts` |
| Log Analytics, Logs Ingestion | `backend/src/telemetry.ts` |
| Scenarios S01–S05, manual failover/failback | `backend/src/scenarios.ts` |
| SRE Agent data plane | `backend/src/sre.ts` |
| Diagram, tracker, client views, cards | `frontend/src/components/*.tsx` |

## Runbook progress: how the steps are derived

There is no manual input. Each step is computed from real state, and the steps mirror the runbook in
[`sre-agent/subagents/regional-failover.md`](../sre-agent/subagents/regional-failover.md).

**Failover**

| # | Step | Done when | Timestamp and actor from |
|---|---|---|---|
| 0 | **Detect** | The first failed probe in ApiProbe_CL or in the controller's own probes, a running Chaos experiment, or a fired `dr-lab-*` alert. This time is *impact start* and starts the RTO timer. | Probe or alert time; the alert rule |
| 1 | **DR warm-up** | DR orders-api `minReplicas` is 1 and a revision is running | Activity log write on the container app |
| 2 | **Smoke test DR gateway** | A `runCommand/action` on `vm-drlab-onprem` after impact start succeeded | Activity log |
| 3 | **DNS swap** | `api` A record is the DR APIM IP | Activity log write on the record |
| 4 | **Pin internet to DR** | Front Door origin `agw-eus2` is Disabled | Activity log write on the origin |
| 5 | **Verify** | Internal and internet probes return 200 from Central US. Phase becomes **Mitigated**, the RTO timer stops and is compared with the 15-minute target. | Probes |

**Failback**

| # | Step | Done when |
|---|---|---|
| 0 | **Primary healthy** | No fault signal on East US 2 (no running Chaos, no injected faults, no firing alerts) for 15 minutes. A countdown shows the remaining stability time, the runbook criterion. |
| 1 | **DNS back to primary** | `api` A record is the primary APIM IP |
| 2 | **Re-enable primary origin** | `agw-eus2` is Enabled |
| 3 | **DR back to warm standby** | DR orders-api `minReplicas` is 0 |
| 4 | **Verify primary** | Probes return 200 from East US 2. Phase becomes **Restored** and the total failover duration is shown. |

**Actors.** The caller of each activity-log event is mapped to a friendly label. The SRE agents' managed
identities become *SRE Agent sre-dr-cus* / *sre-ops-eus2*, and the controller's identity becomes
*Scenario Controller*. A user principal name is shown as is. Extra principals can be named with the `ACTORS_JSON`
setting. This is how the audience sees that the agent made the change after a human approved it.

> The Azure activity log lags real time by 2–10 minutes. A step can turn **done** from live state, with its actor and
> timestamp filled in a few minutes later. The tracker says so in the step detail.

## Client views

| Card | Perspective | How |
|---|---|---|
| **Internet client** | An external consumer calling Front Door | The controller calls `https://<afd-endpoint>/orders-api/orders` every few seconds with an Entra token for the Orders API. The controller identity holds the **Orders.Read** app role, granted by `azuread_app_role_assignment.controller` the same way the on-prem VM gets it. It also calls `/health/deep` anonymously. |
| **Internal (on-prem) client** | The on-prem VM in West US 3 calling `api.contoso.internal` | Rows from `ApiProbe_CL` where `Target == "internal"`, written every minute by the probe on the VM. The card shows **"as of"** the time of the last row, because Log Analytics ingestion adds about 1–3 minutes of lag. |

Both cards show the region headers (`x-apim-region`, `x-backend-region`), so they show directly who served the call.
The same data drives the animated paths in the diagram.

**Why there is no "Azure private client (Central US)" card.** This card was considered: the controller would call
`https://api.contoso.internal` from a VNet-integrated environment in the DR VNet. It was not built, for three reasons:

- It needs a new Container Apps environment with VNet integration. The current one has none, and Terraform would
  have to replace it.
- It needs a new subnet in the DR VNet plus trust for the lab CA.
- That client would only show Central US's view of the private DNS zone, which the internal card already covers.

The lab rule is *additions only, no change to routing*, so the card was left out.

## Scenarios and manual actions

The cards do through ARM REST what the PowerShell scripts in [`scenarios/`](../scenarios) do. Every action asks for
confirmation first.

| Card | Inject | Reset |
|---|---|---|
| **S01** East US 2 APIM outage | Starts Chaos experiment `chaos-<prefix>-apim-eus2-outage` | Cancels the experiment |
| **S02** Service Health advisory | Writes a simulated incident to `SimulatedServiceHealth_CL` (Logs Ingestion) | Writes the *resolved* record |
| **S03** ITSM major incident (P1) | Fires the DR agent's HTTP trigger, like a ServiceNow P1 | Nothing to undo |
| **S04** Stale DR deployment | Rolls the DR orders-api back to the stale image version | Restores the current version |
| **S05** Full regional outage | Disconnects the on-prem ↔ primary peering, blocks Front Door at the primary App Gateway NSG, starts the APIM outage and the Service Health incident | Undoes all four |

**Verify** checks the scenario's expected state, for example that the DR region is serving traffic after S01.

**Manual failover / failback** are labelled *MANUAL FALLBACK – the SRE agents are the primary actors*:

- **Failover:** DR `minReplicas` to 1, DNS to the DR IP, `agw-eus2` disabled.
- **Failback:** the reverse. Failback refuses to run while East US 2 still has active faults.

**Never from the UI:** promoting the DR APIM SKU. The gauge shows the SKU read-only. Use
`scripts/failover.ps1 -PromoteApim` if you need it ([ARCHITECTURE.md](ARCHITECTURE.md)).

Only one action runs at a time. The card streams its log, and `GET /api/actions` keeps the recent history.

## Sign-in

The controller uses **Container Apps built-in authentication (Easy Auth)** with Microsoft Entra ID, configured in
Terraform (`azapi_resource.controller_auth`):

- **Unauthenticated requests** get `302` to `login.microsoftonline.com/<tenant>/oauth2/v2.0/authorize`. This applies to `/` and `/api/*`.
- **`/healthz`** is excluded and anonymous, so the platform liveness probe and `validate.ps1` can reach it. It
  returns only health booleans, failing source names and the probe mode — no lab data.
- **App registration:** `azuread_application.controller` (`<prefix>-scenario-controller-<suffix>`). It is
  single-tenant, its redirect URI is `<url>/.auth/login/aad/callback` and it asks only for Graph `User.Read`. Terraform
  creates its client secret and stores it as the container app secret `microsoft-provider-authentication-secret`.
- **Who can sign in:**
  - **By default:** any user of the lab tenant.
  - **To restrict it:** set `controller_allowed_user_object_ids` to a list of user object IDs. The service principal
    then requires assignment, and only those users get in:

    ```json
    { "controller_allowed_user_object_ids": ["00000000-0000-0000-0000-000000000000"] }
    ```

- **No IP allow-list.** Sign-in is the only control, by design.

## Identity and RBAC

The user-assigned identity `id-<prefix>-controller-<suffix>` holds these roles and nothing at subscription scope.

| Role | Scope | Why |
|---|---|---|
| **AcrPull** | Controller ACR | Pull the image |
| **Reader** | `rg-<prefix>-global`, `-primary-eus2`, `-dr-cus`, `-onprem`, `-control-cus` | Read DNS, Front Door, Container Apps, APIM SKU, alerts, Chaos, activity log |
| **Log Analytics Reader** | Lab Log Analytics workspace | Query `ApiProbe_CL`, `SimulatedServiceHealth_CL` |
| **Monitoring Metrics Publisher** | Lab DCR | S02: write the simulated Service Health record |
| **SRE Agent Standard User** | `sre-dr-cus` only | List threads, fire the S03 HTTP trigger |
| **`<prefix>-scenario-controller-<suffix>`** (custom) | Only the resources the scenarios touch ([below](#custom-role-actions)) | Scenario inject and reset, manual failover and failback |
| **Orders.Read** (app role, not RBAC) | Orders API app registration | The internet client's authenticated call |

### Custom role actions

The custom role is defined in `rg-<prefix>-global`, can be assigned in the four lab resource groups, and contains
only these actions:

| Area | Actions | Assigned on |
|---|---|---|
| Chaos | `experiments/read`, `start/action`, `cancel/action` | The Chaos experiment |
| Private DNS | `privateDnsZones/read`, `A/read`, `A/write` | The `contoso.internal` zone |
| Front Door | `profiles/read`, `originGroups/read`, `origins/read`, `origins/write` | The Front Door profile |
| Container Apps | `containerApps/read`, `write`, `managedEnvironments/read`, `join/action` | DR orders-api and its environment |
| NSG rules | `networkSecurityGroups/read`, `securityRules/read`, `write`, `delete` | Primary APIM NSG, primary App Gateway NSG |
| Peering | `virtualNetworks/read`, `peer/action`, `virtualNetworkPeerings/read`, `write` | Primary and on-prem VNets |

The controller cannot read Key Vault, cannot change APIM, and cannot touch the agents' configuration. Its blast radius
equals what the scenario scripts do. See also [SECURITY.md](SECURITY.md#scenario-controller).

## Deploy, update, remove

**Deploy.** `scripts/deploy.ps1` does everything; there are no manual steps:

1. `terraform apply` creates these resources (all tagged with the lab's common tags):
   - the resource group `rg-<prefix>-control-cus`;
   - the ACR `acr<prefix>ctl<suffix>`;
   - the Container Apps environment `cae-<prefix>-control-<suffix>`, logging to the lab workspace;
   - the identity and its role assignments;
   - the Entra app registration and the container app;
   - the Easy Auth configuration.

   The container app starts on a public placeholder image.
2. `scripts/deploy-controller.ps1` reads the Terraform outputs and builds both apps (`npm ci && npm run build`). It
   then builds the image in ACR with `az acr build`, so no local Docker is needed. The image is tagged with a hash of
   its content, rolled out with `az containerapp update --image`, and the script waits until `/healthz` returns `ok`.

**Update after a code change.**

```powershell
./scripts/deploy-controller.ps1            # rebuilds only if the content hash changed
./scripts/deploy-controller.ps1 -Force     # rebuild and roll out anyway
```

Terraform ignores the container image (`lifecycle.ignore_changes`), so a later `terraform plan` stays clean after a
rollout. Configuration changes (environment variables, scale, auth) go through Terraform.

**Check.** `scripts/validate.ps1` includes two controller checks:

- `/healthz` returns `ok` with no failing sources;
- `/` redirects to `login.microsoftonline.com`.

**Remove.**

- To remove only the controller: `./scripts/deploy.ps1 -SkipController`. Terraform destroys every controller
  resource, including the app registration and the custom role.
- `scripts/destroy-lab.ps1` removes it with the rest of the lab.
  - If it falls back to `az group delete`, it also deletes `rg-<prefix>-control-cus`.
  - In that case it also deletes the `<prefix>-scenario-controller-*` app registration and custom role, which live
    outside any resource group.

## Configuration

Terraform sets every setting as an environment variable on the container app (`local.controller_env` in
`controller.tf`). The ones you may want to change:

| Variable | Default | Meaning |
|---|---|---|
| `WORKBOOK_URL` | Portal link to the lab workbook | Header link *Workbook* |
| `SRE_PORTAL_URL` | `https://sre.azure.com` | Header link *SRE Agent* |
| `LOOKBACK_HOURS` | `6` | Window for the timeline and the runbook tracker |
| `RTO_TARGET_MINUTES` | `15` | RTO target shown next to the timer |
| `STABILITY_MINUTES` | `15` | Failback step 0 stability window |
| `ARM_POLL_SECONDS` / `SLOW_POLL_SECONDS` / `PROBE_INTERVAL_SECONDS` | `15` / `45` / `10` | Polling intervals |
| `ACTORS_JSON` | `{}` | Extra `{"<objectId>": "label"}` actor names for the timeline |

All other variables (resource names, IPs, endpoints) come from Terraform outputs; their names are listed in
`backend/src/config.ts`.

## Local development

```powershell
terraform -chdir=infra/terraform output -json > apps/scenario-controller/.lab-outputs.json
cd apps/scenario-controller/backend
npm ci
$env:LAB_OUTPUTS_FILE = (Resolve-Path ../.lab-outputs.json); $env:PORT = 8080
npm run dev                         # uses your az login through DefaultAzureCredential

cd ../frontend; npm ci; npm run dev # Vite on :5173, proxies /api and /healthz to :8080
```

Run locally, the backend uses your own Azure CLI identity. The CLI cannot get a token for the Orders API audience,
so the internet client falls back to anonymous `/health/deep`; in Azure the managed identity calls
`/orders-api/orders`. Without Easy Auth in front, the user shows as *local developer*. Delete `.lab-outputs.json`
when you are done; it is not secret, but it is tenant-specific.

## Cost

| Resource | Size | Per day | Per month |
|---|---|---|---|
| Container App | 0.5 vCPU / 1 GiB, 1 replica always active (consumption) | ~$1.30 | ~$39 |
| Container Registry | Basic | ~$0.17 | ~$5 |
| Log Analytics ingestion | Controller logs, a few MB/day | < $0.05 | ~$1 |
| Container Apps environment, identity, app registration | | $0 | $0 |
| **Total** | | **~$1.5** | **~$45** |

These figures are list prices, before the per-subscription Container Apps free grant. Azure calls made by the controller
are free. To save money while the lab sits idle, deploy with `-SkipController`; the rest of the lab is unaffected. See
[COST.md](COST.md#scenario-controller).

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `/healthz` lists `law` (or `activity`) in `failingSources` right after a deployment | RBAC propagation; Log Analytics returns 403 for ~3 minutes after the role assignment is created. Wait and refresh. |
| The browser loops back to the sign-in page, or `AADSTS50011` | The redirect URI does not match the URL. Run `terraform apply` again (the URI is computed from the environment's default domain). |
| `AADSTS50105` *not assigned to a role* | `controller_allowed_user_object_ids` is set and your user is not in it. |
| Runbook step shows **done** but no actor | The activity log has not caught up (2–10 minutes). |
| SRE thread still shows *awaiting approval* after the incident was resolved | That flag comes from the agent's data plane and can remain set after resolution; open the thread in the SRE portal. |
| Internet card says *anonymous /health/deep* in Azure | The Orders.Read app role assignment is missing or new; check `azuread_app_role_assignment.controller` and wait a few minutes for the token to include the role. |
| Action fails with `AuthorizationFailed` | The resource is not in the custom role's assignment list; see [Identity and RBAC](#identity-and-rbac). |
| App does not start after `deploy-controller.ps1` | Check the logs (below); `/healthz` must answer on port 80. |

```powershell
$o = (Get-Content .lab-state.json | ConvertFrom-Json).tf
az containerapp logs show -g $o.controller_rg -n $o.controller_app_name --tail 100 --subscription <subscription-id>
az containerapp revision list -g $o.controller_rg -n $o.controller_app_name -o table --subscription <subscription-id>
Invoke-RestMethod "$($o.controller_url)/healthz"
```

## Design decisions

| Decision | Why |
|---|---|
| Container Apps in Central US, not East US 2 | The console must stay up during an East US 2 drill. |
| Separate resource group and environment | No change to the lab's own resources: the controller is additions-only in Terraform and removable with one flag. |
| Easy Auth instead of in-app login | No auth code in the app, and no tokens in the browser. The platform handles sign-in, session cookies and the `/healthz` exclusion. |
| Backend polls, browsers read a snapshot | Predictable ARM and Log Analytics load whatever the audience size, and no Azure tokens in the browser. |
| Custom role scoped per resource | Least privilege: the controller can do exactly what the scenario scripts do, on exactly those resources. |
| No APIM SKU promotion from the UI | Slow (30–45 min) and expensive; it stays an explicit, scripted decision. |
| Image built by `az acr build`, tag = content hash | No local Docker; deterministic, idempotent rollouts; Terraform plan stays clean. |
