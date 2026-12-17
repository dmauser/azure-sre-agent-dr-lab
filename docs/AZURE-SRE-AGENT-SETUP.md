# Azure SRE Agent: setup for the regional failover lab

`deploy.ps1` creates **two** Azure SRE Agents and onboards them with `scripts/configure-sre-agent.ps1`, including the
agent-to-agent (A2A) connections between them. Only two items are portal-only today (VNet integration and the monthly
agent-unit limit); the configure script prints them with the exact values at the end of its run.

![SRE Agent topology](images/sre-agent-topology.svg)

## Contents

- [The two agents](#the-two-agents)
- [What the deployment creates](#what-the-deployment-creates)
- [Onboarding: what is configured and where](#onboarding-what-is-configured-and-where)
- [1. Open the agents](#1-open-the-agents)
- [2. How an alert becomes an investigation](#2-how-an-alert-becomes-an-investigation)
- [3. Response plan tuning](#3-response-plan-tuning)
- [4. Portal-only steps](#4-portal-only-steps)
- [5. HTTP trigger: P1 major incident](#5-http-trigger-p1-major-incident)
- [6. Scheduled task: daily DR readiness](#6-scheduled-task-daily-dr-readiness)
- [7. Smoke-test the agents](#7-smoke-test-the-agents)
- [8. Enabling remediation (optional)](#8-enabling-remediation-optional)
- [9. Cost guard-rails](#9-cost-guard-rails)
- [Prompts per scenario](#prompts-per-scenario)
- [Troubleshooting](#troubleshooting)

## The two agents

| | `sre-ops-eus2` (ops agent) | `sre-dr-cus` (DR agent) |
|---|---|---|
| Region / RG | East US 2, `rg-drlab-primary-eus2` | **Central US**, `rg-drlab-dr-cus` |
| Role | Day-to-day application operations: 5xx, latency, revisions, config | **DR orchestrator**: regional events, failover/failback, DR readiness |
| Receives work from | Chat; in production ServiceNow application incidents | Azure Monitor `dr-lab-*` alerts, P1 HTTP trigger, optional daily scheduled task, A2A from the ops agent |
| Incident platform | none in the lab (production: ServiceNow) | **Azure Monitor** (`dr-lab-regional` response plan) |
| Subagents | `app-incident-investigator` | `regional-failover`, `dr-readiness`, `dr-status` |
| A2A | **outgoing** → DR agent (asks "is this regional?") | **incoming** from ops agent (`dr-status`, read-only) |
| Survives loss of East US 2 | no | **yes** — this is why the DR orchestrator lives in the DR region |

The split mirrors how a real organisation works: application teams own app incidents, a small DR function owns
regional decisions. The DR agent must keep working when the primary region — including the ops agent itself — is
gone (scenario S05).

<details open>
<summary><b>Diagram: The two agents</b> (click to collapse/expand)</summary>

```mermaid
flowchart LR
    subgraph EUS2["East US 2 (primary)"]
        OPS["sre-ops-eus2<br/>app-incident-investigator"]
    end
    subgraph CUS["Central US (DR)"]
        DR["sre-dr-cus<br/>regional-failover · dr-readiness · dr-status"]
        SNET["snet-sre-agent<br/>10.20.5.0/27"]
    end
    AM["Azure Monitor alerts<br/>dr-lab-*"] -->|incident platform| DR
    ITSM["ServiceNow P1<br/>(simulate-major-incident.ps1)"] -->|HTTP trigger| DR
    SCHED["13:00 UTC daily (opt-in)"] -->|scheduled task| DR
    OPS -->|A2A: is this regional?| DR
    DR -.VNet integration.-> SNET
    CHAT["Engineer (chat)"] --> OPS
    CHAT --> DR
```

</details>

## What the deployment creates

| Item | Value |
|---|---|
| Agents | `Microsoft.App/agents` `sre-ops-eus2` and `sre-dr-cus` |
| Identities | Each agent: system-assigned identity **and** user-assigned `id-sre-ops-eus2` / `id-sre-dr-cus` (used for actions and queries) |
| `actionConfiguration.mode` | `Review` (default, `-SreAgentMode`): the agent proposes and waits for approval |
| `actionConfiguration.accessLevel` | `High`: action calls use the agent's own RBAC (which is read-only until you opt in) |
| `upgradeChannel` | `Stable` |
| Your access | **SRE Agent Administrator** on both agents for the deploying user |

### Agent permissions

Both identities (UAMI and system) of both agents get, on all four resource groups (`rg-drlab-global`,
`rg-drlab-primary-eus2`, `rg-drlab-dr-cus`, `rg-drlab-onprem`):

| Role | Why |
|---|---|
| Reader | Topology: APIM, Container Apps, DNS records, Front Door, App Gateways, NSGs, peerings |
| Monitoring Reader | Alerts, metrics, Front Door/App Gateway health |
| Log Analytics Reader | `ApiProbe_CL`, `SimulatedServiceHealth_CL`, App Insights, APIM gateway logs |
| `drlab-sre-network-diagnostics-<suffix>` (custom, primary + DR RGs only) | `az network application-gateway show-backend-health`. Live backend health is a POST action (`applicationGateways/backendhealth/action`) that no built-in reader role includes. It only runs probes and changes nothing. Terraform `azurerm_role_definition.sre_network_diagnostics` |
| Key Vault Reader (lab Key Vault only) | S10: secret **metadata** of `orders-client-secret` — versions, created, expiry, tags — to investigate client-app auth failures. Never secret values. Terraform `azurerm_role_assignment.sre_kv_reader` |

The agents have **no Microsoft Graph permission**, so they cannot list Entra app credentials or their end dates; in S10
they infer from the `AADSTS` code and the Key Vault history (see
[scenario 10 → Production guidance](scenarios/10-app-identity-failure.md#production-guidance) for `Application.Read.All`).

**No write role is granted by default.** `scripts/enable-sre-remediation.ps1` adds least-privilege write roles
([section 8](#8-enabling-remediation-optional)).

Check:

```powershell
$o = (Get-Content .lab-state.json | ConvertFrom-Json).tf
az role assignment list --assignee $o.sre_dr_principal_id --all --subscription $o.subscription_id `
  --query "[].{role:roleDefinitionName, scope:scope}" -o table
```

## Onboarding: what is configured and where

| Layer | Item | Ops agent | DR agent | Applied by |
|---|---|---|---|---|
| Control plane | Managed resources | 4 RGs | 4 RGs | `infra/terraform/sre-agents.tf` |
| Control plane | Incident platform | — | **Azure Monitor** | Terraform |
| Control plane | Connectors | `lab-log-analytics`, `lab-app-insights` | same | Terraform |
| Data plane | Common prompts | `dr-lab-context`, `safety-rules` | same | `configure-sre-agent.ps1` from `sre-agent/common-prompts/` |
| Data plane | Skills | `api-probe-analysis` | `apim-regional-failover`, `api-probe-analysis`, `frontdoor-origin-health` | `sre-agent/skills/` |
| Data plane | Subagents | `app-incident-investigator` | `regional-failover`, `dr-readiness`, `dr-status` | `sre-agent/subagents/` |
| Data plane | Knowledge | `architecture-overview.md` | `dr-runbook.md`, `architecture-overview.md` | `sre-agent/knowledge/` |
| Data plane | Response plans | none (default deleted) | `dr-lab-regional`: title contains `dr-lab-`, Sev1/Sev2 → `regional-failover`, Review, 1 automated attempt (default deleted) | `sre-agent/incident-filters.json` |
| Data plane | Scheduled task (opt-in, `-EnableReadinessSchedule`) | — | `dr-readiness-daily`, `0 13 * * *` → `dr-readiness` | `sre-agent/scheduled-tasks/` |
| Data plane | HTTP trigger | — | `major-incident-p1` → `regional-failover` (best effort) | `sre-agent/http-triggers/` |
| Data plane | A2A connections | outgoing `dr-agent` → DR; incoming ← DR UAMI → `app-incident-investigator` | outgoing `ops-agent` → ops; incoming ← ops UAMI → `dr-status` | `configure-sre-agent.ps1` via `/api/v2/a2a/*` ([section 4a](#4a-agent-to-agent-a2a-connections-preview)) |
| Azure RBAC | A2A caller role | *SRE Agent Agent-to-Agent Caller* for the DR UAMI | same for the ops UAMI | Terraform `azurerm_role_assignment.sre_a2a_caller` |
| Portal | VNet integration | — | `snet-sre-agent` in `vnet-drlab-cus` | manual |
| Portal | Monthly AAU limit | set | set | manual |

All markdown uses `{{terraform_output}}` placeholders (for example `{{apim_dr_name}}`, `{{dns_zone_name}}`) which the
configure script replaces with the values from `outputs.tf`. Edit the markdown and re-run:

```powershell
./scripts/configure-sre-agent.ps1                       # both agents, incl. A2A connections + RemoteAgent tool
./scripts/configure-sre-agent.ps1 -Agent dr             # DR agent only (keeps existing A2A connections)
./scripts/configure-sre-agent.ps1 -ForceKnowledge       # re-upload knowledge files
./scripts/configure-sre-agent.ps1 -SkipA2A              # do not touch the A2A connections
./scripts/configure-sre-agent.ps1 -ResponsePlanMode Autonomous
```

## 1. Open the agents

1. Go to <https://sre.azure.com> (or the portal: **Azure SRE Agent**).
2. Open `sre-dr-cus` → **Builder** → check subagents, skills, knowledge, scheduled tasks, incident response plans.
3. Open `sre-ops-eus2` → **Builder** → check `app-incident-investigator`.

## 2. How an alert becomes an investigation

<details open>
<summary><b>Sequence diagram: 2. How an alert becomes an investigation</b> (click to collapse/expand)</summary>

```mermaid
sequenceDiagram
    autonumber
    participant VM as On-prem probe VM
    participant LAW as Log Analytics
    participant AM as Azure Monitor
    participant DR as sre-dr-cus
    participant SA as regional-failover
    participant ENG as Engineer
    VM->>LAW: ApiProbe_CL rows every 30 s
    AM->>LAW: dr-lab-api-unreachable-internal (every 1 min, 5 min window)
    AM-->>DR: Sev1 alert fired (incident platform)
    DR->>DR: response plan dr-lab-regional matches "dr-lab-" Sev1
    DR->>SA: start investigation
    SA->>LAW: probe KQL + SimulatedServiceHealth_CL
    SA->>SA: ≥2 signals confirm primary impact?
    SA-->>ENG: proposed failover plan (Review mode)
    ENG->>SA: approve
    SA->>SA: DNS swap + DR scale-up (+ optional APIM promotion)
    SA->>LAW: verify probe now 200 from Central US
    SA-->>ENG: incident report
```

</details>

Alert rules (all in `rg-drlab-global`):

| Alert | Sev | Signal | Typical scenario |
|---|---|---|---|
| `dr-lab-api-unreachable-internal` | 1 | `ApiProbe_CL` Target=internal: ≥ 50 % with no answer from the app (`Status 0` or a gateway 5xx without `x-app-version`) in a 5-min bin | S01, S05 |
| `dr-lab-api-unreachable-internet` | 2 | `ApiProbe_CL` Target=internet: ≥ 50 % with no answer from the app | S05 (should self-heal via Front Door) |
| `dr-lab-service-health-eastus2` | 1 | `SimulatedServiceHealth_CL` active incident for eastus2 | S02, S05 |
| `dr-lab-internet-origin-degraded` | 2 | Front Door `OriginHealthPercentage` < 90 % (deep probe `/health/deep`: gateway **and** backend) | S01, S05 |
| `dr-lab-probe-telemetry-missing` | 2 | `ApiProbe_CL` count < 1 in 10 min (every 5 min) — the probe is silent; the agent checks the VM and diagnostic logs, never fails over on it alone | probe VM stopped |
| `dr-lab-real-service-health` | — | Real Service Health activity log alert (informational) | real events |

Besides the probe, the agents can query platform logs that diagnostic settings send to the same workspace: APIM
gateway logs (`ApiManagementGatewayLogs`), App Gateway access/performance logs (`AGWAccessLogs`, `AGWPerformanceLogs`),
Front Door access/health-probe logs (`AzureDiagnostics`) and Container Apps console/system logs (via the environment's
workspace binding).

## 3. Response plan tuning

`sre-agent/incident-filters.json` defines the plan:

```json
{ "name": "dr-lab-regional", "titleContains": "dr-lab-", "priorities": ["Sev1","Sev2"],
  "handlingAgent": "regional-failover", "agentMode": "Review", "maxAutomatedInvestigationAttempts": 1,
  "mergeEnabled": true, "mergeWindowHours": 1 }
```

- Keep **one** automated attempt per incident: regional alerts fire in bursts and every investigation consumes AAU.
- **Alert reinvestigation cooldown** (`mergeEnabled` / `mergeWindowHours`, portal: *Incident response plan →
  Alert reinvestigation cooldown*): alerts matching the plan within the window of an investigation's **start** are
  merged into it instead of starting a new one. This applies to re-fires of the **same alert rule** only:
  different `dr-lab-*` rules (for example Service Health and internal-unreachable in S05) each open their own thread.
  The `regional-failover` subagent prevents duplicate actions itself (Step 0: one owner elected from live alert state;
  the other threads correlate read-only). The portal default is **3 h**, which silently swallows a scenario
  re-run (the alert fires, no new investigation starts). The lab sets **1 h**: wait at least an hour after the
  previous investigation started before re-running a scenario, or temporarily set `"mergeEnabled": false` and
  re-run `configure-sre-agent.ps1 -Agent dr`.
- Keep **Review**: a failover changes production routing; a human approves.
- The default "all incidents" plan is deleted on both agents so nothing else triggers an investigation.
- The ops agent has no incident plan in the lab. In production, wire it to ServiceNow application incidents.

## 4. Portal-only steps

The configure script prints these with real values. Get the principal ids any time:

```powershell
cd infra/terraform
terraform output sre_ops_principal_id sre_ops_system_principal_id sre_dr_principal_id sre_dr_system_principal_id
terraform output sre_ops_agent_endpoint sre_dr_agent_endpoint
```

### 4a. Agent-to-agent (A2A) connections (preview)

A2A lets `app-incident-investigator` on the ops agent ask the DR agent's `dr-status` subagent "is there a regional
event right now?" before treating a failure as an application bug, and lets `regional-failover` on the DR agent ask
the ops agent for primary-side evidence. If that call is refused or times out (S05 `-OpsAgentDown`), the DR agent
records it as an extra regional-loss signal and continues alone.

**This is automated** (no portal clicks). `configure-sre-agent.ps1` (with `-Agent both`, the default) calls the same
data-plane API the portal's *Agent to Agent* page uses:

| Step | Call | Lab values |
|---|---|---|
| Caller role | Terraform `azurerm_role_assignment.sre_a2a_caller` | each agent's **user-assigned** identity gets *SRE Agent Agent-to-Agent Caller* (`40c75cfd-…`) on the other agent |
| Approve caller (receiver) | `PUT {receiver}/api/v2/a2a/incoming-connections/{tenantId}_{objectId}` with `If-None-Match: *` (create) or `If-Match: <etag>` (update); body `{caller:{tenantId,objectId}, handler, callerDisplayName, enabled}` | `sre-dr-cus` ← `id-sre-ops-eus2`, handler **`dr-status`**; `sre-ops-eus2` ← `id-sre-dr-cus`, handler **`app-incident-investigator`** |
| Add remote agent (caller) | `POST {caller}/api/v2/a2a/outgoing-connections` (or `PUT …/{id}` with `If-Match`); body `{name, description, agentCardUrl, enabled, authentication:{kind:"managedIdentity", identity:{type:"mi_res_id", value:<UAMI resource id>}}}` | `dr-agent` on ops, `ops-agent` on DR; Agent Card URL = `{receiver endpoint}/.well-known/agent-card.json` |
| Connection check | `POST {caller}/api/v2/a2a/outgoing-connections/{id}/test` with `If-Match` | passes when `discovery.agentCard` is returned (retried 6 × 30 s for RBAC propagation) |
| Tool | subagent update | `RemoteAgent` added to `app-incident-investigator` / `regional-failover` once the check passed |

Other read endpoints: `GET /api/v2/a2a/handlers` (valid handler names), `GET /api/v2/a2a/conversations?direction=`.
The result is stored in `.lab-state.json` → `a2a`. Token audience is `https://azuresre.ai`; the deployer needs
*SRE Agent Administrator* on both agents (Terraform grants it).

> The `/api/v2/a2a/*` API is the preview portal's backend, not a documented public contract. If it changes, the
> script warns and you can do the same in the portal: both agents → *Settings* → **Early access to features** →
> *Agent to Agent* → **Incoming Connections** (caller principal id `terraform output -raw sre_ops_principal_id` /
> `sre_dr_principal_id`, handler as above) and **Outgoing Connections** (Agent Card URL, *Connect as* the UAMI,
> **Save & check**).

Verify:

1. `sre-ops-eus2` → *Agent Canvas* → *Test playground* → `dr-agent`: *"Is there a regional event affecting
   East US 2?"*, or in a normal chat: *"Ask dr-agent which region serves the Orders API."*
2. Both sides list the exchange under *Agent to Agent* → *Conversations* (Incoming / Outgoing).

Toggle a link without touching the rest of the configuration (S05 uses this to simulate a lost ops agent):

```powershell
./scripts/set-a2a-connection.ps1 -Show                              # state of both links
./scripts/set-a2a-connection.ps1 -Link drToOps -State Disabled      # DR -> ops calls are refused
./scripts/set-a2a-connection.ps1 -Link drToOps -State Enabled       # restore (S05 reset.ps1 does this)
```

The script flips `enabled` on the **receiver's** incoming connection (`PUT …/incoming-connections/{id}` with
`If-Match`), so the caller's outgoing connection and the subagent tool stay in place.

> Keep the incoming exposure to `dr-status`. Never expose `regional-failover` over A2A: a failover must be
> approved by a human in the DR agent's own thread. Incoming A2A work always runs Autonomous and Azure read-only.

### 4b. VNet integration of the DR agent

The DR agent gets a private path to the lab network so it can run checks against `api.contoso.internal` and the
internal Container Apps from inside Azure (useful when the control plane of East US 2 is degraded).

1. `sre-dr-cus` → *Settings* → *Networking* → **Virtual network integration** → *Enable*.
2. VNet `vnet-drlab-cus`, subnet **`snet-sre-agent` (10.20.5.0/27)** — already created and delegated by Terraform.
3. Save; the agent restarts (1–3 minutes).

The subnet is linked to the private DNS zone through the VNet link of `vnet-drlab-cus`, so `api.contoso.internal`
resolves from the agent.

### 4c. Monthly agent-unit limit

Each agent → *Settings* → *Billing* / *Usage* → **Monthly AAU limit** (active flow). Suggested for a lab: the
minimum, **500 AAU** per agent (US$50). The limit does not cap the always-on charge (4 AAU/agent-hour). See [COST.md](COST.md#azure-sre-agent).

### 4d. Teams notifications and approvals (optional)

`sre-dr-cus` → *Settings* → *Connectors* → **Microsoft Teams** → choose a channel. Approval requests for Review
mode actions then appear in Teams, so the person on call can approve a failover from a phone.

## 5. HTTP trigger: P1 major incident

Models an ITSM rule (e.g. ServiceNow "major incident declared") that hands a P1 to the DR agent.

| Item | Value |
|---|---|
| Agent | `sre-dr-cus` |
| Name | `major-incident-p1` |
| Subagent | `regional-failover`, Review |
| Prompt source | `sre-agent/http-triggers/major-incident-p1.md` |
| Payload fields | `{payload.incidentNumber}`, `{payload.priority}`, `{payload.shortDescription}`, `{payload.affectedService}`, `{payload.region}` |
| Caller role | **SRE Agent Standard User** (or higher) on the agent |
| Id saved to | `.lab-state.json` → `sreAgents.httpTrigger` |

The configure script creates it best effort (the data-plane schema is not yet documented). If it reports a failure,
create it in the portal: `sre-dr-cus` → *Builder* → *HTTP triggers* → *New* → name `major-incident-p1`, agent
`regional-failover`, mode Review, paste the body of the markdown file as the prompt. Then:

```powershell
./scripts/simulate-major-incident.ps1                     # posts a P1 payload
./scenarios/s03-major-incident-p1/inject.ps1              # same, as scenario S03
```

Production wiring: a ServiceNow business rule or Flow Designer action calls the trigger URL with an Entra token
(client credentials) for an app registration that holds *SRE Agent Standard User* on the agent.

## 6. Scheduled task: daily DR readiness

**Opt-in.** To keep the active-flow cost down (~5–15 AAU per run, ~$15–45/month daily), the task is not created by
default and `configure-sre-agent.ps1` deletes it if present. Enable it with
`./scripts/configure-sre-agent.ps1 -Agent dr -EnableReadinessSchedule`. The `dr-readiness` subagent is always deployed.

| Item | Value |
|---|---|
| Agent | `sre-dr-cus` |
| Task | `dr-readiness-daily` → subagent `dr-readiness` |
| Schedule | `0 13 * * *` (13:00 UTC) |
| Checks | DR APIM health, ACA config parity (`APP_VERSION`), APIM hostname certificate expiry (from `az apim show`; the agent's CLI tool blocks `az keyvault`), App Gateway backend health, DNS TTL, Front Door origin state, both resolvers, DR min replicas, recent probe success through `api-cus` |
| Result | READY / DEGRADED / NOT READY with a table of findings and the fix commands |

Run it on demand in chat (*"Run the DR readiness check now."*) or, when the task is enabled, *Builder* →
*Scheduled tasks* → `dr-readiness-daily` → **Run now**. From a terminal:

```powershell
./scripts/ask-agent.ps1 -Message 'Run the /agent dr-readiness check now and give a GO/NO-GO verdict for failover.'
```

Scenario S04 (config drift) is caught by this check (on demand, or by the task when enabled).

### Driving the agents from a terminal

| Script | What it does |
|---|---|
| `scripts/ask-agent.ps1 -Agent dr\|ops -Message '...'` | Starts a thread (`POST /api/v1/threads`) and streams each az call and the final answer. Add `-ThreadId` to continue an existing thread. Add `-Cancel` to stop a stuck turn first (`POST /api/v1/threads/{id}/cancel`), e.g. a hung A2A call. |
| `scripts/sre-approvals.ps1 [-ThreadId] [-Watch]` | Lists what an incident thread is waiting for. **Az CLI writes cannot be approved over REST.** They show `azCliExecution.status = Pending` with no approval object, and every approve route returns 405. Approve them in [sre.azure.com](https://sre.azure.com) or Teams. For an unattended rehearsal, run `failover.ps1` / `failback.ps1` instead. |

## 7. Smoke-test the agents

DR agent chat:

```text
Using the lab context, list both APIM instances, their private IPs and which one api.contoso.internal points to.
Query ApiProbe_CL for the last 30 minutes: success rate per Target and per region header.
Is the DR region ready to take traffic right now? Use the dr-readiness checks.
```

Ops agent chat:

```text
Show the orders-api Container App revisions in East US 2 and their APP_VERSION.
What is the p95 latency of the Orders API in the last hour?
```

## 8. Enabling remediation (optional)

```powershell
./scripts/enable-sre-remediation.ps1          # grant
./scripts/enable-sre-remediation.ps1 -Remove  # revoke
```

| Role | Scope | ops | DR |
|---|---|---|---|
| Private DNS Zone Contributor | `contoso.internal` | ✓ | ✓ |
| API Management Service Contributor | DR APIM | ✓ | ✓ |
| Contributor | DR Container App | ✓ | ✓ |
| Contributor | primary Container App | ✓ | |
| `drlab-sre-smoke-test-*` (custom: VM read + `runCommand/action`) | `vm-drlab-onprem` | ✓ | ✓ |

The custom smoke-test role (Terraform `azurerm_role_definition.sre_smoke_test`) lets the agents run the runbook's
pre-cutover check, `az vm run-command invoke … --scripts "/opt/lab/smoke.sh <ip>"`, from the on-prem VM. Without it
the call fails with `AuthorizationFailed` and the agent cannot satisfy the "smoke-test before cutover" safety rule.

No network write access (peerings, NSGs) is ever granted: the agents must not "fix" an injected fault by
undoing it — they fail over around it, just as they would with a real regional outage. Neither agent gets Front Door
write access either: Front Door fails over and fails back on its own health probes, and the DR agent only reads origin
health. A runbook origin toggle was removed after a rehearsal showed it took about 12 minutes to propagate and caused a
flap (see [ARCHITECTURE.md](ARCHITECTURE.md#failover-and-failback)).

### Approval gate for writes

Review mode on the response plans is **not enough** on its own: in a live S06 run the ops subagent executed
`az containerapp revision copy` with no approval request while the thread was in Review mode. The real gate is a
[tool access policy](https://sre.azure.com/docs/concepts/tool-access-policies). `configure-sre-agent.ps1` writes a
global **ask** rule for `RunAzCliWriteCommands` and `RunKubectlWriteCommand` on both agents (merged into any existing
allow/ask/deny entries):

```powershell
./scripts/configure-sre-agent.ps1                     # default -WriteApproval Ask
./scripts/configure-sre-agent.ps1 -WriteApproval Off  # remove the ask rule (unattended fixes - not recommended)
```

Policies are evaluated deny → allow → ask. In **Review** mode an ask rule turns the write into an approval object
with an on-behalf-of ARM scope. Only the **Approve** button in sre.azure.com (or Teams) grants it: "approve" typed in
the chat does not, and `POST /api/v1/approvals/{id}/approve` returns 405 (tested 2026-12-16). In **Autonomous** mode
no approval is raised. The lab's investigator prompts still propose the change and wait for "approve" in the thread,
and the agent then runs it with its own identity. To rehearse that, see
[S06 — Let the agent remediate](scenarios/06-bad-release.md#let-the-agent-remediate-no-portal-click):

```powershell
./scripts/configure-sre-agent.ps1 -Agent ops -SkipA2A -ResponsePlanMode Autonomous -ReinvestigationCooldownHours 0
./scripts/configure-sre-agent.ps1 -Agent ops -SkipA2A   # restore: Review, cooldown 1 h
```

Under the hood: `GET`/`PUT {agentEndpoint}/api/v2/agent/settings/global` with
`{"permissions":{"allow":[],"ask":[],"deny":[]}}` and an `If-Match` header (the current ETag, or `*` on first
create). The S06/S07/S08 `inject.ps1` scripts check the gate, and warn when it is off or the plan is Autonomous.
Their `verify.ps1` lists every write the agents made since the inject.

### Agent-executed remediation rehearsals

On 2026-12-16 every scenario was re-run with the agent performing the fix itself (plans Autonomous, cooldown 0).
Two helper scripts drive these runs:

```powershell
# Follow the incident thread, reply "approve" when the agent pauses, print every az command it runs
./scripts/watch-agent-thread.ps1 -Agent dr -TitleMatch 'dr-lab' -After (Get-Date).AddMinutes(-5) -AutoApprove -MaxApprovals 6

# No alert to open a thread (S04 drift)? Run a pre-approved prompt as a one-off Autonomous scheduled task
./scripts/run-agent-task.ps1 -Agent dr -Name s04-drift-resync -Prompt (Get-Content ./scenarios/s04-dr-config-drift/agent-fix.md -Raw)
```

| Scenario | Who fixed it | Notes |
|---|---|---|
| S01 / S05 | `sre-dr-cus`, unattended | Warm DR, DNS swap, verify. Failback ran after a chat approval. Front Door is never toggled (see [ARCHITECTURE.md](ARCHITECTURE.md#failover-and-failback)). |
| S02 / S03 / S09 | none (advisory) | Read-only by design: no-go or report, 0 writes. |
| S04 | `sre-dr-cus` via scheduled task | A chat thread runs in Review mode, so its write waits for the portal **Approve** click. |
| S06 / S07 / S08 | `sre-ops-eus2` after a chat "approve" | S08 needs APIM Service Contributor on the primary APIM. The fix lands as a `<base/>`-only policy because `az rest` PUT/DELETE is refused. |
| S10 | human (`reset.ps1`) | Diagnosis only: the write tool refuses every `az keyvault` command and `az rest` PUT, so no RBAC role can enable the rollback. |

The agent's **write tool** limits found in these runs:
- It refuses `az rest` PUT and DELETE, and all `az keyvault` commands.
- `az vm run-command` failed in the first S01/S05 runs with `AuthorizationFailed`. That was a missing RBAC role, not a
  tool limit: the smoke-test role above fixes it (re-run `enable-sre-remediation.ps1` on older deployments).
- A chat thread's mode cannot be changed through the API (PATCH returns 405).

Afterwards restore Review mode with `./scripts/configure-sre-agent.ps1 -Agent both -SkipA2A`.

## 9. Cost guard-rails

- Two agents' **always-on** flow = 2 × 4 AAU/agent-hour × US$0.10 = **US$584/month**, billed from creation until the
  agent is **deleted** (stopping does not stop it). Deploy with `-SkipSreAgents` or destroy the lab when idle.
- One automated investigation per incident; no recurring schedule by default (the daily readiness task is opt-in).
- Typical active flow: incident investigation ≈ 12–35 AAU; investigation + remediation ≈ 30–87 AAU.
- Whole lab ≈ US$1,672/month 24×7, ≈ US$39 per demo day — [COST.md](COST.md).

## Prompts per scenario

| Scenario | Where | Prompt |
|---|---|---|
| S01 APIM region outage | DR agent (incident thread) | *"Confirm whether East US 2 APIM is down for on-prem clients, compare with Front Door, and propose the internal failover."* |
| S02 Service Health advisory | DR agent | *"There is a Service Health incident for East US 2. Are our APIs impacted yet? Prepare DR but do not fail over unless impact is confirmed."* |
| S03 Major incident P1 | DR agent (trigger thread) | *"Correlate this P1 with probe data and Service Health; is a regional failover warranted?"* |
| S04 DR config drift | DR agent | *"Run the DR readiness check and explain any drift between primary and DR."* |
| S05 Full region failure | DR agent | *"East US 2 appears completely unavailable. Ask the ops agent for primary-side evidence (treat a refused or timed-out call as another regional signal), then orchestrate the failover end to end and report status."* |
| Any | Ops agent | *"Orders API returns errors from on-prem. Is this an application problem or a regional event? Ask the DR agent."* |

## Troubleshooting

| Symptom | Fix |
|---|---|
| Configure script 403 on the agent endpoint | SRE Agent Administrator propagation — wait 5 min and re-run |
| Alert fires but no investigation | Check the DR agent's incident platform is *Azure Monitor* and the `dr-lab-regional` plan exists; the alert must be in a managed RG. On a scenario **re-run**, the alert reinvestigation cooldown (1 h in the lab, 3 h portal default) merges it into the previous investigation (section 3) |
| Investigation started by the ops agent | Should not happen — its plans are deleted; re-run `configure-sre-agent.ps1 -Agent ops` |
| A2A check fails / `RemoteAgent` not added | Enable *Early access to features* on both agents, wait for the caller-role RBAC (~5 min), re-run the configure script (section 4a) |
| HTTP trigger 401/403 | Caller needs *SRE Agent Standard User*; token audience must be the agent endpoint |
| Agent cannot resolve `api.contoso.internal` | VNet integration not enabled (section 4b) — the agent can still use Azure APIs and Log Analytics |
| Agent proposes a fix but it fails | Remediation roles not granted (section 8) — expected in a read-only lab |

More in [TROUBLESHOOTING.md](TROUBLESHOOTING.md#sre-agents).
