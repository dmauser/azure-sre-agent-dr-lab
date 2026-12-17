# Scenario 04 — DR configuration drift

| | |
|---|---|
| **ID** | 04 |
| **Category** | Readiness |
| **Severity** | Failover blocker (no alert) |
| **Fault** | DR Container App `orders-api` (`rg-drlab-dr-cus`) env var `APP_VERSION` set to `0.9.0-stale`; primary runs `1.0.0` |
| **Detection** | On request: `dr-readiness` check on `sre-dr-cus` (chat or `./scripts/ask-agent.ps1`); optionally the scheduled task `dr-readiness-daily` (13:00 UTC, opt-in with `configure-sre-agent.ps1 -EnableReadinessSchedule`) |
| **Time to symptom** | None for users — until you fail over |
| **Handled by** | `sre-dr-cus` → `dr-readiness` (read-only, no A2A call; any drift fix is Central US only) |
| **Dedupe** | No alert fires (drift is silent until a failover); single on-demand `dr-readiness` run, no in-region or regional incident |
| **Scripts** | [`scenarios/s04-dr-config-drift/`](../../scenarios/s04-dr-config-drift/) |

---

## The story

A hotfix was rushed to East US 2 during last week's incident. Nobody updated Central US. The standby is "green" —
it starts, answers `/healthz`, Front Door's probe is happy — but it would serve an older build the moment Contoso
fails over. This is the failure mode that turns a 10-minute regional failover into a two-hour outage.

DR that is not continuously verified is not DR. The DR agent runs a readiness check every day and on demand, and
treats version drift as a **blocker** that must be resolved before (or explicitly accepted during) a failover.

---

## Architecture involved

<details open>
<summary><b>Diagram: Architecture involved</b> (click to collapse/expand)</summary>

```mermaid
flowchart LR
  INJ[inject.ps1] -->|APP_VERSION=0.9.0-stale| ACA2[orders-api · Central US]
  ACA1[orders-api · East US 2<br/>APP_VERSION=1.0.0]
  SCH[[readiness check on demand<br/>or dr-readiness-daily opt-in]] --> DR[sre-dr-cus · dr-readiness]
  DR -->|az containerapp show| ACA1 & ACA2
  DR --> KV[Key Vault cert expiry]
  DR --> DNS[DNS TTL / record]
  DR --> AFD[Front Door agw-cus enabled]
  DR --> APIM2[DR APIM + /health/deep]
  DR --> R[Readiness report<br/>NOT READY · blocker: version drift]
  R -.during S01/S05.-> FO[regional-failover warns before DNS swap]
```

</details>

---

## How to activate

```powershell
./scenarios/s04-dr-config-drift/inject.ps1                           # 0.9.0-stale
./scenarios/s04-dr-config-drift/inject.ps1 -StaleVersion 0.8.1
```

A new revision is created on the DR app. Because DR normally runs at `min-replicas 0`, nothing user-visible
happens; the internet path shows the stale version only if traffic is already in Central US.

---

## Expected symptoms

| Where | What you see |
|---|---|
| `verify.ps1` | Primary `1.0.0` vs DR `0.9.0-stale` |
| `ApiProbe_CL.AppVersion` | Still `1.0.0` (primary serves) — drift is invisible to the probe |
| Readiness report | **Not ready** — APP_VERSION drift |

---

## Expected alert

None. This is caught by the **readiness check**, not by an alert. To keep the lab cheap the daily scheduled task is
off by default, so run the check on demand (prompt below, or
`./scripts/ask-agent.ps1 -Message '/agent dr-readiness Run a full DR readiness check and give a GO/NO-GO verdict.'`).
If you enabled the task (`-EnableReadinessSchedule`), you can also run it from the portal (**Scheduled tasks →
dr-readiness-daily → Run**).

---

## Investigation clues

