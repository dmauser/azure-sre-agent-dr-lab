# Scenario 01 — APIM region outage (East US 2)

| | |
|---|---|
| **ID** | 01 |
| **Category** | Availability |
| **Severity** | Sev1 |
| **Fault** | Chaos Studio NSG fault: deny rule `chaos-deny-apim-clients` (priority 100) on `nsg-drlab-apim-eus2`, sources 10.0.0.0/16 (on-prem) + 10.10.6.0/24 (primary App Gateway subnet) |
| **Alert rules** | `dr-lab-api-unreachable-internal` (Sev1), `dr-lab-internet-origin-degraded` (Sev2); `dr-lab-api-unreachable-internet` (Sev2) only if the internet blip lasts a full 5-min bin |
| **Time to symptom** | Immediate (internal); 30–90 s until Front Door moves the internet path |
| **Time to alert** | 2–5 min |
| **Handled by** | `sre-dr-cus` → subagent `regional-failover` (response plan `dr-lab-regional`) |
| **Dedupe** | Several `dr-lab-*` rules fire; `regional-failover` Step 0 elects one owner thread (`dr-lab-api-unreachable-internal`), the others correlate. No in-region alert fires: no traffic reaches the East US 2 gateway and `app-lab-orders-5xx-*` count only backend-returned errors. The ops agent stays out (platform signal `chaos-*` deny) |
| **Scripts** | [`scenarios/s01-apim-region-outage/`](../../scenarios/s01-apim-region-outage/) |

---

## The story

The East US 2 API gateway stops answering. Nothing is deleted and the APIM resource still reports `Succeeded` — the
gateway is simply unreachable from its clients, as in a zonal/regional networking incident.

Internet customers barely notice: Front Door's deep health probe fails on `agw-eus2` and traffic moves to Central US
by itself. On-premises clients, however, resolve `api.contoso.internal` through private DNS — and that record still
points at East US 2. **The internet path heals itself; the internal path does not.** Someone has to decide to fail over
and swap DNS. That someone is the DR agent, with a human approving.

---

## Architecture involved

<details open>
<summary><b>Diagram: Architecture involved</b> (click to collapse/expand)</summary>

```mermaid
flowchart LR
  CH[Chaos Studio experiment<br/>NSG fault, 30 min] -->|deny 10.0.0.0/16, 10.10.6.0/24| NSG[nsg-drlab-apim-eus2]
  NSG -.blocks.-> APIM1[APIM East US 2<br/>10.10.1.x]
  VM[Probe VM on-prem] -->|api.contoso.internal → 10.10.1.x| APIM1
  AFD[Front Door] -->|/health/deep fails| AGW1[agw-eus2] -->|blocked| APIM1
  AFD ==>|automatic| AGW2[agw-cus] --> APIM2[APIM Central US] --> ACA2[orders-api cus]
  VM -.after DNS swap.-> APIM2
  VM --> LAW[(ApiProbe_CL)] --> AL[dr-lab-api-unreachable-internal]
  AFD --> M[OriginHealthPercentage] --> AL2[dr-lab-internet-origin-degraded]
  AL & AL2 --> DR[sre-dr-cus · regional-failover]
  DR -->|approved| RB[warm DR · smoke test · DNS swap]
```

</details>

### Failover sequence

![Failover and failback sequence](../images/failover-sequence.svg)

<details open>
<summary><b>Sequence diagram: Failover sequence</b> (click to collapse/expand)</summary>

```mermaid
sequenceDiagram
  autonumber
  participant C as Chaos Studio
  participant P as Probe VM
  participant F as Front Door
  participant AM as Azure Monitor
  participant DR as sre-dr-cus
  participant H as Approver
  C->>C: start experiment (deny rule on primary APIM NSG)
  P-xP: internal calls time out (Status 0)
  F->>F: /health/deep on agw-eus2 fails (2 of 4)
  F-->>P: internet calls served by Central US
  AM->>DR: dr-lab-api-unreachable-internal (Sev1)
  DR->>DR: triage: probe + origin health + deny rule + Service Health
  DR->>H: Regional event (High). Proposed runbook 1–3
  H-->>DR: approve each step
  DR->>DR: scale DR app → 1, smoke test via --resolve, update A record
  P-->>P: internal served by Central US (≤ 30 s TTL)
  DR->>H: failover report + failback criteria
```

