---
name: dr-runbook
description: Human DR runbook for the Contoso Orders API (lab) - targets, decision matrix, roles, step list and communications templates.
---

# Contoso Orders API — Regional DR runbook (lab)

## Scope and targets

| Item | Target (lab) | Notes |
|---|---|---|
| **RTO, internet path** | ≤ 2 min | Automatic: Front Door origin priority failover on the deep health probe (`/health/deep`); failback dampened by a 10-min restore delay |
| **RTO, internal path** | ≤ 15 min | From detection to the DNS swap verified; hands-on ≈ 3 min (warm DR + smoke test + 30 s TTL) |
| **RPO** | 0 (stateless) | The lab API serves static sample data; with a real database, RPO = the database replication lag (e.g. geo-replica / failover group) |
| Detection | ≤ 5 min | Probe every 30 s, 5-minute alert window |
| Failback | Planned, business hours | Only after the primary is healthy for 15 continuous minutes |

Topology: two independent internal APIM gateways (East US 2 primary, Central US DR), Container Apps backends
(DR is pilot light: 0 replicas), private DNS `api.contoso.internal` (TTL 30) for internal/on-prem clients,
Front Door → Application Gateway for internet clients.

## Decision matrix

| Signal A: probe (internal) | Signal B: independent | Decision | Who approves |
|---|---|---|---|
| ≥50% failing 5 min, East US 2 | Service Health incident East US 2 **or** origin `agw-eus2` unhealthy **or** ops agent unreachable | **Fail over internal path** | Incident commander |
| ≥50% failing 5 min | None (gateway healthy, 5xx from backend) | Application incident, **no failover** — ops team | Ops on-call |
| 401/403 | any | Identity incident, **no failover** | Identity team |
| Healthy; `client-app` probe failing (`app-lab-client-auth-failures`, `AuthStage` keyvault/token/api 401) | — | Global app-identity incident, **no failover**; DR agent stays out — ops agent rolls back the Key Vault secret version or rotates the credential | Ops on-call / identity team |
| Healthy | Service Health **advisory** East US 2 | **Prepare**: readiness check, warm DR (min replicas 1), stand by | DR on-call |
| Healthy, internet briefly failed and now served by Central US | Origin `agw-eus2` unhealthy | Verify automatic failover; check whether the internal path is affected | — |
| P1 major incident (ITSM) naming the Orders API / East US 2 | — | DR agent assesses within 5 minutes; follow the rows above | Incident commander |
| East US 2 healthy 15 min after an event | Service Health resolved | **Fail back** internal path (planned) | Incident commander |

Never fail over on a single signal (and never on missing telemetry alone — `dr-lab-probe-telemetry-missing` means
"fix the probe"). Never delete DNS records. The only manual internet-path change is the runbook's Front Door origin
toggle (`agw-eus2` disabled on failover, enabled on failback) that keeps both paths in the same region.

## Roles

- **Incident commander (IC)** — approves failover/failback, owns communications.
- **DR agent `sre-dr-cus`** (Central US) — evidence, recommendation, executes approved steps, report.
- **Ops agent `sre-ops-eus2`** (East US 2) — application diagnosis; may be unavailable in a regional outage.
- **Network/DNS owner** — the private DNS zone and resolvers (the lab's DR agent acts for this role after approval).

## Failover steps (internal path)

1. Confirm two signals (decision matrix). Record `T0`.
2. Warm DR: `az containerapp update -n orders-api -g rg-drlab-dr-cus --min-replicas 1`.
3. Smoke test the DR gateway from the on-prem VM: run-command `--scripts "/opt/lab/smoke.sh <DR APIM IP>"` (pins the hostname to the IP, calls `/health/`, `/health/deep` and `/orders-api/orders` with the VM's token) → `RESULT PASS` → 200, `x-apim-region: Central US`.
4. Swap DNS: `az network private-dns record-set a update -g rg-drlab-global -z contoso.internal -n api --set "aRecords[0].ipv4Address=<DR APIM IP>"`.
5. Verify 3 minutes of internal probe success served from Central US.
6. Pin internet traffic to Central US (no split-brain when East US 2 recovers): `az afd origin update -g rg-drlab-global --profile-name <afd profile> --origin-group-name og-apim --origin-name agw-eus2 --enabled-state Disabled`.
7. (Optional, explicit decision) Promote DR APIM to Premium for capacity/SLA (30–60+ min).
8. Communicate "mitigated"; keep monitoring East US 2.

Scripted equivalent for humans: `./scripts/failover.ps1` / `./scripts/failback.ps1`.

## Failback steps

1. East US 2 healthy ≥15 min: primary gateway smoke test 200 on `/health/` and `/health/deep`, internal probe of `api-eus2` healthy, App Gateway `agw-eus2` backend healthy, Service Health resolved.
2. Swap DNS back to the primary APIM IP; re-enable Front Door origin `agw-eus2` (`--enabled-state Enabled`); verify 5 minutes on both paths.
3. Scale DR back to 0 replicas; downgrade DR APIM if it was promoted.
4. Post-incident review within 5 business days.

## Communications templates

**Initial (within 15 minutes)**
> **[P1] Orders API degraded — East US 2** · Start: <UTC> · Impact: on-premises/internal callers of `api.contoso.internal` receive errors/timeouts; internet callers <unaffected | automatically moved to Central US>. · Status: investigating a regional event; DR failover to Central US is being prepared. · Next update: <UTC + 30 min>.

**Mitigated**
> **[P1] Orders API mitigated** · Internal traffic moved to Central US at <UTC> (DNS), internet traffic served by Central US since <UTC> (automatic). · Customer impact: <start>–<end> (<n> min). · Running from the DR region; failback will be scheduled after East US 2 is stable. · Next update: <UTC>.

**Resolved / failback**
> **[P1] Orders API resolved** · Traffic returned to East US 2 at <UTC>. DR region back to standby. · Post-incident review: <date>.
