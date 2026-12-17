# SRE demo runbook

A 45-minute script to show Azure SRE Agent handling **regional** incidents for an API platform: an internal
consumer path that needs an explicit failover decision (private DNS) and an internet path that fails over by itself
(Front Door), with two agents that split application and DR responsibilities.

## Contents

- [Before the demo](#before-the-demo)
- [Manual check from Cloud Shell (bash)](#manual-check-from-cloud-shell-bash)
- [Suggested storyline (45 minutes)](#suggested-storyline-45-minutes)
- [Opening: the platform and the two paths](#opening-the-platform-and-the-two-paths-5-min)
- [Scenario 04 — DR configuration drift](#scenario-04--dr-configuration-drift-6-min)
- [Scenario 02 — Service Health advisory](#scenario-02--service-health-advisory-6-min)
- [Scenario 01 — APIM region outage](#scenario-01--apim-region-outage-12-min)
- [Scenario 03 — Major incident P1](#scenario-03--major-incident-p1-optional-5-min)
- [Scenario 05 — Full regional failure](#scenario-05--full-regional-failure-10-min)
- [In-region act — S06–S09](#in-region-act--s06s09-optional-10-min-per-scenario)
- [Global act — S10](#global-act--s10-optional-10-min)
- [Closing the demo](#closing-the-demo-3-min)
- [If something goes wrong live](#if-something-goes-wrong-live)
- [Timing reference](#timing-reference)

## Before the demo

**The day before**

```powershell
./scripts/validate.ps1                      # all PASS
./scripts/call-api.ps1 -Path both -Count 3  # 200 / East US 2 on both paths
./scripts/reset-lab.ps1                     # clean baseline
```

- Run each scenario once end to end (inject → wait for alert → reset). Alerts and agent threads are slower the
  first time.
- Check the configure script reported both A2A checks OK and the portal-only steps are done (VNet integration) — [AZURE-SRE-AGENT-SETUP.md](AZURE-SRE-AGENT-SETUP.md#4-portal-only-steps).
- Optionally run `./scripts/enable-sre-remediation.ps1` so the agent can execute the failover after you approve.
- Run the DR readiness check once (chat *"Run the DR readiness check now"*) so there is a recent READY report to show.

**One hour before**

| Tab | What |
|---|---|
| 1 | <https://sre.azure.com> → `sre-dr-cus` (chat + *Incidents*) |
| 2 | `sre-ops-eus2` chat |
| 3 | Log Analytics → saved query: probe success per minute per Target (from `sre-agent/skills/api-probe-analysis.md`) |
| 4 | Front Door → origin group → origin health |
| 5 | Private DNS zone `contoso.internal` → record set `api` |
| 6 | Terminal at repo root (font size up) |
| 7 | Architecture diagram ([docs/images/architecture.svg](images/architecture.svg)) |
| 8 | Azure Monitor workbook **DR Lab — Regional Failover** (`terraform -chdir=infra/terraform output -raw workbook_url`), time range 1 h, **Auto refresh** 1 min: the audience-facing view of who serves traffic and the RTO ([WORKBOOK.md](WORKBOOK.md)) |
| 9 | **Scenario Controller** (`terraform -chdir=infra/terraform output -raw controller_url`), signed in, full screen. This is the main screen for the audience: animated diagram, **Runbook progress** with actors and RTO, internet vs on-prem client views ([CONTROLLER.md](CONTROLLER.md)) |

> **Tip: keep the controller on the shared screen** and switch to the SRE Agent portal only for the agent's reasoning
> and the approval. The controller shows the effect of each approved step a few seconds later:
>
> - the path in the diagram moves;
> - the runbook step turns green with *SRE Agent sre-dr-cus* as its actor;
> - the RTO timer stops at **Mitigated**.
>
> You can also inject and reset every scenario from the controller's cards instead of the terminal (except S10's
> `CredentialRevoked` mode, which needs Microsoft Graph rights and is CLI-only). Each card does the
> same as the matching `scenarios/*` script.
Start a background call loop so the audience can watch responses change region:

```powershell
./scripts/watch-lab.ps1   # live: region serving traffic + DNS / Front Door / DR replicas (add -Probes for the internal path)
```

### Manual check from Cloud Shell (bash)

No repo checkout needed — paste into [Azure Cloud Shell](https://shell.azure.com) (Bash) to see which region serves
each path, before, during and after a failover. Both health endpoints are anonymous and return the serving region in
the JSON body (`region`, `role`); they answer from the APIM policy itself, so there is no `x-apim-region` header on
them (that header is on `/orders-api/*`). `/health/deep` also calls the regional backend and returns `503` if it is
unhealthy — it is the path Front Door and App Gateway probe.

```bash
SUB=<subscription-id>
GLOBAL_RG=rg-drlab-global
ONPREM_RG=rg-drlab-onprem
ONPREM_VM=vm-drlab-onprem
```

**Internet path (Front Door)** — from Cloud Shell directly:

```bash
AFD=$(az afd profile list -g $GLOBAL_RG --subscription $SUB --query "[0].name" -o tsv)
FD=$(az afd endpoint list -g $GLOBAL_RG --profile-name $AFD --subscription $SUB --query "[0].hostName" -o tsv)
echo "Front Door: https://$FD"
for p in /health/ /health/deep; do echo "== $p"; curl -s -w "\nstatus=%{http_code}\n" --max-time 15 "https://$FD$p"; done
```

The same URLs open in a browser: `https://<front door host>/health/` and `https://<front door host>/health/deep`.

**Internal path (`api.contoso.internal`)** — only resolvable from the on-prem network, so it runs on the on-prem VM
through Run Command (keep the whole `--scripts` value on one line):

```bash
az vm run-command invoke -g $ONPREM_RG -n $ONPREM_VM \
  --command-id RunShellScript \
  --subscription $SUB \
  --query "value[0].message" -o tsv \
  --scripts 'echo "DNS: $(getent hosts api.contoso.internal)"; for p in /health/ /health/deep; do b=$(curl -s -w " status=%{http_code}" --max-time 10 --cacert /etc/ssl/lab/ca.pem https://api.contoso.internal$p); echo "$p -> $(echo "$b" | grep -o "\"region\":\"[^\"]*\"") $(echo "$b" | grep -o "\"role\":\"[^\"]*\"") ${b##* }"; done'
```

| State | Internet (`/health/deep`) | Internal |
|---|---|---|
| Normal | `"region":"East US 2"`, `"role":"primary"`, `200` | `DNS: 10.10.1.4`, `"East US 2"` `"primary"` `status=200` |
| East US 2 down, before the DNS swap | `"Central US"`, `"dr"` (Front Door moved by itself) | `status=000` (timeout) |
| After the approved DNS swap | `"Central US"`, `"dr"` | `DNS: 10.20.1.4`, `"Central US"` `"dr"` `status=200` |

**Continuous watch (loops)** — one per Cloud Shell tab (Ctrl+C to stop). The internal loop is slower: each Run
Command takes about 20–40 s.

```bash
# Tab 1 - internet path every 15 s
while true; do
  for p in /health/ /health/deep; do
    b=$(curl -s -w " status=%{http_code}" --max-time 10 "https://$FD$p")
    echo "$(date -u +%H:%M:%S) internet $p $(echo "$b" | grep -o '"region":"[^"]*"') $(echo "$b" | grep -o '"role":"[^"]*"') ${b##* }"
  done
  sleep 15
done
```

```bash
# Tab 2 - internal path via the on-prem VM, every ~60 s
while true; do
  echo "== $(date -u +%H:%M:%S) internal"
  az vm run-command invoke -g $ONPREM_RG -n $ONPREM_VM --command-id RunShellScript --subscription $SUB \
    --query "value[0].message" -o tsv \
    --scripts 'echo "DNS: $(getent hosts api.contoso.internal)"; for p in /health/ /health/deep; do b=$(curl -s -w " status=%{http_code}" --max-time 10 --cacert /etc/ssl/lab/ca.pem https://api.contoso.internal$p); echo "$p -> $(echo "$b" | grep -o "\"region\":\"[^\"]*\"") $(echo "$b" | grep -o "\"role\":\"[^\"]*\"") ${b##* }"; done' \
    2>&1 | grep -E "DNS:|/health|ERROR|Conflict"
  sleep 30
done
```

Cloud Shell idle timeout: Microsoft documents that sessions end after 20 minutes without *interactive* activity, so
loop output alone is not guaranteed to keep the session open. The reliable way is to press Enter in a tab now and
then. The keep-alive below prints a heartbeat every minute, which often holds the connection in practice:

```bash
while true; do printf '\r%s keep-alive ' "$(date -u +%H:%M:%S)"; sleep 60; done
```

Notes:

- Run Command allows one execution at a time per VM: if you get `Conflict ... execution is in progress`, wait a
  minute and retry (the agent's smoke test, `failback.ps1` and `reset-lab.ps1` also use it).
- Paste the bash version only in Bash; in PowerShell the line continuation is a backtick and `$` must be escaped.
- Full gateway + backend + authenticated `/orders-api/orders` check from the VM (what the agent runs):
  `--scripts "/opt/lab/smoke.sh 10.10.1.4"` (primary) or `"/opt/lab/smoke.sh 10.20.1.4"` (DR), expecting
  `RESULT PASS`.

### Suggested storyline (45 minutes)

| Time | Segment | Message |
|---|---|---|
| 0–5 | Opening | One API, two consumer paths, two regions, two agents |
| 5–11 | S04 drift | DR fails when you need it if nobody checks — the agent checks every day |
| 11–17 | S02 advisory | Not every Service Health event is a failover — the agent assesses impact first |
| 17–29 | **S01 outage** | Internet heals itself, internal does not — the agent proposes and runs the DNS failover |
| 29–34 | S03 P1 (optional) | ITSM drives the agent — same runbook from a ServiceNow P1 |
| 34–42 | **S05 region loss** | The DR agent lives in the DR region — it keeps working when East US 2 is gone |
| 42–45 | Close | Review mode, least privilege, cost, what production looks like |
| (+10) | S06 bad release (optional) | Not every incident is regional — the ops agent rolls back in place while the DR agent stays quiet |

### Per-scenario flow

For each scenario: **say** what is about to break → **inject** → show the **symptom** (call loop/probe) → show the
**agent** picking it up → **approve** (if any) → **verify** → **reset** (or keep the failover for the next one).

## Opening: the platform and the two paths (5 min)

Show the architecture diagram.

> "Contoso runs its Orders API behind API Management in East US 2, with a warm standby in Central US. There are two
> kinds of consumers. Internet partners come through Azure Front Door, which already knows both regions and fails
> over on health probes. Branch offices and on-prem systems come over private connectivity and use a private DNS
> name, `api.contoso.internal`. That name points at exactly one region — so somebody has to decide to move it.
> That somebody is today an on-call engineer at 3 a.m. We'll let an SRE agent do the analysis and the paperwork,
> and keep the human for the decision."

Show the call loop: both paths answer `x-apim-region: East US 2`. On the controller, both client cards show **East US 2**
and the runbook header says *Normal*.

> "There are two agents. The ops agent in East US 2 handles application problems there. The DR agent runs in **Central
> US** — if it lived in East US 2 it would fail together with what it's supposed to rescue — and it also fixes
> application problems in Central US once traffic runs there."

## Scenario 04 — DR configuration drift (6 min)

```powershell
./scenarios/s04-dr-config-drift/inject.ps1     # DR APP_VERSION = 0.9.0-stale
```

> "A release went to production last week. The DR region was forgotten. Nothing is broken — until the day you fail
> over and customers get last month's API."

In `sre-dr-cus`: chat *"Run the DR readiness check now"* (or, if the opt-in task is enabled, *Builder → Scheduled
tasks → dr-readiness-daily → Run now*).

Point out in the result: verdict **DEGRADED**, `APP_VERSION` primary `1.0.0` vs DR `0.9.0-stale`, the exact
`az containerapp update` fix, and everything else green (APIM, cert expiry, TTL 30 s, Front Door origin enabled,
resolvers).

```powershell
./scenarios/s04-dr-config-drift/verify.ps1
./scenarios/s04-dr-config-drift/reset.ps1
```

## Scenario 02 — Service Health advisory (6 min)

```powershell
./scenarios/s02-service-health-advisory/inject.ps1
```

> "Microsoft posts a Service Health incident for API Management in East US 2. Many teams would panic and fail over.
> Our rule: no failover without confirmed impact from two signals."

Wait for `dr-lab-service-health-eastus2` (1–3 min) → incident thread opens on `sre-dr-cus`.

Expected agent behaviour: reads the event, checks `ApiProbe_CL` (still 100 % success), checks Front Door origins
(healthy), runs the readiness checks, and concludes **"monitor, prepared, no failover"** with the commands staged.

```powershell
./scenarios/s02-service-health-advisory/reset.ps1   # posts Resolved
```

## Scenario 01 — APIM region outage (12 min)

```powershell
./scenarios/s01-apim-region-outage/inject.ps1       # Chaos Studio: NSG deny on primary APIM subnet
```

> "Now the East US 2 gateway really is unreachable — both from on-prem and from the regional App Gateway."

Watch the call loop (or the controller's client cards):

- **internet**: a few errors, then `x-apim-region: Central US` within 1–3 minutes — Front Door did it alone.
- **internal**: failures continue. DNS still says East US 2.

On the controller:

- **Detect** turns green and the **RTO timer** starts.
- The internal path in the diagram turns red at the East US 2 APIM.
- The internet path re-routes to the Central US App Gateway.
> "This is the key point: the internet path heals itself, the internal path does not."

Alert `dr-lab-api-unreachable-internal` (Sev1) → `sre-dr-cus` opens an investigation with `regional-failover`.
Walk through the thread:

1. Impact: probe internal failures since HH:MM, internet recovered on Central US.
2. Second signal: Front Door origin `agw-eus2` unhealthy; primary APIM gateway health failing.
3. DR readiness: DR APIM healthy, DR app same version, cert valid.
4. **Proposed plan**: scale DR Container App min replicas to 1, smoke-test the DR gateway, set `api` A record to the
   DR APIM IP, verify. Front Door is not touched: it already serves Central US.
5. Approve.

> Talk track on Front Door: "The runbook doesn't touch Front Door. Its health probes moved internet traffic in about a
> minute, and they'll bring it back the same way. Disabling an origin is a config change that took twelve minutes to
> reach the edge in our rehearsal and caused a flap. The cost: internet can return to East US 2 before we fail back
> DNS. That's fine for a stateless API; with region-pinned data you'd pin deliberately."

If remediation roles are not granted, run the plan yourself — same commands:

```powershell
./scripts/failover.ps1
```

Call loop: internal now `x-apim-region: Central US` after ≤ 30 s (TTL). Agent posts the report.

On the controller, walk the **Runbook progress** panel step by step:

1. **DR warm-up**
2. **Smoke test** (the VM run command)
3. **DNS swap** (the DNS node pulses)
4. **Internet (Front Door)** (turns green on its own once the internet probe is served by Central US)
5. **Verify**

Each step shows its time and actor; the phase becomes **Mitigated** and the RTO stops, typically well under the
15-minute target.

> "Every one of these changes was made by the agent's managed identity, after a human approved it. The actor column
> is read from the Azure activity log, not typed by us."

The activity log adds 2–10 minutes of lag. A step can turn green from live state before its actor appears.
```powershell
./scenarios/s01-apim-region-outage/verify.ps1
./scenarios/s01-apim-region-outage/reset.ps1
./scripts/failback.ps1          # or ask the agent: "Primary has been healthy for 15 minutes, propose failback"
```

> Talk track on failback: "Failback is a separate decision: primary must be healthy for 15 minutes first. Flapping
> DNS is worse than staying on DR. Failback swaps DNS back; Front Door has already moved internet traffic back on its
> own."

On the controller, the **Failback** list starts with a 15-minute **Primary healthy** countdown, then walks through:

1. DNS back to primary.
2. Front Door back to primary (automatic).
3. DR back to warm standby.
4. Verify primary.

It ends in **Restored** with the total failover duration.
## Scenario 03 — Major incident P1 (optional, 5 min)

```powershell
./scenarios/s03-major-incident-p1/inject.ps1
```

> "Many organisations declare a major incident in ServiceNow before any alert fires. The ITSM rule calls the DR
> agent's HTTP trigger with the incident number."

Show the new thread on `sre-dr-cus` with `INC…`, P1, "Orders API", `eastus2`. The agent correlates with probe data
and Service Health. With no fault injected it reports **no regional evidence, recommend app-level triage** —
a good moment to show it doesn't fail over just because someone shouted.

Variant: inject S01 first, then S03 → the agent links the P1 to the ongoing regional incident.

## Scenario 05 — Full regional failure (10 min)

```powershell
./scenarios/s05-full-region-failure/inject.ps1
```

> "Worst case: East US 2 is gone. Private connectivity to the region is down, Front Door cannot reach the App
> Gateway, the gateway is dead, Service Health confirms. And — our ops agent lives in East US 2, so pretend it's
> gone too."

Show (from the call loop and verify):

- internal: connection failures (peering cut),
- internet: serving from Central US automatically,
- DNS still resolves — through the **Central US** resolver,
- multiple alerts → one DR incident thread (merged).

In `sre-dr-cus`, the agent sees ≥ 2 signals immediately (probe + Service Health + origin health), proposes the full
regional failover (DR scale-up, smoke test from the on-prem VM, DNS swap). The owner thread always asks the ops agent once over A2A for
primary-side evidence (look for `A2A → ops agent` in the thread; answer within ~2 min); with `inject.ps1 -OpsAgentDown` that call is refused, and the agent records it as one more
regional signal and proceeds alone. Approve; verify internal path now answers from Central US.

```powershell
./scenarios/s05-full-region-failure/verify.ps1
./scenarios/s05-full-region-failure/reset.ps1
./scripts/reset-lab.ps1
```

## In-region act — S06–S09 (optional, ~10 min per scenario)

Use it as a standalone session for application/ops audiences, or right after S04 as the counterpoint to the regional
story. The message: **most incidents are not regional, and the cheapest correct fix is in place.**

> "Everything so far was about a region that is gone. Most of your pages are not that. The region is up, the health
> checks are green — and customers are still hurting. That is the ops agent's job, and the most important thing it
> does is *not* fail over."

Decision boundary to put on screen (from [ARCHITECTURE.md](ARCHITECTURE.md#in-region-vs-regional-incidents)):

| Region is … | Signals | Owner | Action |
|---|---|---|---|
| Unreachable | Probes fail, Front Door origin down, Service Health — `dr-lab-*` | `sre-dr-cus` | Fail over around it |
| Up but misbehaving | 5xx / latency / 429 in APIM gateway logs — `app-lab-orders-*-<region>`; health probes green | East US 2 (`-eus2`): `sre-ops-eus2`; Central US (`-cus`, after a failover): `sre-dr-cus` → `app-incident-investigator-cus` | Fix in place |

**S06 bad release (recommended):**

```powershell
./scenarios/s06-bad-release/inject.ps1          # release 1.4.0, ~40 % 500s on order lookups, starts lab-load
```

> "Friday afternoon, release 1.4.0 goes out. Lookups start failing. Front Door is green, the health probe is green,
> the DR agent sees nothing — correctly."

While waiting for `app-lab-orders-5xx-eus2` (5–12 min), show `./scenarios/s06-bad-release/verify.ps1` (5xx only on
`getOrder`, probes green, **no** `dr-lab-*`). When the thread opens on `sre-ops-eus2`, point out: the new revision
and `APP_VERSION 1.4.0`, the console `TypeError` line, the A2A check with the DR agent ("not regional"), and **one**
proposed fix — `az containerapp revision copy --from-revision <previous>` (single revision mode, so no traffic
split). Approve (needs the opt-in roles) or run the reset as "the step the agent proposed".

```powershell
./scenarios/s06-bad-release/reset.ps1           # -KeepLoad to go straight into S07/S08
```

**S07 latency / S08 throttling (pick one):** same shape. S07 shows `BackendTime ≈ TotalTime` proving the backend is
slow (escalation variant: add S01 and watch the ops agent hand off to the DR agent). S08 shows 429s that never reach
the backend and an out-of-band `rate-limit-by-key` policy that exists only in East US 2 — drift the agent finds by
comparing with Central US and Terraform. Ask: *"Would failing over fix the 429s?"* — yes, and that is exactly why it
would be the wrong fix.

**S09 zone resilience review (no fault, 3 min):**

```powershell
./scenarios/s09-zone-resilience-review/inject.ps1 -Send   # or paste the printed prompt into the ops chat
./scenarios/s09-zone-resilience-review/verify.ps1         # ground truth to compare against the answer
```

> "Can East US 2 survive losing one datacenter without failing over at all?" Point out that the network edge already
> does (App Gateway v2 and its Standard public IP are zone-redundant by platform default when no zones are pinned),
> that the real gaps are the Container Apps environment (recreation — the lab's `zone_redundant` switch) and APIM,
> whose zones need Premium, the dominant cost.

All four are also cards in the Scenario Controller.

> **Review mode tip:** the ops agent asks approval even for read-only calls (e.g. reading an APIM policy) — approve
> read prompts promptly or the investigation starves. If an incident thread stalls (pending approval or a hung A2A
> call), recover with `./scripts/ask-agent.ps1 -Agent ops -ThreadId <id> -Cancel -Message '...'`.

## Global act — S10 (optional, ~10 min)

The third side of the decision boundary: a **shared global dependency** breaks, so both regions fail the same way and
a failover would only move the outage. Best right after S01 (the audience has just seen a failover work) or after S06.
Full details: [scenarios/10-app-identity-failure.md](scenarios/10-app-identity-failure.md).

> "Monday morning, someone rotates the client secret of the orders client app — and pastes the wrong value into Key
> Vault. Every client-credentials call now fails with a 401. Both regions are up. Do we fail over?"

| Region is … | Signals | Owner | Action |
|---|---|---|---|
| Fine — but a global dependency (Entra ID, app registration) is broken | Client-app probe fails at `AuthStage = token` with `AADSTS…`; managed-identity probes green — `app-lab-client-*` | `sre-ops-eus2` | Fix the credential; **no failover** |

```powershell
./scenarios/s10-app-identity-failure/inject.ps1                         # BadRotation: wrong value as newest KV version
./scenarios/s10-app-identity-failure/verify.ps1                         # client-app rows, KV versions, alerts
```

While waiting for `app-lab-client-auth-failures` (3–6 min), show `verify.ps1`: `client-app` rows with
`AuthStage = token` and `AADSTS7000215`, the `internal` / `internet` probes still green, the newest Key Vault version
tagged `lab-scenario=s10`, and **no** `dr-lab-*` alert. Explain why the existing probes missed it: they use the VM's
managed identity, whose token is cached for up to 24 h — so the lab adds a client-app probe that asks Entra for a
fresh token every 30 s.

When the thread opens on `sre-ops-eus2`, point out:

- the `[global]` prefix in the alert description and the `AuthStage` / `AADSTS` evidence;
- the explicit **"failover would not help"** — one Entra tenant, and both APIM regions run the same `validate-jwt`
  (same issuer, audience and `Orders.Read` role);
- the Key Vault version history (metadata only: the agents have *Key Vault Reader*, never the secret value);
- **one** proposed fix — restore the last good version — plus follow-ups (rotation with overlap, expiry alerting,
  managed identity or federated credential instead of a secret);
- the DR agent stays silent.

Ask the audience: *"What would the DR agent have done if this alert were wired to it?"* — failed over, spent the RTO,
and still been down.

```powershell
./scenarios/s10-app-identity-failure/reset.ps1                          # restores the last good version
```

Variants: `-Mode Expiring -Days 5` for a proactive Sev3 (calls keep working; 5–15 min to fire) — a good closer about
preventing the outage altogether. `-Mode CredentialRevoked` (CLI only, needs Graph rights on the app; reset runs a
targeted `terraform apply`). `BadRotation` and `Expiring` are also on the Scenario Controller card.

## Closing the demo (3 min)

- **Review mode**: the agent investigates and prepares, a human approves routing changes.
- **Least privilege**: read-only by default; opt-in write roles; never network write — it fails over, it does not
  "undo" the outage.
- **Placement**: DR orchestrator in the DR region; ops agent can be anywhere.
- **Production**: HTTPS end to end with a public certificate, WAF, ServiceNow integration, Teams approvals —
  [SECURITY.md](SECURITY.md).
- **Cost**: the always-on agent baseline is the largest item after DNS resolvers — [COST.md](COST.md).

### If something goes wrong live

| Problem | Recovery |
|---|---|
| Alert is slow (> 5 min) | Show the probe query instead; ask the DR agent directly in chat: *"Investigate dr-lab-api-unreachable-internal"* |
| No incident thread | Response plan missing → `./scripts/configure-sre-agent.ps1 -Agent dr`; meanwhile use chat |
| Agent can't execute the plan | Expected without remediation roles — run `./scripts/failover.ps1` and say "this is the step the agent would run" |
| Front Door doesn't move | Origin probe (`/health/deep`) interval is 15 s, sample size 4 (2 successes required) — wait 2 min; check `agw-eus2` health in the portal |
| Front Door doesn't move **back** after reset | Usually ≈ 1 min once `agw-eus2` probes healthy. If `failover.ps1 -ForceFrontDoor` was used, `agw-eus2` stays disabled — run `./scripts/failback.ps1` and allow 3–20 min |
| Internal path still on East US 2 after failover | DNS TTL 30 s + client cache — wait 30–60 s, re-run call |
| Chaos experiment fails to start | `./scenarios/s01-apim-region-outage/inject.ps1 -UseScript` |
| Scenario Controller unavailable or stale | Switch to the workbook and `./scripts/watch-lab.ps1`; check `<controller_url>/healthz` later ([TROUBLESHOOTING.md](TROUBLESHOOTING.md#scenario-controller)) |
| `app-lab-*` alert is slow (S06–S08) | Needs ≥ 20 gateway calls in 10 min — check `lab-load` in `verify.ps1`; meanwhile ask `sre-ops-eus2` in chat: *"Investigate 5xx on the Orders API in East US 2"* |
| No incident thread on `sre-ops-eus2` | Response plans `app-lab-orders-*-eus2` / `app-lab-client` missing → `./scripts/configure-sre-agent.ps1 -Agent ops`; meanwhile use chat. A `-cus` alert goes to `sre-dr-cus` (plans `app-lab-orders-*-cus`), not the ops agent |
| A `dr-lab-*` alert fires during S06–S10 | Not expected — run `verify.ps1`; check for a leftover regional fault (`./scripts/reset-lab.ps1`) |
| S10 alert is slow or `client-app` rows have an empty `AuthStage` | DCR schema change still propagating (up to 30 min after a deploy) — show `verify.ps1` and ask `sre-ops-eus2` in chat: *"Client-credentials calls to the Orders API are failing with 401. Investigate."* |
| Everything is a mess | `./scripts/reset-lab.ps1` (2–3 min), then `./scripts/validate.ps1` |

## Timing reference

| Event | Typical time |
|---|---|
| Probe interval | 30 s |
| Log Analytics ingestion latency | 1–3 min |
| `dr-lab-api-unreachable-*` alert after inject | 2–5 min |
| `dr-lab-service-health-eastus2` after S02 inject | 1–3 min |
| `app-lab-*` alert after S06–S08 inject (gateway-log ingestion + 5-min evaluation) | 5–12 min |
| S09 zone review answer | 2–5 min |
| `app-lab-client-auth-failures` after S10 `BadRotation` inject | 3–6 min |
| `app-lab-client-secret-expiring` after S10 `Expiring` inject | 5–15 min |
| Alert → agent thread | < 1 min |
| Agent investigation | 3–6 min |
| Front Door failover (internet) | 1–3 min |
| DNS swap visible to on-prem | ≤ 30 s (TTL) |
| DR Container App scale from 0 → 1 | 30–60 s |
| APIM Developer → Premium promotion (optional) | 30–45 min — mention, do not run live |
| `reset-lab.ps1` | 2–3 min |
