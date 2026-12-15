# Documentation

Start with the [repository README](../README.md) for the overview and quick start. Use this page to find the right
document for what you are doing.

![Architecture](images/architecture.svg)

## Reading order

| If you want to… | Read |
|---|---|
| Understand the design before deploying | [ARCHITECTURE.md](ARCHITECTURE.md) → [SECURITY.md](SECURITY.md#lab-shortcuts-vs-production) → [COST.md](COST.md) |
| Deploy the lab | [DEPLOYMENT.md](DEPLOYMENT.md) → [AZURE-SRE-AGENT-SETUP.md](AZURE-SRE-AGENT-SETUP.md#4-portal-only-steps) (portal-only steps) |
| Run a customer-facing demo | [SRE-DEMO-RUNBOOK.md](SRE-DEMO-RUNBOOK.md) → [scenarios/](scenarios/README.md) → [CONTROLLER.md](CONTROLLER.md) (live dashboard) → [WORKBOOK.md](WORKBOOK.md) (portal view) |
| Walk through one failure | Regional: [scenarios/01](scenarios/01-apim-region-outage.md) … [05](scenarios/05-full-region-failure.md) · In-region: [06](scenarios/06-bad-release.md) … [09](scenarios/09-zone-resilience-review.md) |
| Fix something | [TROUBLESHOOTING.md](TROUBLESHOOTING.md) |
| Take the pattern to production | [SECURITY.md](SECURITY.md#lab-shortcuts-vs-production), [COST.md](COST.md), [README known limitations](../README.md#known-limitations) |

## Documents

| Document | Contents |
|---|---|
| [ARCHITECTURE.md](ARCHITECTURE.md) | Topology, address plan, per-region stack, request flows, failover/failback design, agent placement, alerts, diagnostic logs, design decisions |
| [DEPLOYMENT.md](DEPLOYMENT.md) | Prerequisites, permissions, quota, script steps, options and Terraform variables, timing, regions, remote state and CI/CD, cleanup |
| [AZURE-SRE-AGENT-SETUP.md](AZURE-SRE-AGENT-SETUP.md) | The two agents, RBAC, onboarding as code, response plan, A2A automation (REST API), portal-only steps (VNet integration, AAU limit, Teams), HTTP trigger, scheduled task, remediation opt-in |
| [SRE-DEMO-RUNBOOK.md](SRE-DEMO-RUNBOOK.md) | 45-minute demo script with timings, talk tracks and what to do if something goes wrong live |
| [WORKBOOK.md](WORKBOOK.md) | Azure Monitor workbook *DR Lab — Regional Failover*: sections, every query explained, how to read a failover and the RTO |
| [CONTROLLER.md](CONTROLLER.md) | Scenario Controller web app (Central US, Entra sign-in): live animated diagram, runbook progress with actors and RTO, internet vs on-prem client views, scenario cards, RBAC, cost, deploy and troubleshooting |
| [scenarios/README.md](scenarios/README.md) | Regional (S01–S05), in-region (S06–S09) and global (S10, app registration failure) scenarios: how they are built, common commands, page structure, rules for every scenario |
| [TROUBLESHOOTING.md](TROUBLESHOOTING.md) | Deployment, internal/internet path, probe, alerts, agents, failover/failback, scenarios, Scenario Controller |
| [SECURITY.md](SECURITY.md) | Threat model, network security, identities, secrets, TLS certificates, blast radius, lab shortcuts vs production (H-1/H-2, L-1…L-14) |
| [COST.md](COST.md) | Monthly and per-day estimate by resource, SRE Agent billing, ways to cut cost, production deltas, checking actual spend |

## Diagrams

| Image | Shows | Used in |
|---|---|---|
| [architecture.svg](images/architecture.svg) | Regions, VNets, both client paths, monitoring and agents | README, ARCHITECTURE, SRE-DEMO-RUNBOOK, scenario 05 |
| [internet-flow.svg](images/internet-flow.svg) | Front Door → App Gateway → APIM with deep health probes | README, ARCHITECTURE |
| [failover-sequence.svg](images/failover-sequence.svg) | Alert → triage → approved runbook → failback | README, ARCHITECTURE, scenarios 01 and 05 |
| [sre-agent-topology.svg](images/sre-agent-topology.svg) | Ops and DR agents, triggers, A2A, VNet integration | README, ARCHITECTURE, AZURE-SRE-AGENT-SETUP, scenario 05 |

Every document also has Mermaid diagrams that render on GitHub; the SVGs are for slides and offline reading.

## Conventions

- Commands are PowerShell 7 and run from the repository root.
- `$o = (Get-Content .lab-state.json | ConvertFrom-Json).tf` loads the cached Terraform outputs used in examples.
- `<subscription-id>`, `<suffix>`, `<DR IP>` and similar are placeholders; nothing in the docs is tenant-specific.
- Resource names assume the default prefix `drlab`.