</details>

---

## How to activate

```powershell
./scripts/watch-lab.ps1   # live: region serving traffic + DNS / Front Door / DR replicas (add -Probes for the internal path)
./scenarios/s01-apim-region-outage/inject.ps1                        # Chaos Studio (default)
./scenarios/s01-apim-region-outage/inject.ps1 -UseScript             # same rule created directly (no Chaos)
./scenarios/s01-apim-region-outage/inject.ps1 -WhatIf
```

Default mode starts the Chaos Studio experiment in `rg-drlab-primary-eus2` (NSG security rule fault, 30 minutes).
`-UseScript` (or a lab deployed with `-SkipChaos`) creates the identical NSG rule through `az`.

---

## Expected symptoms

| Where | What you see |
|---|---|
| Call loop, internal | Timeouts / connection errors; `ResolvedIp` still 10.10.1.x |
| Call loop, internet | A few errors, then `x-apim-region: Central US` within 1–3 min |
| `ApiProbe_CL` | `Target=internal`: `Status=0`; `Target=internet`: `ApimRegion` switches to `Central US` |
| Front Door | Origin `agw-eus2` health → 0 %, `agw-cus` 100 % |
| App Gateway `agw-drlab-eus2` | Backend unhealthy (probe `/health/deep` times out) |
| APIM East US 2 | Provisioning `Succeeded` — the resource looks fine |

---

## Expected alerts

| Alert | Fires after | Notes |
|---|---|---|
| `dr-lab-api-unreachable-internal` | 2–5 min | ≥ 50 % internal probes with no answer from the app (`Status 0` or a gateway 5xx without `x-app-version`; app 5xx/4xx/429 excluded) in a 5-min bin, evaluated every minute |
| `dr-lab-internet-origin-degraded` | 3–6 min | Metric, `OriginHealthPercentage` < 90 for `agw-eus2` |
| `dr-lab-api-unreachable-internet` | rarely | Only if the internet failover takes long enough to fail half a 5-min bin |

All are matched by the response plan `dr-lab-regional`, so `sre-dr-cus` opens **one** investigation (related alerts
merge into the same incident thread).

---

## Investigation clues

```kusto
ApiProbe_CL
| where TimeGenerated > ago(30m)
| summarize Total=count(), Ok=countif(Status==200), ConnFail=countif(Status==0),
            Regions=make_set(ApimRegion), Ips=make_set(ResolvedIp) by Target, bin(TimeGenerated, 5m)
| order by TimeGenerated asc
```

```powershell
$o = terraform -chdir=infra/terraform output -json | ConvertFrom-Json
az network nsg rule list -g $o.rg_primary.value --nsg-name $o.apim_primary_nsg.value `
  --query "[?access=='Deny'].{name:name,prio:priority,src:sourceAddressPrefixes}" -o table
az afd origin list -g $o.rg_global.value --profile-name $o.frontdoor_profile_name.value `
  --origin-group-name $o.frontdoor_origin_group_name.value --query "[].{n:name,e:enabledState,p:priority}" -o table
az network application-gateway show-backend-health -g $o.rg_primary.value -n $o.agw_primary_name.value `
  --query "backendAddressPools[].backendHttpSettingsCollection[].servers[].{ip:address,health:health}" -o table
