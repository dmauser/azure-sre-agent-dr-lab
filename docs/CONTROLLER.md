# Scenario Controller

The Scenario Controller is a web console for the lab. It shows the architecture live, traces the failover and
failback step by step, and lets a presenter inject and reset the nine scenarios without a terminal. It runs as an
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
| **Scenarios** | Two groups of cards with **Inject**, **Verify** and **Reset** (each with a confirmation dialog). *Regional failover drills*: S01–S05 (DR agent) plus **Manual failover** and **Manual failback**. *In-region incidents — ops agent, no failover*: S06–S10, each showing the owning agent, the expected alert, the expected agent action, the DR agent's stance and its **live signals** (alert state plus the one metric that scenario moves; S09 has an on-demand zone table; S10 has an inject-mode selector and the Key Vault versions of the client secret). Live output of each action is streamed in the card. | ARM writes, VM run command |
| **In-region monitor** | Above the S06–S10 cards, refreshed every 30 seconds: orders-api gateway health per region over the last 10 minutes (`getOrder` 5xx %, p95 `TotalTime`, HTTP 429 count), the nine `app-lab-*` alert rules (log and metric; *fired / resolved / quiet*), the orders-api revision, `APP_VERSION`, any `FAULT_*` variables, replica and restart counts per region, the `getOrder` operation policy on the primary APIM, and the global identity block (client-app probe, `app-lab-client-*` alerts). See [In-region monitor](#in-region-monitor). | `ApiManagementGatewayLogs`, `ApiProbe_CL`, Alerts Management, Azure Monitor metrics, ARM, Key Vault |
| **Timeline** | Chaos executions, alerts fired and resolved, and activity-log writes on the DNS record, Front Door origins, the DR container app, NSGs, peerings and the VM run command, each with its actor | Activity log, Alerts Management, Chaos |
| **SRE Agent threads** | Recent investigations on the DR agent `sre-dr-cus`, with status and whether one is waiting for approval | SRE Agent data plane |

## Architecture

<details open>
<summary><b>Diagram: Architecture</b> (click to collapse/expand)</summary>

```mermaid
flowchart LR
    user([Presenter / audience<br/>browser]) -->|HTTPS| auth[Container Apps<br/>built-in auth<br/>Microsoft Entra ID]
    subgraph rgc["rg-drlab-control-cus · Central US"]
        auth --> app["ca-drlab-controller<br/>Express API + React UI<br/>0.5 vCPU / 1 GiB, 1 replica"]
        acr[(ACR Basic<br/>scenario-controller:hash)] -.->|AcrPull, managed identity| app
        id[[UAMI<br/>id-drlab-controller]] --- app
    end
    app -->|ARM reads + scenario writes| arm[(Azure Resource Manager<br/>DNS, Front Door, Container Apps,<br/>NSGs, peerings, Chaos, APIM op policy,<br/>VM run command, activity log)]
    app -->|KQL| law[(Log Analytics<br/>ApiProbe_CL)]
    app -->|Logs Ingestion| dcr[(DCR<br/>SimulatedServiceHealth_CL)]
    app -->|GET /orders-api/orders<br/>Orders.Read token| afd[Azure Front Door]
    app -->|threads, HTTP trigger| sre[SRE Agent sre-dr-cus]
    app -->|stdout logs| law
```

</details>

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
| Scenarios S01–S10, manual failover/failback | `backend/src/scenarios.ts` |
| In-region helpers: env faults, APIM operation policy, on-prem load generator, zone posture | `backend/src/inregion.ts` |
| S10 global identity: Key Vault secret versions (data plane), client-app probe reads | `backend/src/identity.ts` |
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
| 4 | **Internet (Front Door)** | The internet probe is served by Central US. Automatic: Front Door priority routing moves it, the runbook does not touch Front Door. If `agw-eus2` was disabled manually (`failover.ps1 -ForceFrontDoor` or an older runbook), the step shows it. | Probes; activity log write on the origin if one was disabled |
| 5 | **Verify** | Internal and internet probes return 200 from Central US. Phase becomes **Mitigated**, the RTO timer stops and is compared with the 15-minute target. | Probes |

**Failback**

| # | Step | Done when |
|---|---|---|
| 0 | **Primary healthy** | No fault signal on East US 2 (no running Chaos, no injected faults, no firing alerts) for 15 minutes. A countdown shows the remaining stability time, the runbook criterion. |
| 1 | **DNS back to primary** | `api` A record is the primary APIM IP |
| 2 | **Front Door back to primary** | The internet probe is served by East US 2 again. Automatic once `agw-eus2` probes healthy; if the origin was disabled manually, the step shows it until `failback.ps1` re-enables it. |
| 3 | **DR back to warm standby** | DR orders-api `minReplicas` is 0 |
| 4 | **Verify primary** | Probes return 200 from East US 2. Phase becomes **Restored** and the total failover duration is shown. |

**Actors.** The caller of each activity-log event is mapped to a friendly label. The SRE agents' managed
identities become *SRE Agent sre-dr-cus* / *sre-ops-eus2*, and the controller's identity becomes
*Scenario Controller*. A user principal name is shown as is. Extra principals can be named with the `ACTORS_JSON`
setting. This is how the audience sees that the agent made the change after a human approved it.

**Reset clocks.** The runbook looks back `LOOKBACK_HOURS` (6 h), so rehearsals shortly before a demo show up in the
RTO and duration clocks. **↺ Reset clocks** on the Runbook progress card (`POST /api/runbook/reset-clocks`) makes the
runbook ignore probes, alerts and changes before that moment. It is only allowed when the phase is *Normal* or
*Restored*, changes nothing in Azure, and is held in memory: a controller restart or redeploy falls back to the normal
lookback window.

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

### In-region incidents (S06–S10)

These cards sit in their own group, *In-region incidents — ops agent, no failover*. The owner is the ops agent
`sre-ops-eus2`. Each incident is fixed in place in East US 2, and nothing fails over. Every card acts only on
`rg-<prefix>-primary-eus2`. The orders-api faults never touch `/healthz`, so health probes and Front Door stay green.
The DR agent `sre-dr-cus` is expected to stay out or answer that the incident is not regional.

| Card | Inject | Expected alert → agent action | Reset |
|---|---|---|---|
| **S06** Bad release | Sets `APP_VERSION=1.4.0` and `FAULT_ERROR_RATE=0.4` on the primary orders-api in one update (new revision; HTTP 500 on `GET /orders/{id}`), waits for the rollout, starts load | `app-lab-orders-5xx-eus2` (Sev2) → the ops agent investigates and proposes a rollback | Removes **every** `FAULT_*` variable and rolls `APP_VERSION` back (see [Reset is derived from Azure](#reset-is-derived-from-azure)) in one update; stops load |
| **S07** Latency degradation | Sets `FAULT_LATENCY_MS=2000` on the primary orders-api, waits for the rollout, starts load | `app-lab-orders-latency-eus2` (Sev3) → the ops agent finds the slow revision | Removes every `FAULT_*` variable (`APP_VERSION` untouched); stops load |
| **S08** APIM throttling misconfiguration | PUTs a `rate-limit-by-key` policy (5 calls / 60 s per client IP) on `orders-api` / `getOrder` in the primary APIM, replacing any existing operation policy (the log warns if one was there); starts load | `app-lab-orders-throttled-eus2` (Sev3) → the ops agent finds the policy | Deletes any `getOrder` operation policy (the lab baseline has none), re-reads to confirm it is gone; stops load |
| **S09** Zone resilience review | Nothing is changed. The card shows the review prompt (with **Copy prompt**) to paste into `sre-ops-eus2` | No alert. The agent reviews zone posture and the cost and recreation impact of each fix | Nothing to undo |
| **S10** App registration failure (global identity) | Writes a new version of the `orders-client` secret in Key Vault, tagged `lab-scenario=s10`. Mode **BadRotation** (default): a random wrong value, same expiry as the good version. Mode **Expiring**: the same valid value with `exp` = now + 5 days | BadRotation: `app-lab-client-auth-failures` (Sev2, the client-app probe gets `AADSTS7000215` at the token stage). Expiring: `app-lab-client-secret-expiring` (Sev3, auth keeps working). The ops agent identifies a global identity problem, not a regional one; the DR agent must not fail over | If the newest version carries the S10 tag, reads the newest enabled untagged version and writes it back as a new version (same value, `contentType` and `exp`, no tags) |

**S10 notes.**

- The controller cannot run Terraform or Microsoft Graph. Inject and reset use only the Key Vault data-plane REST API
  (`https://<KEY_VAULT_NAME>.vault.azure.net`, `api-version=7.4`) with a managed-identity token for
  `https://vault.azure.net`. They reproduce `scenarios/s10-app-identity-failure/inject.ps1` and `reset.ps1` exactly. The
  app registration itself is never touched.
- **CredentialRevoked is CLI-only.** It deletes the real client secret from the app registration (Microsoft Graph),
  and its reset re-creates the credential with Terraform. Run
  `scenarios\s10-app-identity-failure\inject.ps1 -Mode CredentialRevoked` and `reset.ps1` from a workstation. The API
  answers `400` if any other mode is posted.
- Secret values are never logged or returned. The card and `GET /api/inregion` show version metadata only: version id,
  created, expires, enabled and the *injected* flag.
- **Verify (S10)** prints the Key Vault versions (newest first, with the *injected* flag) and the latest client-app
  probe rows (`ApiProbe_CL` where `Target == "client-app"`: status, `AuthStage`, `SecretExpiresInDays`, error). It
  passes when the managed-identity probes (`internal` and `internet`) are still green, at least one
  `app-lab-client-*` alert fired, no `dr-lab-*` alert fired, and DNS still points to the primary region.
- **Reset** with nothing tagged is a no-op. If the client-app probe still fails after that (for example after a CLI
  CredentialRevoked run), the log points to `reset.ps1`.
- Client-app probe rows are kept out of every regional view: the runbook tracker, the probe charts and client views
  read `ApiProbe_CL` only for `Target in ("internal", "internet")`, so a client-app failure never looks like a
  regional outage.

- **Load generator.** S06–S08 need consumer traffic. The controller does what `Start-VmLoad` / `Stop-VmLoad` in
  `scenarios/_common/common.ps1` do:
  - It calls the VM **run command** on the on-prem VM.
  - It writes `scenarios/_common/load.sh` to `/opt/lab/load.sh`. The build copies that file into `dist/`.
  - It starts the transient systemd unit `lab-load` for 30 minutes.
  - Reset runs `systemctl stop lab-load`.
  - The controller's own run commands are not counted as the DR runbook's smoke-test step.
  - A run command that ends *Failed* or *Canceled* fails the action, so a load generator that never started is not
    reported as running. The VM accepts one run command at a time; the controller runs only one action at a time.
- **Rollouts are awaited.** Every env change waits for the container app to leave *InProgress* before and after the
  PATCH (up to 3 minutes), so a second change never hits a `409`. It then waits up to 2 more minutes for the new
  revision to be ready, and the log says whether it is. The app's `latestReadyRevisionName` can lag several minutes
  behind a revision that is already serving, so readiness is judged from the latest revision itself: *Provisioned*,
  *Healthy* and *Running* (what `az containerapp revision list` shows). The in-region monitor uses the same rule for
  its *rolling out* flag.
- **Verify (S06–S08)** shows several things:
  - the gateway health line for East US 2 (last 10 minutes: calls, `getOrder` 5xx, p95, 429s) — the same numbers the
    alert rule evaluates;
  - the app env and the latest revision, or the APIM operation policy;
  - the `lab-load` status;
  - which `app-lab-*` alerts are firing (matched on the exact rule name).

  It passes when the expected `app-lab-*` alert has fired, no `dr-lab-*` alert has fired, and DNS still points to the
  primary region.
- **Verify (S09)** is read-only. It prints a zone table for each region and the on-prem VM, then lists the East US 2
  components that would not survive the loss of one zone. The table covers:
  - App Gateway and its public IP. An App Gateway **v2** and a **Standard** public IP are zone-redundant by platform
    default in regions with availability zones (both lab regions have them), unless they are pinned to a single zone.
    So *no zones* or *two or more zones* counts as **yes** (shown as *zone-redundant by platform default* when the
    resource lists no zones), and exactly one zone counts as **no** (*pinned*). See
    [Reliability in Application Gateway v2](https://learn.microsoft.com/azure/reliability/reliability-application-gateway-v2)
    and [Public IP addresses — availability zones](https://learn.microsoft.com/azure/virtual-network/ip-services/public-ip-addresses#availability-zone).
    A v1 gateway or a Basic public IP counts only when it lists two or more zones;
  - the Container Apps environment: **no** unless `zoneRedundant` is `true`;
  - APIM SKU, capacity and zones: the **Developer** tier is always **no** (single unit, no zone support); other tiers
    need two or more zones;
  - the probe VM, which is always **no** (a single VM).

  The same data is available as JSON from `GET /api/zones`.
#### Reset is derived from Azure

The controller keeps **no scenario state**, so a reset works after a controller restart, a new revision, or an inject
made from the CLI. Each reset reads the current state from
Azure and returns it to the lab baseline:

| Card | Baseline | How reset finds it |
|---|---|---|
| S06 | No `FAULT_*` variables; `APP_VERSION` of the last good release | All `FAULT_*` variables are removed. If `APP_VERSION` is `1.4.0` (or unset), the rollback version is the `APP_VERSION` of the **newest primary revision with no `FAULT_*` variable and a version other than `1.4.0`** (revision history, sorted by creation time). Fallbacks: the DR orders-api's version (unless it is the stale S04 version or `1.4.0`), then `1.0.0`. |
| S07 | No `FAULT_*` variables | All `FAULT_*` variables are removed; `APP_VERSION` is left alone. |
| S08 | No operation policy on `getOrder` (the API-level policy applies) | `DELETE` with `If-Match: *`, then a `GET` that must return `404`. |

If the app is already at baseline, reset says so and creates no revision.

#### Parity with the CLI scripts

| | CLI (`scenarios/s0x-*/*.ps1`) | Controller |
|---|---|---|
| Env faults | `az containerapp update --set-env-vars` | One ARM PATCH of `template.containers[].env`, awaited |
| S06/S07 reset | `Reset-AcaFaults`: removes all `FAULT_*` | Same, plus the S06 version rollback above |
| S08 policy | `az rest PUT/DELETE …/operations/getOrder/policies/policy` with `If-Match: *` | Same REST calls, identical policy XML, `DELETE` verified |
| Policy read | `Invoke-AzRest` (falls back to `Invoke-WebRequest`, because `az rest` fails to decode the policy response on Windows) | `fetch` with `Accept: application/json`; the JSON envelope's `properties.value` (format `xml`, re-indented) |
| Load | `Start-VmLoad` / `Stop-VmLoad` (run command, `load.sh`, unit `lab-load`) | Same script and unit; *Failed* run commands surface as errors |
| Verify | Alert + no `dr-lab-*` alert + DNS on primary | Same checks, plus the gateway health line |

The one remaining difference: the CLI records the pre-inject `APP_VERSION` in `.lab-state.json` and restores that
value; the controller derives the same value from the revision history.

**Manual failover / failback** are labelled *MANUAL FALLBACK – the SRE agents are the primary actors*:

- **Failover:** a gated workflow that only moves DNS once DR is proven able to serve authenticated traffic ([below](#manual-failover-readiness-gates)). Front Door is left to its health probes.
- **Failback:** DNS back to the primary IP, DR `minReplicas` to 0, and re-enables `agw-eus2` if it finds it Disabled. Failback refuses to run while East US 2 still has active faults. (Unchanged.)

#### Manual failover readiness gates

Each run shows a live checklist in the action log (`pending`, `running`, `passed`, `failed`, `blocked`, `unknown`,
`timed_out`) and ends with a structured **outcome**. Nothing incomplete is shown as passed.

| Step | Check | Stops (before DNS) when |
|---|---|---|
| 1 Current state | Fresh ARM reads (not the cached snapshot): DNS A record and etag, DR APIM and DR orders-api provisioning state, DR revision | The record is missing, has several IPs or an IP that is neither the primary nor the DR APIM IP. DNS already on DR: no DNS write, DR health is re-verified instead |
| 2 Parity (S04) | DR `APP_VERSION` and container image vs primary. `REGION`, `REGION_ROLE`, `minReplicas` are ignored | Drift, or primary unknown (see below) - unless explicitly accepted |
| 3 Warm | `minReplicas` raised to 1 only if it is 0 (never lowered, no write if already ≥ 1). Waits up to 240 s for a ready replica **on the latest revision** - an older revision that is still running does not count | Timeout or the revision fails to provision |
| 4 Smoke | `/opt/lab/smoke.sh <DR APIM IP>` on the on-prem VM (run command), up to 3 attempts 20 s apart for transient 0/502/503/504 only. Pass needs `RESULT PASS`, `/health` 200, `/health/deep` 200, `/orders-api/orders` 200 with a real Entra token, `x-apim-region` Central US, `x-backend-region` centralus and the expected or accepted `x-app-version`. A run-command `Succeeded` with missing or failed output is a failure | Any check fails, output is missing or malformed, or the controller lacks permission |
| 5 Revalidate | Re-reads DNS (same IP **and** etag), DR revision and version/image, and requires the smoke evidence to be under 180 s old | Anything changed |
| 6 Cutover | `PATCH` of the `api` A record with `If-Match: <etag>`: TTL and metadata preserved, never delete/recreate. A 412 means someone else changed it - the controller stops and does not overwrite | 412 / conflict |
| 7 Verify | Runs a fixed script on the on-prem VM: normal DNS (`getent`), then an authenticated `/orders-api/orders` call by **hostname**. Needs 3 consecutive samples **after the cutover** that resolve to the DR IP and return 200 from Central US / centralus with the expected version. Up to 300 s | - (DNS is already changed: outcome `DEGRADED`) |

**Outcomes** (`outcome` on the action record; `ok` is `true` only for `RECOVERED`):

| Outcome | Meaning | DNS |
|---|---|---|
| `IN_PROGRESS` | Running | - |
| `BLOCKED` | A prerequisite failed. The log says which check, why, whether DR was warmed, and what to do next | **Not changed** |
| `CUTOVER_PENDING_VERIFICATION` | DNS moved, client verification running | Changed |
| `RECOVERED` | Fresh client evidence confirms internal recovery | Changed |
| `DEGRADED` | DNS moved, but the clients could not be verified in time. DR stays warm; DNS is **not** reverted automatically | Changed |
| `FAILED` | An execution error | See `facts.dnsChanged` |

If a run stops after warming DR, DR stays warm (no automatic cleanup that could disturb traffic or another
operator's recovery); reset with S04/failback as appropriate. **Retrying verification is safe:** run Manual failover
again - when DNS already points to DR it skips the DNS write and only re-runs readiness and client verification.

The internet path is reported separately (`facts.internet`) and is never a gate: Front Door may correctly keep
serving through East US 2. Manual failover makes **no** Front Door write.

**Configuration drift (S04).** Drift blocks the failover and the card shows *Last failover blocked: configuration
drift* with an **Accept drift…** button. The normal confirm dialog never counts as acceptance. The acceptance dialog
shows both values and requires typing the exact phrase `accept drift <DR version>` (the SRE Agent convention). The
acceptance is bound to the observed DR and primary version **and** image; the workflow re-reads them and refuses the
acceptance if anything changed (and again before cutover). Who accepted, when and which values are recorded in the
action (`facts.driftAcceptance`). Accepting drift never skips the health, authentication or region checks - the smoke
test then expects the accepted DR version. Prefer cancelling and running S04 Reset.

**Primary region down.** The primary orders-api is read with a 20 s timeout. If ARM does not answer, the expected
version comes from the newest `ApiProbe_CL` row served by East US 2 within the last 60 minutes (age and source are
logged) and the expected image from `EXPECTED_APP_IMAGE` (Terraform `var.app_image`). Without that evidence parity is
`unknown` - never assumed - and the workflow blocks with the same **Accept drift…** path.

| | Controller manual failover | SRE Agent (`regional-failover`) | `scripts/failover.ps1` (break-glass) |
|---|---|---|---|
| Who decides | Operator in the console | Agent proposes, human approves each write | Operator at a shell with Owner/Contributor |
| Drift | Blocks; typed, value-bound acceptance | Blocks; `accept drift <version>` reply | Warns; operator's judgement |
| Smoke before DNS | Mandatory (IP-pinned, authenticated) | Mandatory (same `smoke.sh`) | Mandatory (same `smoke.sh`) |
| Client verification | 3 fresh samples over normal DNS | Probe data in Log Analytics | Manual / `verify` |
| APIM SKU promotion | Never | Proposed separately | `-PromoteApim` |

**Never from the UI:** promoting the DR APIM SKU. The gauge shows the SKU read-only. Use
`scripts/failover.ps1 -PromoteApim` if you need it ([ARCHITECTURE.md](ARCHITECTURE.md)).

Only one action runs at a time. The card streams its log, and `GET /api/actions` keeps the recent history.

| API | Purpose |
|---|---|
| `GET /api/scenarios` | Scenario list. Fields: `id`, `title`, `summary`, `story`, `expected`, `severity`, `group` (`failover` or `in-region`), `owner`, `alert`, `agentAction`, `drStance`, `prompt`, `noFault` |
| `POST /api/scenarios/:id/:verb` | Runs `inject`, `verify` or `reset` (body `{"confirm": true}`) and returns the action record (`202`) |
| `GET /api/actions`, `GET /api/actions/:id` | Action history and one action's log |
| `GET /api/zones` | Read-only zone posture (S09) as JSON. Cached for 60 seconds; `?refresh=1` re-reads |
| `GET /api/inregion` | Read-only in-region monitor as JSON (see below). Cached for 20 seconds |

### In-region monitor

The panel above the S06–S10 cards answers *is the incident visible, has the alert fired, and is the fault still in
place?* without opening the portal. It is read-only and refreshes every 30 seconds (and 15 seconds after any action).

| Block | Content | Source |
|---|---|---|
| **Gateway health** (per region) | Over the last 10 minutes — the window the `app-lab-*` rules use: total orders-api calls, `getOrder` backend-5xx count and % (and backend-5xx % over all operations, which is what `app-lab-orders-5xx` evaluates: `ResponseCode >= 500 and BackendResponseCode >= 500`, so gateway-generated 5xx from an unreachable backend are not counted), p95 `TotalTime` of backend-answered calls (as `app-lab-orders-latency`) and p95 `BackendTime`, HTTP 429 count. Tiles turn amber at 60 % of the alert threshold and red above it, once there are at least 20 calls. | `ApiManagementGatewayLogs` where `ApiId == 'orders-api'`, grouped by APIM instance |
| **Alerts** | Nine rules: the log alerts `app-lab-orders-{5xx,latency,throttled}-{eus2,cus}` and the metric alerts `app-lab-orders-restarts-{eus2,cus}` (`RestartCount` max > 2 over 15 min) and `app-lab-orders-replicas-eus2` (`Replicas` max < 1 over 15 min, primary only — the DR app idles at 0 replicas by design, so that cell reads *not tracked*). Each shows **Fired** (open alert, with age), **Resolved** (fired in the last 24 h and auto-resolved), **Quiet** (no alert in 24 h) or **Rule missing**. Hover for rule name, signal type, severity and monitor state. | `scheduledQueryRules` and `metricAlerts` in `rg-<prefix>-global` + Alerts Management (matched on the alert rule name) |
| **orders-api** (per region) | Latest revision (flagged *rolling out* until it is the latest ready one), `APP_VERSION`, every `FAULT_*` variable; **Replicas** (now / minimum over the last 15 min) and **Restarts** (max `RestartCount` over 15 min), the same window and aggregation the metric alerts use | Container Apps (ARM) + Azure Monitor metrics |
| **getOrder policy** | *none*, *rate-limit-by-key 5 / 60 s (S08 injected)*, or *custom operation policy present* | APIM (ARM) |
| **Global identity** (S10, not per region) | Client-app probe over the last 10 minutes: success % (red at ≥ 50 % failures), last `AuthStage` and HTTP status, last error (truncated), `SecretExpiresInDays` (red at ≤ 14 days); the `app-lab-client-auth-failures` and `app-lab-client-secret-expiring` alerts; the newest Key Vault version of the client secret and whether S10 injected it | `ApiProbe_CL` where `Target == "client-app"`, `scheduledQueryRules` + Alerts Management, Key Vault data plane (metadata only) |

Each S06–S08 card repeats the signals that matter for it (S06: 5xx alert, `getOrder` 5xx %, release and
`FAULT_ERROR_RATE`; S07: latency alert, p95, `FAULT_LATENCY_MS`; S08: throttled alert, 429 count, policy). The S09 card
shows the replicas and restarts alerts with the current replica and restart counts, loads the zone table from
`/api/zones` on demand, and lists the East US 2 components that would not survive a zone loss. The S10 card shows both
`app-lab-client-*` alerts, the client-app success % with the last `AuthStage` and secret expiry, and a table of the
Key Vault versions (newest first, *injected* flag).

Expect a lag: gateway logs reach Log Analytics in 2–5 minutes and the rules evaluate every 5 minutes, so the tiles turn
red a few minutes before the alert shows *Fired*. Each source is read independently; if one fails, the panel shows the
rest and names the failing source (`errors[]` in the JSON).

`GET /api/inregion` returns:

```jsonc
{
  "generatedAt": "…", "windowMinutes": 10, "metricWindowMinutes": 15,
  "thresholds": { "minCalls": 20, "errorPct": 5, "p95Ms": 1000, "throttled": 10, "restarts": 2, "minReplicas": 1 },
  "rules":   [{ "name": "app-lab-orders-5xx-eus2", "kind": "5xx", "region": "primary", "signal": "log", "status": "fired", "firedAt": "…" },
              { "name": "app-lab-orders-restarts-eus2", "kind": "restarts", "region": "primary", "signal": "metric", "status": "quiet" }],
  "gateway": { "primary": { "calls": 340, "getOrder5xxPct": 41.2, "p95Ms": 210, "throttled429": 0 }, "dr": { … } },
  "containers": { "primary": { "replicas": 1, "minReplicas": 1, "restarts": 0 }, "dr": { … } },
  "apps":    { "primary": { "latestRevision": "orders-api--0000005", "appVersion": "1.4.0", "faults": { "FAULT_ERROR_RATE": "0.4" } }, "dr": { … } },
  "operationPolicy": { "operation": "getOrder", "present": false, "injectedThrottle": false },
  "errors": []
}
```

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

The user-assigned identity `id-<prefix>-controller-<suffix>` holds these roles. Its only subscription-scope grant is
the single read action that VM run-command polling needs.

| Role | Scope | Why |
|---|---|---|
| **AcrPull** | Controller ACR | Pull the image |
| **Reader** | `rg-<prefix>-global`, `-primary-eus2`, `-dr-cus`, `-onprem`, `-control-cus` | Read DNS, Front Door, Container Apps (revisions and env), APIM SKU, alerts and alert rules (`scheduledQueryRules`, `metricAlerts`), Container Apps platform metrics (`Replicas`, `RestartCount`), Chaos, activity log |
| **Log Analytics Reader** | Lab Log Analytics workspace | Query `ApiProbe_CL`, `SimulatedServiceHealth_CL`, `ApiManagementGatewayLogs` (in-region monitor) |
| **Monitoring Metrics Publisher** | Lab DCR | S02: write the simulated Service Health record |
| **SRE Agent Standard User** | `sre-dr-cus` only | List threads, fire the S03 HTTP trigger |
| **`<prefix>-scenario-controller-<suffix>`** (custom) | Only the resources the scenarios touch ([below](#custom-role-actions)) | Scenario inject and reset, manual failover and failback |
| **`<prefix>-scenario-controller-compute-ops-read-<suffix>`** (custom, one action) | Subscription | `Microsoft.Compute/locations/operations/read` only. A VM run command is asynchronous; its result is read from `/subscriptions/<id>/providers/Microsoft.Compute/locations/<region>/operations/<id>`, which ARM authorizes at subscription scope, so a resource-scoped role cannot cover it. Without it, the S06–S08 load start and stop fail with `403` after the command was submitted. Read-only: it exposes the status of Compute operations, not resources. |
| **Key Vault Secrets Officer** | The one secret `orders-client-secret` in the lab Key Vault (`<vault id>/secrets/<name>`; `azurerm_role_assignment.controller_kv_client_secret`) | S10: list versions, read the good version, write the injected and restored versions. No access to any other secret, and no Microsoft Graph permission |
| **Orders.Read** (app role, not RBAC) | Orders API app registration | The internet client's authenticated call |

### Custom role actions

The custom role is defined in `rg-<prefix>-global`, can be assigned in the four lab resource groups, and contains
only these actions:

| Area | Actions | Assigned on |
|---|---|---|
| Chaos | `experiments/read`, `start/action`, `cancel/action` | The Chaos experiment |
| Private DNS | `privateDnsZones/read`, `A/read`, `A/write` | The `contoso.internal` zone |
| Front Door | `profiles/read`, `originGroups/read`, `origins/read`, `origins/write` | The Front Door profile |
| Container Apps | `containerApps/read`, `write`, `managedEnvironments/read`, `join/action` | DR orders-api and its environment (S04, manual failover); primary orders-api and its environment (S06, S07 env faults) |
| NSG rules | `networkSecurityGroups/read`, `securityRules/read`, `write`, `delete` | Primary APIM NSG, primary App Gateway NSG |
| Peering | `virtualNetworks/read`, `peer/action`, `virtualNetworkPeerings/read`, `write` | Primary and on-prem VNets |
| APIM operation policy | `service/read`, `apis/read`, `apis/operations/read`, `apis/operations/policies/read`, `write`, `delete` | Primary APIM only (S08) |
| VM run command | `virtualMachines/read`, `runCommand/action` | On-prem VM only (S06–S08 load generator; manual failover's fixed DR smoke test and client verification) |

All of these are defined in `infra/terraform/controller.tf`:

- the actions are in `azurerm_role_definition.controller_actions`;
- the assignments are in `local.controller_action_scopes`, with the keys `primary_app`, `primary_env`, `apim_primary`
  and `onprem_vm` for S06–S08;
- the subscription-scope run-command polling grant is `azurerm_role_definition.controller_compute_ops_read` and
  `azurerm_role_assignment.controller_compute_ops_read`.

The controller cannot read Key Vault and cannot touch the agents' configuration. In APIM it can change only operation
policies on the primary instance: no SKU, no scale, no other APIM settings. Its blast radius equals what the scenario
scripts do. See also [SECURITY.md](SECURITY.md#scenario-controller).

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
| `KEY_VAULT_NAME` / `CLIENT_SECRET_NAME` / `CLIENT_APP_ID` | From Terraform (`orders-client-secret` for the name) | S10: the lab Key Vault, the client secret and the client app registration (written into the secret's `contentType`). Without `KEY_VAULT_NAME` the S10 actions fail and the monitor reports the `key vault versions` source as failing |
| `EXPECTED_APP_IMAGE` | Terraform `var.app_image` | Manual failover: expected orders-api image when the primary region cannot be read. Empty = image parity is reported `unknown` in that case (never assumed) |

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
| In-region monitor tiles are red but the alert still says *Quiet* | Expected for 5–10 minutes: gateway-log ingestion lag plus the 5-minute rule evaluation. |
| In-region monitor shows *no orders-api calls* during S06–S08 | `lab-load` is not running on the on-prem VM: run **Verify** on the card (it prints the unit status), or the VM is stopped. |
| In-region monitor shows *Partial data - failing sources: …* | The named read failed (`gateway logs` = Log Analytics query, `app-lab alerts` = alert rules or Alerts Management, `orders-api primary|dr`, `metrics primary|dr` = Azure Monitor metrics for the container app, `apim operation policy`, `client-app probe` = `ApiProbe_CL` query, `key vault versions` = Key Vault data plane). The other blocks are still current; `GET /api/inregion` shows the error text. |
| S06 reset restores an unexpected `APP_VERSION` | It uses the newest clean revision in the primary app's history; see [Reset is derived from Azure](#reset-is-derived-from-azure). Set the version by hand with `az containerapp update --set-env-vars APP_VERSION=…` if needed. |
| S06–S08 action fails with *Run command … was submitted, but its status cannot be read* | The identity lacks `Microsoft.Compute/locations/operations/read` at subscription scope. Apply `azurerm_role_definition.controller_compute_ops_read` and `azurerm_role_assignment.controller_compute_ops_read` (targeted `terraform apply`). The command itself may still have run: check with **Verify**, or `systemctl is-active lab-load` on the VM. |
| S10 inject or reset fails with `403 Forbidden` from Key Vault | The Key Vault Secrets Officer assignment on the secret is missing or new (RBAC takes a few minutes); check `azurerm_role_assignment.controller_kv_client_secret`. |
| S08 shows *no operation policy* although one is present | APIM policy GETs content-negotiate: without `Accept: application/json` they return bare XML (with a UTF-8 BOM) instead of the ARM JSON envelope, and `format=rawxml` on a GET does the same. The controller sends `Accept: application/json` on every ARM call; a custom client must do the same. |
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
