---
name: dr-readiness-daily
description: Daily DR readiness check of the Central US standby for the Contoso Orders API.
agent: dr-readiness
cronExpression: 0 13 * * *
agentMode: Review
targetAgent: dr
optIn: deployed only with configure-sre-agent.ps1 -EnableReadinessSchedule (~5-15 AAU per run); otherwise deleted
---

Run the full DR readiness check for the Contoso Orders API (all checks in the `dr-readiness` instructions) and
produce the readiness report with an overall READY / DEGRADED / NOT READY verdict.

Pay special attention to configuration drift between East US 2 and Central US (`APP_VERSION`, image, env vars) —
a DR region that runs a different version than the primary turns a failover into a second incident.
Also report any leftover fault artifacts (`chaos-*` / `s05-*` NSG rules, disconnected peerings, Active simulated
Service Health events) and whether this agent currently has the write permissions the failover runbook needs.

Do not change anything. For every finding give the exact command a human should run to fix it.