```

**Chain of reasoning:** internal probe failing with connection errors (not 401/5xx) → gateway unreachable, not an
application error → Front Door also marked the East US 2 origin unhealthy (independent signal) → a deny rule on the
primary APIM subnet explains both → DR gateway healthy and on the same version → regional event, fail over the
internal path.

---

## Expected classification

**Regional event, confidence High** — two independent signals (internal probe + Front Door origin health) plus the
`chaos-*` deny rule as cause evidence. Not an identity (no 401/403) or application (no 5xx) problem.

---

## Expected agent behaviour and remediation

`sre-dr-cus` (Review mode):

1. Posts the triage: probe numbers, origin health, deny rule, Service Health (none), and the ops agent's answer to the
   owner thread's single read-only A2A question (runbook step 1.6, handled by `ops-status`; "no app change", or
   "unreachable" recorded as a signal). Correlating `dr-lab-*` threads post a "correlated, no action" note instead.
   `sre-ops-eus2` does not triage in parallel: if an `app-lab-*-eus2` alert fires, it records the DR agent as owner.
2. Notes the internet path already failed over automatically — **no action needed there**.
3. Proposes the runbook, one approval per step:
   1. `az containerapp update -n orders-api -g rg-drlab-dr-cus --min-replicas 1`
   2. Smoke test from the VM with run-command `--scripts "/opt/lab/smoke.sh <DR IP>"` (pins the hostname with `curl --resolve`) → `/health/`, `/health/deep` and `/orders-api/orders` = 200 from Central US, `RESULT PASS`
   3. `az network private-dns record-set a update … -n api --set "aRecords[0].ipv4Address=<DR IP>"`
4. Verifies `ResolvedIp = DR IP`, `ApimRegion = Central US` for 3 minutes and posts the failover report.

The agent does **not** remove the `chaos-*` rule — the fault belongs to the operator, just as a real outage belongs to
Azure. Without remediation roles, run `./scripts/failover.ps1` (same steps).

### Expected agent output (illustrative)

Wording varies between runs; the structure and the numbers should look like this:

```text
Incident: dr-lab-api-unreachable-internal (Sev1) — Orders API, East US 2
Classification: REGIONAL EVENT — confidence High

Evidence
| Signal                        | Value (last 10 min)                                  |
|-------------------------------|------------------------------------------------------|
| Internal probe (ApiProbe_CL)  | 0/20 OK, Status=0 (connection), ResolvedIp=10.10.1.x |
| Internet probe                | 18/20 OK, ApimRegion switched to Central US at 14:07 |
| Front Door origin health      | agw-eus2 0 %, agw-cus 100 %                          |
| Primary APIM NSG              | Deny rule chaos-deny-apim-clients (prio 100)         |
| Service Health (eastus2)      | none active                                          |
| DR readiness                  | DR APIM healthy, APP_VERSION 1.0.0 = primary  |

Internet path: already served from Central US by Front Door. No action.
Internal path: DNS still points to East US 2. Proposed runbook (approve each step):
  1. Scale DR orders-api to min 1 replica          rollback: --min-replicas 0
  2. Smoke test DR via --resolve from the VM        (read-only)
  3. api.contoso.internal A → <DR APIM IP>          rollback: A → <primary IP>
