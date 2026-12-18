# Troubleshooting

Start with `./scripts/validate.ps1` — it prints a PASS/FAIL table covering resource groups, APIM, Container Apps,
DNS, the probe VM, `ApiProbe_CL`, the internet path, alert rules, Chaos and the agents. Most rows below map to one
of its checks.

## Contents

- [Deployment](#deployment)
- [Internal path (on-prem → private DNS → APIM)](#internal-path-on-prem--private-dns--apim)
- [Internet path (Front Door → App Gateway → APIM)](#internet-path-front-door--app-gateway--apim)
- [Probe and telemetry](#probe-and-telemetry)
- [Alerts](#alerts)
- [SRE Agents](#sre-agents)
- [Failover and failback](#failover-and-failback)
- [Scenarios](#scenarios)
- [Scenario Controller](#scenario-controller)
- [Complete reset](#complete-reset)
- [Collecting diagnostics](#collecting-diagnostics)

## Deployment

### Terraform errors

| Error | Cause | Fix |
|---|---|---|
| `Insufficient privileges` from `azuread_application` | Account cannot create app registrations | *Application Developer* role, or deploy with another account |
| `ServiceAlreadyExistsInSoftDeletedState` (APIM) | Redeploy right after destroy | `az apim deletedservice purge --service-name <n> --location <region> --subscription <sub>` |
| `VaultAlreadyExists` / soft-deleted vault | Same | `az keyvault purge -n <kv> --subscription <sub>` (destroy-lab.ps1 does this unless `-SkipPurge`) |
| APIM `ActivationFailed`, `InvalidSubnet` | NSG rules missing / policy denies them | Rules `allow-apim-management` (ApiManagement:3443) and `allow-azure-lb` (6390) must exist on `nsg-apim-*` |
| APIM create exceeds 2 h | Platform delay | Re-run `./scripts/deploy.ps1`; Terraform picks up the existing service |
| `RequestDisallowedByPolicy` | Subscription policy (tags, public IPs, regions) | Check the policy; the lab tags everything `CostControl/SecurityControl=Ignore` |
| `Microsoft.App/agents` not registered / location not available | SRE Agent preview access | `-SkipSreAgents` or choose supported regions |
| Provider registration pending | First use of `Microsoft.Chaos` / `Microsoft.Cdn` | Wait 2–5 minutes, re-run |
| `terraform plan` fails on `azuread_*` resources with Graph `401` / `TokenCreatedWithOutdatedPolicies` | Continuous Access Evaluation (CAE) challenge: the cached Azure CLI token was issued before a policy change and Microsoft Graph rejects it | Run an interactive `az login --tenant <tenant>` again, then re-run. Stopgap for a change that does not touch Entra objects: a targeted plan/apply, e.g. `terraform apply '-target=azurerm_container_app.orders'` (quote the `-target` argument in PowerShell); run a full plan afterwards |

### Deployment finishes but validate fails

Allow 10 minutes after the first deployment: APIM custom-domain binding, App Gateway backend health, cloud-init on
the VM and the first Log Analytics ingestion all lag a few minutes behind `terraform apply`.

## Internal path (on-prem → private DNS → APIM)

### `api.contoso.internal` does not resolve on the VM

```powershell
$o = (Get-Content .lab-state.json | ConvertFrom-Json).tf
az vm run-command invoke -g $o.rg_onprem -n $o.onprem_vm_name --command-id RunShellScript `
  --scripts "resolvectl status | head -30; resolvectl query api.contoso.internal" --subscription $o.subscription_id
```

| Finding | Fix |
|---|---|
| No DNS servers / Azure default 168.63.129.16 only | The on-prem VNet DNS servers must be the two resolver inbound IPs; re-run `terraform apply` and restart the VM |
| `NXDOMAIN` | Zone `contoso.internal` not linked to the regional VNets, or record `api` deleted — check the zone |
| Times out on one resolver | Peering to that region down (expected during S05 for East US 2) — the other resolver answers |

### TLS errors (`curl: (60) SSL certificate problem`)

The probe trusts the lab CA at `/etc/ssl/lab/ca.pem`. If the Key Vault certificate was regenerated, the CA changed:
re-run `terraform apply` (re-renders cloud-init/run-command that refreshes the CA) or copy `terraform output -raw
api_ca_pem` to the VM.

### `401` on the internal path

| Cause | Check |
|---|---|
| Token audience wrong | `/etc/lab/probe.env` `API_AUDIENCE` must equal `terraform output api_audience` |
| VM identity lacks the app role `Orders.Read` | Entra → Enterprise apps → `drlab-orders-api-<s>` → Users and groups |
| Calling without a token | `call-api.ps1 -Anonymous` returns 401 by design |
| Probe rows with `401` only from the VM | IMDS returned no token and `probe.sh` still called the API (no empty-token guard). Check `systemctl status api-probe.timer` and `/opt/lab/probe.sh` on the VM (via run-command); it clears when the managed identity endpoint answers again. Can trip `dr-lab-api-unreachable-internal`; the agents classify 401 as identity, not regional |
| Agent's run-command smoke test fails with `ValidationError` | The SRE agent rejects `--scripts` strings with command substitution, escaped quotes or token handling. Agents must call the pre-installed helper: `--scripts "/opt/lab/smoke.sh <gateway-ip>"`. If `/opt/lab/smoke.sh` is missing, run `terraform apply` (resource `azurerm_virtual_machine_run_command.onprem_smoke` installs it without recreating the VM), then re-run `configure-sre-agent.ps1` so the agents have the current runbooks |

### `Status = 0` in `ApiProbe_CL`

Connection failure: no TCP to APIM (NSG deny in S01/S05, peering cut, APIM down). Check NSG `nsg-drlab-apim-eus2` for
`chaos-deny-apim-clients` (script injection) or `chaos-deny-apim-clientsFakeRule` (Chaos Studio appends `FakeRule`)
and peering state.

### Front Door returns 502 from some locations only during S01

Each Front Door POP probes origins independently. Until a POP has collected enough failed probes it keeps routing to
`agw-eus2` and returns 502 (body: `Microsoft-Azure-Application-Gateway/v2`), while other POPs already serve Central US.
In rehearsal the last POP converged 5–8 min after inject. `./scenarios/s01-apim-region-outage/verify.ps1` prints the
origin each edge POP used in the last 5 min (`FrontDoorAccessLog`), so you can see which POPs are still converging.

## Internet path (Front Door → App Gateway → APIM)

### Front Door returns 502/503/504

| Check | Command |
|---|---|
| Origin health | Portal → Front Door → origin group `og-apim` → *Origin health*, or metric `OriginHealthPercentage` |
| App Gateway backend health | `az network application-gateway show-backend-health -g <rg> -n <agw> --subscription <sub>` |
| AGW NSG | `allow-frontdoor-http`, `GatewayManager` (65200-65535) and `AzureLoadBalancer` rules must exist; `s05-deny-frontdoor` only during S05 |

App Gateway backend unhealthy reasons:

- probe path `/health/deep` must return 200 from APIM — it returns **503 when the regional backend** (`orders-api`
  `/healthz`) does not answer, so check the Container App too;
- the backend hostname must be `api.contoso.internal` and the AGW must trust the lab CA (trusted root certificate);
- the AGW subnet resolves the private zone through the VNet link.

### Front Door answers 403 with healthy origins

The `orders-api` policy rejects requests from the App Gateway subnets whose `X-Azure-FDID` header does not equal this
lab's Front Door profile id (`az afd profile show -g <rg_global> -n <profile> --query frontDoorId -o tsv`). Expected
when calling an App Gateway public IP directly; through Front Door it means the policy's FDID value is stale (re-apply
Terraform after recreating the profile). `/health/` and `/health/deep` are not subject to the check.

### Front Door does not fail over

- Health probes run every **15 s**, sample size 4, 2 successes required → allow 1–2 minutes.
- Both origins must be **enabled**; `agw-cus` priority 2.
- The probe is the deep check, so a dead backend **does** move traffic. If it does not, check that the origin group
  probe path is `/health/deep` (`az afd origin-group show … --query healthProbeSettings`).
- Front Door health-probe results are in Log Analytics (`AzureDiagnostics`, `Category == "FrontDoorHealthProbeLog"`).

### Front Door answers 200 but from the wrong region after reset

- Front Door returns to priority 1 by itself, usually about a minute after `agw-eus2` probes healthy again (a 10-minute
  restore delay is configured, but it did not hold traffic back in rehearsal). Check `/health/deep` through
  `agw-eus2` if it does not.
- If someone pinned internet traffic with `failover.ps1 -ForceFrontDoor`, `agw-eus2` is **disabled** and stays on
  Central US until `failback.ps1` re-enables it (`reset-lab.ps1` includes the failback). Origin enable/disable is a
  configuration change: allow 3–20 minutes for either direction to reach every edge location.
- Check: `az afd origin list -g <rg_global> --profile-name <profile> --origin-group-name og-apim --query "[].{n:name,e:enabledState}" -o table`.

## Probe and telemetry

### No rows in `ApiProbe_CL`

```powershell
az vm run-command invoke -g $o.rg_onprem -n $o.onprem_vm_name --command-id RunShellScript `
  --scripts "systemctl status api-probe.timer --no-pager; journalctl -u api-probe --since -10min --no-pager | tail -40" `
  --subscription $o.subscription_id
```

| Finding | Fix |
|---|---|
| Timer inactive | `systemctl enable --now api-probe.timer` (cloud-init may still be running — `cloud-init status`) |
| `403` from the ingestion endpoint | VM identity lacks *Monitoring Metrics Publisher* on the DCR — wait for propagation, re-apply |
| `404`/`InvalidStream` | DCR immutable id or stream name mismatch in `/etc/lab/probe.env` — re-apply Terraform |
| Rows arrive late | Normal ingestion latency is 1–3 min |

### App Insights has no requests from orders-api

The connection string is set on the Container Apps; check `APPLICATIONINSIGHTS_CONNECTION_STRING` in the env and
that the revision restarted.

## Alerts

### Alerts take long or never fire

| Alert | Requirement |
|---|---|
| `dr-lab-api-unreachable-internal` / `-internet` | ≥ 50 % with no answer from the app (`Status 0` or a gateway 5xx without `x-app-version`) for that Target in a 5-minute bin; evaluates every minute → 2–5 min |
| `dr-lab-service-health-eastus2` | A `SimulatedServiceHealth_CL` row with status Active for eastus2 in the last 15 min |
| `dr-lab-internet-origin-degraded` | `OriginHealthPercentage` < 90 over 5 min |
| `dr-lab-probe-telemetry-missing` | Fires when `ApiProbe_CL` has < 1 row in 10 min (every 5 min). If it fires, fix the probe first (section above) — the API alerts above cannot fire without probe rows |
| `app-lab-orders-5xx-<eus2\|cus>` | ≥ 20 gateway requests **and** ≥ 10 5xx **and** ≥ 5 % 5xx in the last 10 min (`ApiManagementGatewayLogs`); evaluates every 5 min → 5–12 min including log ingestion |
| `app-lab-orders-latency-<eus2\|cus>` | ≥ 20 requests and p95 `TotalTime` > 1000 ms over 10 min |
| `app-lab-orders-throttled-<eus2\|cus>` | ≥ 10 `429` responses over 10 min |

The `app-lab-*` rules (S06–S08) need traffic: the probe alone (~1 call/min) never reaches 20 requests. Check that the
load generator is running — `Show-InRegionStatus` in the scenario output, or on the VM `systemctl status lab-load` —
and re-run the inject without `-NoLoad` if it is not.

### Alert stays Acknowledged after the fix

The SRE Agent incident list (and the portal *Alert status* column) shows *Acknowledged* with agent status
*Completed*, although the fault is gone. This is expected: an alert has two independent fields.

| Field | Values | Who changes it |
|---|---|---|
| Monitor condition | Fired → Resolved | The platform (`autoMitigate = true`). For a stateful log search alert at a 5-min frequency, it resolves after **three consecutive clean evaluations**, which start only once the 10-min window no longer contains bad rows. Expect ≈ 20–30 min after the fix |
| Alert state | New → Acknowledged → Closed | People and tools. The SRE Agent sets *Acknowledged* when it takes the incident. Nothing sets *Closed* automatically, including auto-resolve |

Fix: run the scenario's `reset.ps1` (S06, S07, S08 and S10 close their own `app-lab-*` alerts; `-KeepAlerts` skips
this; the controller's **Reset** does the same; `./scripts/reset-lab.ps1` closes every lab alert at the end), or close
it by hand:

```powershell
# Portal: Monitor > Alerts > select the alert > Change state > Closed
$sub = $o.subscription_id
$id  = az graph query -q "alertsmanagementresources | where type =~ 'microsoft.alertsmanagement/alerts' and name == 'app-lab-orders-throttled-eus2' and properties.essentials.alertState != 'Closed' | project name=tostring(split(id,'/')[-1])" --subscriptions $sub --query "data[0].name" -o tsv
az rest --method post --url "https://management.azure.com/subscriptions/$sub/providers/Microsoft.AlertsManagement/alerts/$id/changestate?api-version=2019-05-05-preview&newState=Closed"
```

Closing does not change the monitor condition. A stateful alert does not fire again until its condition has
resolved, so wait for *Resolved* before re-running the same scenario.

The alert list is eventually consistent: right after a close it can show *Acknowledged* for about a minute. The
alert's *History* tab is authoritative. The controller closes alerts with its own identity, which holds
`Microsoft.AlertsManagement/alerts/read` and `…/changestate/action` on the Log Analytics workspace (log search alerts
are scoped to it) through the `controller_actions` role in `controller.tf`.

### Re-ran a scenario, telemetry shows the fault, but no new alert or incident

The scenario's alert from the previous run is still **Fired** (monitor condition). A stateful rule raises nothing new
until that alert resolves, so the SRE Agent sees no new incident and `verify.ps1` may show only the older alert. The
inject now says so up front:

```text
!!  app-lab-orders-5xx-eus2 is still Fired (raised 9 min ago, state Acknowledged). Azure Monitor will NOT raise a new alert
!!    for this inject until it auto-resolves (~20-30 min after the errors stopped). ...
```

and `verify.ps1` labels that alert **stale** (fired before the current inject) and does not count it as a pass.

Fix: reset, wait until the alert shows *Resolved* (≈ 20–30 min for `app-lab-*`, ≈ 5–10 min for
`dr-lab-api-unreachable-*`), then inject again. See
[scenarios → Re-running a scenario](scenarios/README.md#re-running-a-scenario-alert-re-arm).

### Diagnostic log tables are empty

Diagnostic settings (APIM, App Gateway, Front Door → LAW) take 5–15 min to deliver the first rows. APIM and App
Gateway write resource-specific tables (`ApiManagementGatewayLogs`, `AGWAccessLogs`); Front Door writes to
`AzureDiagnostics`. Container Apps logs come from the environment's workspace binding (`ContainerAppConsoleLogs_CL`,
`ContainerAppSystemLogs_CL`), not from a diagnostic setting. `az monitor diagnostic-settings list --resource <id>`
shows what is configured.

Check fired alerts:

```powershell
az monitor alert-management alert list --subscription $o.subscription_id --query "[?contains(name,'dr-lab-')]" -o table
```

If ingestion is fine but nothing fires, open the alert rule → *Preview* the query; the rule's managed identity needs
*Log Analytics Reader* on the workspace.

## SRE Agents

### 401/403 from the agent data plane (configure script)

- You need **SRE Agent Administrator** on the agent (Terraform assigns it to the deployer; propagation ≤ 5 min).
- Token audience: `Get-SreToken` requests `https://azuresre.ai/.default`; ensure `az login` is in the lab tenant.

### Alert fired but no investigation on the DR agent

1. `sre-dr-cus` → *Incident platform* is **Azure Monitor** (Terraform `incidentManagementConfiguration`).
2. *Incident response plans* contains `dr-lab-regional`, enabled, Sev1/Sev2, title contains `dr-lab-`.
3. The alert rule lives in a managed resource group (`rg-drlab-global`).
4. The incident may have been merged into an open thread — check existing threads.
5. Re-apply: `./scripts/configure-sre-agent.ps1 -Agent dr`.

### `app-lab-*` alert fired but no investigation on the owning agent

Ownership is region-local: `app-lab-orders-*-eus2` and `app-lab-client-*` → ops agent, `app-lab-orders-*-cus` → DR agent.

1. `sre-ops-eus2` → *Incident response plans* contains `app-lab-orders-5xx-eus2`, `-latency-eus2`, `-throttled-eus2`,
   `-restarts-eus2`, `-replicas-eus2` and `app-lab-client`, enabled (each title-contains its own name).
   For a `-cus` alert check `sre-dr-cus` instead: plans `app-lab-orders-{5xx,latency,throttled,restarts}-cus`,
   handled by `app-incident-investigator-cus`.
2. The DR agent's `dr-lab-regional` plan only matches `dr-lab-` titles; the ops agent never sees `-cus` alerts.
3. A second `app-lab-*` alert within the merge window joins the open thread instead of starting a new one.
4. Re-apply: `./scripts/configure-sre-agent.ps1 -Agent ops` (or `-Agent dr` for `-cus`; filters come from
   `sre-agent/incident-filters.json`).

### HTTP trigger missing or failing

- The configure script creates it best effort; if it printed portal steps, follow them
  ([AZURE-SRE-AGENT-SETUP.md](AZURE-SRE-AGENT-SETUP.md#5-http-trigger-p1-major-incident)).
- `simulate-major-incident.ps1` 401/403 → caller needs *SRE Agent Standard User*.
- 404 → trigger id in `.lab-state.json` is stale; pass `-TriggerId` or re-run the configure script.

### A2A calls fail

| Symptom | Fix |
|---|---|
| A2A connection check fails or `RemoteAgent` not added | Enable *Early access to features* on both agents, wait ~5 min for the A2A caller role, re-run `configure-sre-agent.ps1` ([setup 4a](AZURE-SRE-AGENT-SETUP.md#4a-agent-to-agent-a2a-connections-preview)) |
| Ops agent "cannot reach dr-agent" | Outgoing connection endpoint must be `sre_dr_agent_endpoint`; incoming connection on DR must list the ops principal |
| 403 from DR agent | The ops principal lacks *SRE Agent Agent-to-Agent Caller* on `sre-dr-cus` |
| DR thread sits on "Ask ops agent … (Running)" for 10+ min; posting returns 422 "agent is currently busy" | The A2A call hung (seen when the ops agent was busy with another thread). Run `./scripts/ask-agent.ps1 -ThreadId <id> -Cancel -Message 'The A2A call hung - continue without it.'` |
| Ops `app-lab-*` incident thread stops after "List configured remote agents" (S06/S07 rehearsals: A2A `connection_unavailable`) | The investigator prompt now skips A2A when its own probes are green; re-run `configure-sre-agent.ps1 -Agent ops` if the agent still has the old prompt. Recover a stuck thread with `./scripts/ask-agent.ps1 -Agent ops -ThreadId <id> -Cancel -Message 'Do not call remote agents; continue with your own evidence.'` |
| During S05 (narrated run) | Expected: the ops agent stays reachable, so the DR agent may or may not call it. A2A is an extra signal, not a gate |
| During S05 with `-OpsAgentDown`: DR agent reports the A2A call refused | Expected: `inject.ps1 -OpsAgentDown` disabled the DR→ops incoming connection (the call fails in seconds with `access_denied`). `reset.ps1` re-enables it; check with `./scripts/set-a2a-connection.ps1 -Show` |

### Agent read commands fail

| Error in the thread | Cause / fix |
|---|---|
| `Unsupported subcommands: keyvault` | The agent's az tool blocks Key Vault data-plane commands. Read certificate expiry from `az apim show … hostnameConfigurations` (the prompts already do this) |
| `AuthorizationFailed … backendhealth/action` | The custom role `drlab-sre-network-diagnostics-<suffix>` is missing. Re-run `terraform apply` |
| `AuthorizationFailed … virtualMachines/runCommand/action` on the smoke test | The agent UAMI lacks the `drlab-sre-smoke-test-<suffix>` role on `vm-drlab-onprem`. Run `terraform apply`, then `./scripts/enable-sre-remediation.ps1`. Without it the agent skips the smoke test (seen in early S01/S05 runs) |
| `vm run-command invoke` waits for approval | It is a write. In Review-mode chat threads it waits for the portal **Approve** click; Autonomous incident/task threads run it directly |
| Az CLI write stays `Pending` | Waiting for approval in sre.azure.com or Teams. Cannot be approved over REST (`scripts/sre-approvals.ps1` lists them) |

### Agent proposes a fix but execution fails with AuthorizationFailed

Expected without remediation roles. Run `./scripts/enable-sre-remediation.ps1`, or execute the equivalent
`./scripts/failover.ps1` yourself.

### An in-region fault (S06/S07/S08) disappears on its own

The ops agent fixed it without asking: with the opt-in write roles and no **ask** tool access policy, Review mode did
not pause its `az` write. `verify.ps1` shows the agent's write from the activity log. Restore the gate with
`./scripts/configure-sre-agent.ps1` (default `-WriteApproval Ask`) or revoke the roles with
`./scripts/enable-sre-remediation.ps1 -Remove`, then reset and inject again — see
[AZURE-SRE-AGENT-SETUP.md → Approval gate for writes](AZURE-SRE-AGENT-SETUP.md#approval-gate-for-writes).

### `configure-sre-agent.ps1` warns "Tool access policy … 412/428"

`PUT /api/v2/agent/settings/global` needs `If-Match`: `*` only when the document does not exist yet, the current ETag
afterwards. The script reads the ETag first; a 412 means someone changed the policy in the portal in between — re-run.

### Agent cannot resolve or call `api.contoso.internal`

VNet integration of `sre-dr-cus` into `snet-sre-agent` (10.20.5.0/27) is a portal step. Without it the agent uses
Azure APIs, Log Analytics and the VM run-command smoke test instead.

## Failover and failback

| Symptom | Cause / fix |
|---|---|
| Controller manual failover ends `BLOCKED` | DNS was **not** changed. The checklist names the failed check; `facts.nextSteps` says what to do. Typical: S04 drift (Reset S04, or **Accept drift…**), DR replica not ready in 240 s (retry), smoke test failed (check `/opt/lab/smoke.sh` output on the VM, APIM DR health) |
| Manual failover blocked with "DNS record … unexpected" | The `api` A record holds an IP that is neither APIM IP, several IPs, or is missing. The controller never overwrites an unknown value - fix the record (Terraform value or `failback.ps1`) first |
| Manual failover blocked with "changed since validation" / 412 | Another operator, the SRE Agent or a script changed DNS during the run. Nothing was overwritten; re-read the state and decide |
| Manual failover ends `DEGRADED` | DNS **was** changed and DR stays warm, but 3 fresh client samples over normal DNS were not seen in 300 s (DNS cache, probe/run-command busy). Not reverted automatically. Run Manual failover again: with DNS already on DR it only re-verifies |
| "Primary configuration unknown" | East US 2 ARM did not answer within 20 s and no East US 2 probe row from the last 60 min exists. Parity cannot be proven; use **Accept drift…** only if you know DR is correct |
| Smoke test "permission" / 403 | The controller identity lacks `virtualMachines/runCommand/action` on the on-prem VM or the subscription-scope `locations/operations/read` grant - re-apply Terraform |
| On-prem still reaches East US 2 after failover | DNS TTL 30 s + resolver cache — wait 60 s; `resolvectl flush-caches` on the VM |
| DR answers 503 right after failover | DR Container App scaling from 0 — runbook sets min replicas 1 first; wait 60 s |
| DR answers an old `x-app-version` | S04 drift not reset — `./scenarios/s04-dr-config-drift/reset.ps1` |
| `failback.ps1` refuses | Primary not healthy yet; use `-Force` only when you know it is |
| `failover.ps1` / `failback.ps1` fail with `Exception calling "ShouldProcess" … Object reference not set` | No interactive host for the High-impact confirmation prompt (scheduled job, CI, controller). Pass `-Confirm:$false` or `-Force`, which also skips confirmation |
| Re-running `deploy.ps1` after failover | Safe: Terraform ignores the `api` record value and APIM SKU |
| APIM promotion stuck "Updating" | Developer → Premium takes 30–45 min; do not start a second operation |

## Scenarios

### Inject fails with 409 / experiment already running

```powershell
az rest --method post --url "$($o.chaos_experiment_id)/cancel?api-version=2024-01-01"
./scenarios/s01-apim-region-outage/reset.ps1
```

### Chaos experiment fails to start

The experiment's identity needs *Network Contributor* on the primary APIM NSG and the target/capability must be
enabled. Use `./scenarios/s01-apim-region-outage/inject.ps1 -UseScript` (same NSG rule, no Chaos Studio).

### Verify shows the fault still active after reset

- NSG rule propagation: 30–60 s.
- Peering re-enable (S05): 1–2 min.
- Probe/alerts lag 2–5 min; alerts auto-resolve after the condition clears (≈ 20–30 min for the 5-min `app-lab-*` rules). The *Alert status* stays *Acknowledged*; see [Alert stays Acknowledged after the fix](#alert-stays-acknowledged-after-the-fix).
- In-region scenarios (S06–S08): the Container App restarts on a new revision (≈ 1 min); `app-lab-*` alerts
  auto-mitigate one or two 5-minute evaluations after the 10-minute window no longer contains faulty requests.

### S08 reset fails with `412` / `PreconditionFailed` on the APIM policy

Deleting an operation-level APIM policy through ARM requires an `If-Match` header. `reset.ps1` sends `If-Match: *`;
when removing the policy by hand do the same:

```powershell
az rest --method delete --headers "If-Match=*" `
  --url "<apim-id>/apis/orders-api/operations/getOrder/policies/policy?api-version=2022-08-01"
```

A `404` on delete means the policy is already gone — the reset is idempotent.

### `UnicodeEncodeError` / "Unexpected UTF-8 BOM" from `az rest` on APIM policies

On Windows, `az rest` can crash while *printing* an API Management policy response (`'charmap' codec can't encode
character '\ufeff'`) even though the request succeeded. The lab's `Invoke-AzRest` helper detects this and repeats the
(idempotent) call with `Invoke-WebRequest` and an ARM token, so the scenario scripts are unaffected. By hand, use
`Invoke-RestMethod` with `az account get-access-token`, or check the result in the portal.

### `Conflict` / "Run command is already in progress" on the VM

A VM accepts only **one run-command at a time**. The scenario scripts (load generator start/stop, S09 `-Send`,
failover/failback checks, `call-api.ps1`) and the Scenario Controller all use run-command on the probe VM, so they
can collide. `Invoke-VmRunCommand` retries up to 5 times, 20 s apart, on `Conflict` / "in progress"; let it finish
rather than re-running the script. If it still fails, wait for
the other operation (for example a controller action) to complete and retry.

### S10 app registration failure

| Symptom | Cause | Fix |
|---|---|---|
| `client-app` rows in `ApiProbe_CL` have an **empty `AuthStage`** (and `SecretExpiresInDays`), so `app-lab-client-secret-expiring` never fires and the auth-failure alert has no stage | The DCR stream gained these columns in a recent deploy; Azure Monitor can take **up to 30 minutes** to apply a DCR / table schema change and drops unknown columns until then | Wait, then re-check: `ApiProbe_CL \| where Target == "client-app" \| top 5 by TimeGenerated`. Rows written before the change stay empty. `Status` and `Error` are populated meanwhile, so `BadRotation` can still be shown |
| `az ad … : unrecognized arguments: --subscription` | `az ad` commands talk to Microsoft Graph and reject `--subscription` | Drop the flag. The S10 scripts call them through `Invoke-AzAd`, which omits it |
| `CredentialRevoked` inject or reset fails with `Insufficient privileges` / `Authorization_RequestDenied` | Deleting or creating an app credential needs **Microsoft Graph rights on `drlab-orders-client-<s>`** (app owner — the deployer is — or *Application Administrator*); the reset also needs the local Terraform state (targeted `terraform apply`) | Run from the deployer's workstation, signed in as the deployer. The Scenario Controller cannot run this mode (no Graph permission) |
| Client-app probe still fails after reset | The newest Key Vault version is still the injected one, or the Entra credential is missing | `./scenarios/s10-app-identity-failure/verify.ps1` shows both; re-run `reset.ps1` (idempotent). A new Entra secret can take 1–2 min to be accepted |

See [scenario 10](scenarios/10-app-identity-failure.md#how-to-reset).

## Scenario Controller

Start with the anonymous health endpoint and the container log ([CONTROLLER.md](CONTROLLER.md#troubleshooting)):

```powershell
$o = (Get-Content .lab-state.json | ConvertFrom-Json).tf
Invoke-RestMethod "$($o.controller_url)/healthz"        # ok, failingSources[], internetProbe
az containerapp logs show -g $o.controller_rg -n $o.controller_app_name --tail 100 --subscription <subscription-id>
```

| Symptom | Cause | Fix |
|---|---|---|
| `/healthz` shows `law` or `activity` in `failingSources` just after deployment | RBAC propagation (Log Analytics returns 403 for ~3 min) | Wait; it clears without a restart |
| `deploy-controller.ps1` fails at `npm ci` | Node.js 20+ missing | Install Node.js, or deploy with `-SkipController` |
| `az acr build` fails with *TasksOperationsNotAllowed* or *unauthorized* | ACR Tasks not available for the subscription, or not signed in to the lab tenant | `az login --tenant <tenant-id>`; check `az acr task list-runs -r <acr> --subscription <id>` |
| Sign-in loops or `AADSTS50011` (reply URL mismatch) | The redirect URI does not match the app URL | `terraform apply` (the URI is computed from the environment domain) |
| `AADSTS50105` | `controller_allowed_user_object_ids` is set and does not include you | Add your object ID and apply |
| Runbook step **done** without actor | The activity log lags 2–10 min | Wait |
| Internet client card shows *anonymous /health/deep* in Azure | The identity has no `Orders.Read` app role yet | `terraform apply`; the role appears in new tokens within minutes |
| Scenario action fails with `AuthorizationFailed` | Target is outside the custom role's assignments | Check `controller_action_scopes` in `controller.tf` |
| `terraform plan` wants to change the controller image | It should not: the image is in `ignore_changes` | Do not remove the `lifecycle` block; roll out images with `deploy-controller.ps1` |

## Complete reset

```powershell
./scripts/reset-lab.ps1          # all scenario resets + failback + baseline enforcement
./scripts/validate.ps1

# Still wrong? Re-apply over the top (idempotent):
./scripts/deploy.ps1 -AutoApprove

# Last resort:
./scripts/destroy-lab.ps1 -Force
./scripts/deploy.ps1 -AutoApprove
```

## Collecting diagnostics

```powershell
$o = (Get-Content .lab-state.json | ConvertFrom-Json).tf
./scripts/validate.ps1 *> validate.log
az network private-dns record-set a list -g $o.rg_global -z $o.dns_zone_name --subscription $o.subscription_id -o table
az network nsg rule list -g $o.rg_primary --nsg-name $o.apim_primary_nsg --subscription $o.subscription_id -o table
az network vnet peering list -g $o.rg_onprem --vnet-name $o.onprem_vnet_name --subscription $o.subscription_id `
  --query "[].{name:name, state:peeringState, access:allowVirtualNetworkAccess}" -o table
az containerapp show -g $o.rg_dr -n $o.aca_app_name --subscription $o.subscription_id `
  --query "{min:properties.template.scale.minReplicas, env:properties.template.containers[0].env}"
```

KQL for the last hour of probe results:

```kusto
ApiProbe_CL
| where TimeGenerated > ago(1h)
| summarize Total = count(), Ok = countif(Status == 200) by Target, ApimRegion, bin(TimeGenerated, 5m)
| order by TimeGenerated desc
```
