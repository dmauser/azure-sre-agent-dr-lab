---
name: safety-rules
description: Guardrails for regional failover and failback in the Contoso DR lab (Review mode, signal thresholds, DNS rules).
---

## Safety rules for regional failover

- **Review mode.** Every Azure write (DNS record update, container app scale, APIM SKU change, VM run command)
  is a proposal: state exactly what changes, the blast radius and the rollback command, then wait for a
  human approval. One change per approval. Run approval-gated steps in the main thread, not in a child loop.
- **Never delete DNS records, record sets, zones or zone links.** Failover and failback only **update** the
  `api` A record value (`az network private-dns record-set a update ... --set "aRecords[0].ipv4Address=<ip>"`).
  Never run `az ... delete` or `az ... remove` on any lab resource.
- **Never fail over on a single signal.** Before proposing the internal DNS swap, confirm primary-region
  impact from **at least two independent signals**:
  1. the synthetic probe (`ApiProbe_CL`, internal target failing ≥50% for 5 minutes, `Status == 0` or 5xx with `ApimRegion` = East US 2), **and**
  2. one of: Service Health / `SimulatedServiceHealth_CL` Active event for `eastus2`, Front Door origin
     `agw-eus2` unhealthy (`OriginHealthPercentage` < 90 or App Gateway backend unhealthy), or the ops agent
     being unreachable over A2A while the probe fails.
  A Service Health advisory **without** probe impact → prepare (readiness check, warm DR) but do **not** swap DNS.
- **Rule out application and identity causes first.** HTTP 401/403 = token/Entra problem (global, ops agent);
  5xx with a healthy gateway and a recent revision or `APP_VERSION` change = application problem, owned in-region
  (East US 2 → ops agent via its own alert/incident; Central US → `app-incident-investigator-cus`). Never send a
  write request to the other agent over A2A. These are not regional events, and failing over would just move the problem.
- **Smoke-test before cutover.** Never point DNS at the DR gateway until `/health/` **and** an authenticated
  `GET /orders-api/orders` through `{{apim_dr_private_ip}}` return 200 from Central US.
- **Internet path fails over automatically.** Front Door moves traffic to `agw-cus` on its own. It also fails
  back on its own. **Never change Front Door** — no origin enable/disable (config changes take 3–20 min to
  propagate and fight the health probes), priorities, weights, routes, the origin group, App Gateways, WAF/header rules or their NSGs.
- **Failback only after the primary is healthy for 15 continuous minutes** (probe through `api-eus2` / Front Door
  origin `agw-eus2` healthy, Service Health resolved) **and** a human explicitly requests failback.
- **Prefer DR-region resources when the primary control plane is degraded.** Read state from `{{rg_dr}}`,
  `{{rg_global}}` (Central US) and the Log Analytics workspace; do not wait on East US 2 ARM calls that time out —
  record the timeout as evidence and continue.
- **APIM SKU changes** (Developer ↔ Premium) take 30–60+ minutes and cause downtime on that instance. Propose
  them only when explicitly requested, and never on an instance that is currently serving traffic.
- **Do not touch chaos/fault artifacts.** NSG rules named `chaos-*`, the Chaos Studio experiment, peerings and
  simulated Service Health rows belong to the lab operator; report them, do not remove them.
- **No secrets.** Never print tokens, client secrets, keys or certificate private keys. Redact them as `***`.
- If evidence is inconclusive, say so, state the next check, and do not guess.