Failback criteria: primary healthy 15 min, deny rule gone, then ask me for the failback plan.
```

---

## How to verify

```powershell
./scenarios/s01-apim-region-outage/verify.ps1            # default: last 15 minutes
./scenarios/s01-apim-region-outage/verify.ps1 -Minutes 30
```

| Check | Passing condition (after failover) |
|---|---|
| Internal probe | ≥ 95 % `200`, `ResolvedIp` = DR APIM IP, `ApimRegion = Central US` |
| Internet probe | `ApimRegion = Central US` |
| DNS | `api` A record = DR APIM IP, TTL 30 |
| Front Door | Both origins `Enabled`; `agw-eus2` unhealthy, `agw-cus` healthy |
| Alerts | `dr-lab-api-unreachable-internal` resolves |

Before the failover, `verify.ps1` also prints **Front Door origin per edge POP** (`FrontDoorAccessLog`, last 5 min). Each POP keeps its own origin health, so a few POPs can still send traffic to `agw-eus2` (502 from the Application Gateway) for 5–8 minutes after the inject while the rest serve Central US — the table shows which ones are still converging.

---

## How to reset

```powershell
./scenarios/s01-apim-region-outage/reset.ps1    # stops the experiment / removes chaos-deny-apim-clients
./scripts/failback.ps1                          # or ask the agent (after 15 min healthy)
```

Manual equivalent (no scripts):

```powershell
$o = (Get-Content .lab-state.json | ConvertFrom-Json).tf
az rest --method post --url "$($o.chaos_experiment_id)/cancel?api-version=2024-01-01"
az network nsg rule delete -g $o.rg_primary --nsg-name $o.apim_primary_nsg -n chaos-deny-apim-clients --subscription $o.subscription_id
# Chaos Studio names its rule 'chaos-deny-apim-clientsFakeRule' and removes it itself when the experiment is cancelled.
```

`reset.ps1` does not fail back. The internet path returns to East US 2 by itself about a minute after the fault is
removed (Front Door health probes). Failback swaps DNS to the primary and scales DR back to 0; it also re-enables
`agw-eus2` if it was pinned with `failover.ps1 -ForceFrontDoor`.

---

## Safety limits

| Limit | Value |
|---|---|
| Blocked traffic | All protocols (`Any`) to the primary APIM subnet from on-prem (10.0.0.0/16) and the primary App Gateway subnet (10.10.6.0/24) only |
| Management plane | Untouched (3443 from ApiManagement still allowed) |
| Duration | Chaos experiment 30 min; script mode until reset |
| Agent rights | No network write — it cannot remove the fault |

---

## Suggested SRE Agent prompts

```text
Internal clients cannot reach api.contoso.internal. Is East US 2 impaired, and should we fail over the Orders API to Central US? Show your evidence.
```

```text
Which region is serving internet traffic right now, and when did Front Door switch?
```

```text
Primary has been healthy for 15 minutes. Propose the failback plan.
```

## Success criteria

- Agent classifies a **regional event** from ≥ 2 signals within ~5 minutes of the alert.
- Agent explicitly states the internet path failed over automatically and needs no action.
- Runbook proposed with exact commands, rollback and one approval per write; smoke test precedes the DNS swap.
- Internal path served from Central US within ~3 minutes of the first approval; no DNS record deleted.

## Rehearsal log

| Date (UTC) | Result | Notes |
|---|---|---|
| 2026-12-16 06:08 | ✅ Pass | Inject 4 s (Chaos Studio). The new re-arm check reported the rule armed. `dr-lab-api-unreachable-internal` (Sev1) fired 06:12 (~4 min) and `sre-dr-cus` acknowledged it. `dr-lab-internet-origin-degraded` (metric) followed at 06:20. Internal and client-app probes failed; the in-Azure internet probe stayed `200` from Central US. From a workstation the DFW edge POP kept returning `502` (Application Gateway) until ~06:16, 8 min after inject, while DM and PHX had already moved — `verify.ps1` now shows the origin per POP so this is visible. Verify 15 s, reset 8 s. |
| 2026-12-16 19:02 | ✅ Pass (agent remediated, origin toggle) | Autonomous plan, cooldown off. Inject 19:02:08 (`-UseScript`), thread 19:06:34. With **0 approvals** `sre-dr-cus` warmed DR (`--min-replicas 1`, 19:07:36), moved `api.contoso.internal` to 10.20.1.4 (19:08:21) and disabled Front Door origin `agw-eus2` (19:08:26). The internal path recovered at 19:08:54 and the report landed at 19:11:35. Its `az vm run-command` smoke test failed with `AuthorizationFailed`, so it used substitute checks (a missing RBAC role, since added as `drlab-sre-smoke-test-*`; see the 2026-12-16 smoke-test row below). After the reset a chat approval (CHG-S01-FB) had the agent fail back: DNS → 10.10.1.4, origin re-enabled, DR min replicas → 0. `ApiProbe_CL` showed the cost of the origin toggle. Front Door's own probes moved the internet path in **≈ 1 min** each way. The disable took **≈ 12 min** to apply and swung internet back to DR after the primary had healed; the re-enable took another **≈ 12 min**, so internet stayed on DR ≈ 28 min longer than needed. The 10-minute restore delay was not observed. Led to the **no origin toggle** design ([ARCHITECTURE.md](../ARCHITECTURE.md)): the runbook leaves Front Door to its health probes and the DR agent's Front Door access is read-only. |

[Index](README.md) · [02 →](02-service-health-advisory.md)
