# Deployment

One script deploys the whole lab with Terraform and configures both Azure SRE Agents:

```powershell
./scripts/deploy.ps1 -SubscriptionId <subscription-id>
```

Expect **60–100 minutes**, almost all of it API Management (internal VNet mode) provisioning in both regions in
parallel.

## Contents

- [Prerequisites](#prerequisites)
- [What the script does](#what-the-script-does)
- [Options](#options)
- [Timing](#timing)
- [After deployment](#after-deployment)
- [Choosing regions](#choosing-regions)
- [Deploying into a different subscription](#deploying-into-a-different-subscription)
- [Running multiple labs side by side](#running-multiple-labs-side-by-side)
- [Remote state and CI/CD](#remote-state-and-cicd)
- [Cleaning up](#cleaning-up)
- [Common deployment problems](#common-deployment-problems)

## Prerequisites

| Tool | Version | Notes |
|---|---|---|
| PowerShell | 7.2+ | All scripts are `pwsh` scripts (Windows, macOS or Linux) |
| Azure CLI | 2.60+ | `az login` to the tenant of the target subscription. Extensions used on demand: `containerapp`, `front-door`, `dns-resolver`, `chaos` (az installs them when prompted) |
| Terraform | 1.9+ | Providers: `azurerm` 4.x, `azapi` 2.x, `azuread` 3.x, `random`, `time` (downloaded by `terraform init`) |
| Git | any | to clone the repo |
| Node.js | 20+ (with npm) | Builds the Scenario Controller (`scripts/deploy-controller.ps1`). The image itself is built in ACR, so no local Docker is needed. Not needed with `-SkipController` |

> **Your default az context does not matter.** Every script passes `--subscription` explicitly (and Terraform gets
> `ARM_SUBSCRIPTION_ID`/`ARM_TENANT_ID` for its own process only), so the lab can live in a different subscription
> and tenant from the one you normally work in.

### Azure permissions

| Permission | Why |
|---|---|
| **Owner** (or Contributor + User Access Administrator) on the subscription | Creates four resource groups and role assignments for the VM identity, the SRE Agent identities and Key Vault |
| **Entra ID: create app registrations** (default user setting, or *Application Developer*) | Terraform creates the `drlab-orders-api-<s>`, `drlab-orders-client-<s>` and `drlab-scenario-controller-<s>` app registrations, client secrets and app-role assignments |
| SRE Agent preview access | The subscription must be able to create `Microsoft.App/agents` in East US 2 and Central US |

Terraform grants **you** the *SRE Agent Administrator* role on both agents (subscription Owner does not reach the
agent data plane) and *Key Vault Certificates Officer* on the lab vault.

### Quota and regional requirements

| Resource | Count | Region(s) |
|---|---|---|
| API Management Developer | 2 | East US 2, Central US |
| Container Apps environments (consumption) | 2 | East US 2, Central US |
| Application Gateway Standard_v2 + Standard public IP | 2 | East US 2, Central US |
| DNS Private Resolver (inbound endpoint) | 2 | East US 2, Central US |
| Standard_B2s VM | 1 (2 vCPU) | West US 3 |
| Azure Front Door Standard | 1 | Global |
| Azure SRE Agent | 2 | East US 2, Central US |
| Container Apps environment (consumption) + ACR Basic for the Scenario Controller | 1 + 1 | Central US |

### Tags

Every resource gets `CostControl=Ignore`, `SecurityControl=Ignore` and `lab=drlab-<suffix>`. The first two are there
so that subscription governance automation (auto-shutdown, security baselines) does not modify the lab in the middle
of a demo; remove them via the `tags` variable if your environment does not use them.

## What the script does

| Step | Action |
|---|---|
| 0 | Checks `az` and Terraform, reads the subscription and its tenant |
| 1 | Registers resource providers: `Microsoft.App`, `ApiManagement`, `Network`, `Cdn`, `KeyVault`, `OperationalInsights`, `Insights`, `Chaos`, `AlertsManagement`, `ContainerService` |
| 2 | Writes `infra/terraform/terraform.auto.tfvars.json` (subscription, tenant, prefix, feature flags) and records them in `.lab-state.json` |
| 3 | `terraform init` + `terraform apply` |
| 4 | Caches the non-sensitive Terraform outputs in `.lab-state.json` (key `tf`); secrets are never written to disk |
| 5 | Runs `scripts/configure-sre-agent.ps1 -SkipIfMissing` (prompts, subagents, skills, knowledge, scheduled task, response plan, HTTP trigger) |
| 6 | Runs `scripts/deploy-controller.ps1`. It builds the Scenario Controller, builds its image in ACR (`az acr build`, tag = content hash), rolls it out and waits for `/healthz`. Skipped with `-SkipController`. See [CONTROLLER.md](CONTROLLER.md). |

What Terraform builds, in dependency order:

1. Resource groups, VNets, subnets, NSGs and NSG rules, peerings (on-prem ↔ each region).
2. Log Analytics, App Insights, custom tables `ApiProbe_CL` / `SimulatedServiceHealth_CL`, DCE + DCR.
3. Entra app registrations, Key Vault and the self-signed TLS certificate.
4. Container Apps environments (internal) and `orders-api` in both regions.
5. **APIM in both regions** (internal VNet mode, 45–90 min), custom hostname, APIs and policies.
6. Private DNS zone `contoso.internal`, VNet links, A records, DNS Private Resolvers.
7. Application Gateways and Front Door (internet path), availability test, alert rules.
8. On-prem VM (cloud-init installs the probe, the CA certificate and systemd-resolved configuration).
9. Chaos Studio target + experiment, SRE Agents, their identities, connectors and role assignments.
10. Scenario Controller (`controller.tf`):
    - resource group `rg-<prefix>-control-cus`, ACR, Container Apps environment and container app;
    - user-assigned identity with least-privilege roles;
    - Entra sign-in app registration and Easy Auth.

### Idempotency

`deploy.ps1` can be re-run at any time: `terraform apply` converges, and the configure script updates the agent
objects in place. Terraform deliberately ignores the DNS record values and the APIM SKU, so re-running after a
failover does **not** fail you back.

## Options

| Parameter | Default | Effect |
|---|---|---|
| `-SubscriptionId` | built-in value (not yours) | Target subscription. **Always pass it** |
| `-Prefix` | `drlab` | Name prefix (`rg-<prefix>-global`, `apim-<prefix>-eus2-<suffix>` …) |
| `-SreAgentMode` | `Review` | `ReadOnly` / `Review` / `Autonomous` for both agents |
| `-SkipSreAgents` | off | No SRE Agents (`deploy_sre_agents=false`) — everything else works, scenarios run with scripts only |
| `-SkipChaos` | off | No Chaos Studio experiment; S01/S05 use an equivalent NSG rule added by script |
| `-SkipInternet` | off | No Front Door / App Gateways (saves ≈ US$399/month); internet scenarios steps are skipped |
| `-SkipSreAgentConfig` | off | Deploy the agents but do not run the configure script |
| `-SkipController` | off | No Scenario Controller web console (`deploy_controller=false`, saves ≈ US$45/month). If it was deployed before, Terraform removes it |
| `-AutoApprove` | off | `terraform apply -auto-approve` |

Other Terraform variables (edit `terraform.auto.tfvars.json` or pass `-var`): `primary_location`, `dr_location`,
`onprem_location`, `apim_sku_primary`, `apim_sku_dr`, `app_version_primary`, `vm_size`, `probe_interval_seconds`,
`agw_sku`, `frontdoor_sku`, `tags`.

| Variable | Default | Notes |
|---|---|---|
| `primary_location` / `dr_location` / `onprem_location` | `eastus2` / `centralus` / `westus3` | See [Choosing regions](#choosing-regions) |
| `apim_sku_primary` / `apim_sku_dr` | `Developer_1` | `Premium_1` for zone redundancy and an SLA (≈ $2.8k/month per unit) |
| `app_version_primary` | `1.0.0` | `APP_VERSION` of both Container Apps at deployment; S04 changes the DR one |
| `vm_size` | `Standard_B2s` | Probe VM |
| `probe_interval_seconds` | `30` | Probe timer on the VM (internal and internet call per run) |
| `agw_sku` | `Standard_v2` | `WAF_v2` also creates a WAF policy per region (OWASP 3.2, **Detection** mode) |
| `frontdoor_sku` | `Standard_AzureFrontDoor` | `Premium_AzureFrontDoor` for WAF/Private Link origins |
| `api_hostname` | `api.contoso.internal` | Internal API name and certificate subject |
| `app_image` | `mcr.microsoft.com/azurelinux/base/nodejs:24.23` | The server code is passed with `node -e`; any Node image works |
| `deploy_controller` | `true` | Scenario Controller web console ([CONTROLLER.md](CONTROLLER.md)) |
| `controller_allowed_user_object_ids` | `[]` | If set, only these users can sign in to the controller (app assignment required) |

## Timing

| Phase | Duration |
|---|---|
| Providers, networking, monitoring, identity, Key Vault | 5–8 min |
| Container Apps environments | 5–10 min |
| **API Management ×2 (parallel)** | **45–90 min** |
| DNS, resolvers, App Gateways, Front Door | 10–15 min (partly parallel with APIM) |
| VM + cloud-init | 3–5 min |
| SRE Agents + configuration | 5–10 min |
| **Total** | **60–100 min** |

Keep the terminal open. If the session is interrupted, run `./scripts/deploy.ps1` again: Terraform resumes.

## After deployment

```powershell
./scripts/validate.ps1                      # end-to-end checks of both paths, DNS, probe, alerts, agents
./scripts/call-api.ps1 -Path both -Count 5  # calls through internal (from the VM) and internet paths
```

Expected `call-api.ps1` output: `200`, `x-apim-region: East US 2`, `x-backend-region: eastus2` on both paths.

Then complete the **portal-only** SRE Agent steps printed at the end of the deployment (VNet integration of
`sre-dr-cus`, monthly agent-unit limit) — see [AZURE-SRE-AGENT-SETUP.md](AZURE-SRE-AGENT-SETUP.md). The A2A
connections are created by the configure script.

Useful links:

| What | Where |
|---|---|
| SRE Agents | https://sre.azure.com → `sre-ops-eus2`, `sre-dr-cus` |
| Probe data | Log Analytics `law-drlab-<s>` → `ApiProbe_CL` |
| Internet endpoint | `https://<frontdoor_endpoint_hostname>/orders-api/orders` (`terraform output frontdoor_endpoint_hostname`) |
| Scenario Controller | `terraform output -raw controller_url` (Entra sign-in, see [CONTROLLER.md](CONTROLLER.md)) |
| Workbook | `terraform output -raw workbook_url` (see [WORKBOOK.md](WORKBOOK.md)) |
| Lab state | `.lab-state.json` (git-ignored) |

## Choosing regions

The defaults (East US 2 primary, Central US DR, West US 3 on-prem) are a common US region pair with SRE Agent
availability. To change them set `primary_location`, `dr_location` and `onprem_location`. Keep in mind:

- the SRE Agent must be available in both regions,
- the alert rule name `dr-lab-service-health-<primary_location>` and the simulated Service Health rows follow the variable,
- the agent prompts refer to "East US 2"/"Central US" in prose; update `sre-agent/common-prompts/dr-lab-context.md`.

## Deploying into a different subscription

```powershell
az login --tenant <tenant-id>
./scripts/deploy.ps1 -SubscriptionId <subscription-id>
```

The tenant is resolved from the subscription. State is local (`infra/terraform/terraform.tfstate`); for a shared
lab configure a remote backend in `versions.tf`.

## Running multiple labs side by side

Use a different `-Prefix` **and** a separate clone (Terraform state and `.lab-state.json` are per working copy).
A random suffix keeps globally unique names (APIM, Key Vault, Front Door) apart.

## Remote state and CI/CD

State is local by default (`infra/terraform/terraform.tfstate`, git-ignored). For a shared or pipeline-driven lab,
uncomment the `backend "azurerm"` block in `versions.tf` and point it at a storage account **outside** the lab
resource groups (and ideally outside both lab regions, so a regional outage does not take the state with it).

A pipeline needs:

| Item | Value |
|---|---|
| Identity | Workload identity federation (OIDC) service principal with Owner (or Contributor + User Access Administrator) on the subscription and *Application Developer* in Entra ID |
| Environment | `ARM_SUBSCRIPTION_ID`, `ARM_TENANT_ID`, `ARM_CLIENT_ID`, `ARM_USE_OIDC=true` |
| Steps | `az login --federated-token …` → `./scripts/deploy.ps1 -SubscriptionId $env:ARM_SUBSCRIPTION_ID -AutoApprove` → `./scripts/validate.ps1` |
| SRE Agent data plane | The pipeline identity needs *SRE Agent Administrator* on both agents for `configure-sre-agent.ps1` (Terraform grants it to the deploying principal) |

Keep `-SreAgentMode Review` in pipelines; the agent mode is a human decision.

## Cleaning up

```powershell
./scripts/destroy-lab.ps1 -SubscriptionId <subscription-id>
```

| Switch | Effect |
|---|---|
| *(none)* | Asks you to type the prefix, runs `terraform destroy`, purges soft-deleted Key Vaults and APIM services whose names start with the prefix, clears the cached outputs in `.lab-state.json` |
| `-Force` | No confirmation prompt |
| `-UseAzFallback` | Skip Terraform and delete the four lab resource groups, `rg-<prefix>-control-cus` and the two Container Apps infrastructure groups with `az group delete --no-wait`. It also deletes the controller's Entra app registration and custom role. This path is also used automatically when there is no state or destroy fails |
| `-SkipPurge` | Leave soft-deleted Key Vault / APIM in place (same names cannot be reused until they are purged) |
| `-SubscriptionId`, `-Prefix` | Default to the values in `terraform.auto.tfvars.json` |

APIM deletion takes 20–40 minutes. See [COST.md](COST.md) — **destroy
the lab when you are not using it**.

## Common deployment problems

| Symptom | Cause | Fix |
|---|---|---|
| `Cannot read subscription …` | Logged in to another tenant | `az login --tenant <tenant>` |
| `Insufficient privileges to complete the operation` (azuread) | No permission to create app registrations | Ask for *Application Developer*, or deploy with an account that can |
| APIM `ActivationFailed` / NSG errors | Required APIM NSG rules missing or a policy denying them | Check Azure Policy on the subscription; rules `allow-apim-management` and `allow-azure-lb` must exist |
| APIM soft-delete conflict (`ServiceAlreadyExistsInSoftDeletedState`) | Redeploy right after destroy with the same suffix | `az apim deletedservice purge -n <name> --location <region>` or keep the suffix and wait |
| Key Vault name conflict | Vault soft-deleted | `az keyvault purge -n kv-drlab-<s>` |
| `Microsoft.App/agents` not available | Preview access / region | Deploy with `-SkipSreAgents`, or use regions where the agent is available |
| Configure script: 401/403 on the agent | SRE Agent Administrator assignment still propagating | Wait 5 minutes, `./scripts/configure-sre-agent.ps1` |
| App Gateway backend unhealthy right after deploy | APIM custom hostname/cert still binding | Wait 10 minutes; `./scripts/validate.ps1` |
| Probe rows missing | cloud-init still running / identity role not propagated | See [TROUBLESHOOTING.md](TROUBLESHOOTING.md#no-rows-in-apiprobe_cl) |