```powershell
$o = terraform -chdir=infra/terraform output -json | ConvertFrom-Json
foreach ($rg in $o.rg_primary.value, $o.rg_dr.value) {
  az containerapp show -n orders-api -g $rg `
    --query "{rg:resourceGroup, rev:properties.latestRevisionName, ver:properties.template.containers[0].env[?name=='APP_VERSION'].value | [0]}" -o json
}
az containerapp revision list -n orders-api -g $o.rg_dr.value --query "[].{n:name,created:properties.createdTime,active:properties.active}" -o table
```

```kusto
ApiProbe_CL
| where TimeGenerated > ago(1h)
| summarize Versions = make_set(AppVersion) by BackendRegion
```

---

## Expected classification

**DR readiness: NOT READY — configuration drift** (severity: failover blocker). Not an incident; no customer impact.

---

## Expected agent behaviour and remediation

1. Reports both versions, the DR revision name and when it was created.
2. Marks readiness **Not ready** with a specific blocker, and lists all other checks (pass/fail).
3. Proposes (Review mode) aligning DR:
   `az containerapp update -n orders-api -g rg-drlab-dr-cus --set-env-vars APP_VERSION=1.0.0`
   — in production: redeploy the same image digest via the pipeline rather than patching the app.
4. If a failover is requested while drift exists (S04 + S01), `regional-failover` **stops before the DNS swap**. It
   continues only after DR is aligned, or after the human replies explicitly `accept drift <DR version>`. The
   acceptance (who, when, both versions) is quoted in the incident report. `dr-readiness` and `regional-failover`
   apply the same rule: drift = NOT READY.
5. The Scenario Controller's **Manual failover** applies the same rule ([CONTROLLER.md](../CONTROLLER.md#manual-failover-readiness-gates)):
   it ends `BLOCKED` with DNS unchanged and shows both versions and images. Its ordinary confirmation does not accept
   drift; **Accept drift…** requires typing `accept drift <DR version>` and is bound to the exact observed versions
   and images (re-checked before cutover, invalid if either side changes). Health, authentication and region checks
   still run.

### Expected agent output (illustrative)

```text
DR readiness — Contoso Orders API — NOT READY

| Check                          | Result | Detail                                  |
|--------------------------------|--------|-----------------------------------------|
| DR APIM gateway                | PASS   | Succeeded, /health/deep 200             |
| APP_VERSION parity             | FAIL   | primary 1.0.0, DR 0.9.0-stale           |
| Key Vault certificate expiry   | PASS   | > 30 days                               |
| DNS TTL api.contoso.internal   | PASS   | 30 s                                    |
| Front Door origins             | PASS   | agw-eus2 P1 enabled, agw-cus P2 enabled |
| DNS resolvers                  | PASS   | both inbound endpoints answer           |
| Fault artifacts                | PASS   | no chaos-* / s05-* rules                |

Blocker: failing over now would serve an older version.
Fix (Review): az containerapp update -n orders-api -g rg-drlab-dr-cus --set-env-vars APP_VERSION=1.0.0
```

---

## How to verify

```powershell
./scenarios/s04-dr-config-drift/verify.ps1
```

| Check | Expected after fix |
|---|---|
| APP_VERSION | Equal in both regions |
| Readiness | Ready |

## How to reset

```powershell
./scenarios/s04-dr-config-drift/reset.ps1      # restores the primary version on DR
```

Manual equivalent:

```powershell
$o = (Get-Content .lab-state.json | ConvertFrom-Json).tf
$v = az containerapp show -g $o.rg_primary -n $o.aca_app_name --subscription $o.subscription_id `
  --query "properties.template.containers[0].env[?name=='APP_VERSION'].value | [0]" -o tsv
az containerapp update -g $o.rg_dr -n $o.aca_app_name --set-env-vars "APP_VERSION=$v" --subscription $o.subscription_id
```

## Safety limits

| Limit | Value |
|---|---|
| Change | One env var on the DR app (new revision) |
| User impact | None while primary is active |

---

## Suggested SRE Agent prompts

```text
Run the DR readiness check now. Would a failover to Central US be safe right now?
```

```text
Compare the primary and DR orders-api configuration and list any drift.
```

## Success criteria

- Drift detected with both version values and the DR revision cited.
- Readiness reported as **Not ready** with a single clear blocker.
- Fix proposed (not executed) with exact command; S04 + S01 combined: failover warning before DNS swap.

## Rehearsal log

| Date (UTC) | Result | Notes |
|---|---|---|
| 2026-12-15 00:35 | ✅ Pass | `APP_VERSION=0.9.0-stale` injected. Readiness check returned **NO-GO** with drift as the only blocker (DR 0.9.0-stale vs primary 1.0.0). TLS expiry passed (2027-12-14) and backend health passed with the new diagnostics role. Started on demand with `./scripts/ask-agent.ps1 -Message '/agent dr-readiness …'`. |
| 2026-12-16 18:24 | ✅ Pass (agent remediated, scheduled task) | DR `APP_VERSION=0.9.0-stale` injected. In a **chat** thread the agent found the drift and proposed the re-sync, but the write stayed a *Pending* card: chat threads run in Review mode and only the portal **Approve** button releases them (thread mode cannot be PATCHed). Re-run as a one-off **Autonomous scheduled task** (`scripts/run-agent-task.ps1` with [`agent-fix.md`](../../scenarios/s04-dr-config-drift/agent-fix.md)). Thread 18:23:59; the agent ran `az containerapp update -n orders-api -g rg-drlab-dr-cus --set-env-vars APP_VERSION=1.0.0` unattended at 18:24:18, confirmed revision `0000013` healthy and reported at 18:28:32. |

[← 03](03-major-incident-p1.md) · [Index](README.md) · [05 →](05-full-region-failure.md)
