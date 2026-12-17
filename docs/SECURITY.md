# Security

This lab is a **demo environment**. It is deliberately simplified so that it deploys in one command, costs as
little as possible and can be torn down without leftovers. This page explains what is protected, what is not, the
blast radius of the two Azure SRE Agents and the fault-injection scripts, and — most importantly — which lab
shortcuts must **not** be copied into production and what to do instead.

> **Use a dedicated, non-production subscription.** All resources are tagged `CostControl=Ignore` and
> `SecurityControl=Ignore` so that organisational cost/security automation leaves them alone during a demo. Those
> tags are an exemption, not a security control.

## Contents

- [Threat model](#threat-model)
- [Network security](#network-security)
- [Identity and access](#identity-and-access)
- [Secrets management](#secrets-management)
- [TLS certificates](#tls-certificates)
- [Blast radius: what the agents and scripts can touch](#blast-radius-what-the-agents-and-scripts-can-touch)
- [Scenario Controller](#scenario-controller)
- [Lab shortcuts vs production](#lab-shortcuts-vs-production)
- [Operational guidance](#operational-guidance)
- [Reporting a problem](#reporting-a-problem)

---

## Threat model

| Asset | Threat | Lab control | Residual risk (lab) |
|---|---|---|---|
| Orders API data | Unauthenticated access | Entra ID `validate-jwt` (audience, issuer, app role `Orders.Read`) on both gateways | Sample data only |
| Internal gateways | Direct access from the internet | APIM in **internal** VNet mode, no public gateway endpoint; NSG allows 443 only from on-prem and the App Gateway subnet | None |
| Internet origin (App Gateway public IP) | Bypass of Front Door; abuse by another Front Door tenant | NSG allows port 80 only from `AzureFrontDoor.Backend`; `orders-api` policy rejects App-Gateway-sourced calls without this profile's `X-Azure-FDID` | Bearer tokens travel in **cleartext HTTP** between the Front Door POP and the App Gateway (see [H-1](#lab-shortcuts-vs-production)) |
| Bearer tokens | Theft / replay | Short-lived Entra tokens; HTTPS client → Front Door and App Gateway → APIM | Cleartext hop above; replay possible within token lifetime |
| Private DNS `api.contoso.internal` | Malicious or accidental redirection | RBAC: only the deployer and (opt-in) the agents' identities can write; agents in Review mode; instructions forbid deletes | A compromised deployer account |
| Failover decision | False failover on noisy signal | ≥ 2 independent signals, human approval per write, missing telemetry never counts as a signal | Human approves a wrong proposal |
| Agents | Prompt injection via incident text or HTTP-trigger payload | Read-only roles by default; Review mode; no network write roles; trigger payload treated as data | An approver accepting an unexpected action |
| Telemetry | Spoofed probe rows / Service Health rows | DCR ingestion requires *Monitoring Metrics Publisher* on the DCR (VM identity + deployer only) | The deployer can inject rows (by design: S02) |
| Terraform state | Disclosure | Local state, git-ignored | State contains the client secret (also stored in Key Vault since S10, but **still in state**) and connection strings |
| `orders-client` secret in Key Vault | Read or overwrite of the credential | RBAC on the **single secret**: VM identity *Secrets User* (read), controller *Secrets Officer* (S10 inject/reset); agents only *Key Vault Reader* (metadata, never values) | The deployer and the controller can write a bad version — by design, that is S10 |
| Scenario Controller (public web app) | Anonymous use of the scenario buttons | Container Apps built-in auth with Entra ID; every route except `/healthz` redirects to sign-in. Optional user allow-list (`controller_allowed_user_object_ids`). Actions are logged with the signed-in user. Least-privilege identity ([Scenario Controller](#scenario-controller)) | Any user in the tenant can sign in unless the allow-list is set |

Out of scope: denial of service against Front Door, compromise of the deployer's workstation, supply-chain attacks on
public container images (see L11).

---

## Network security

<details open>
<summary><b>Diagram: Network security</b> (click to collapse/expand)</summary>

```mermaid
flowchart LR
  subgraph Internet
    U[Client]
    AFD[Front Door Standard<br/>HTTPS, managed cert]
  end
  subgraph EUS2["vnet-drlab-eus2 10.10.0.0/16"]
    AGW1[App Gateway<br/>NSG: 80 from AzureFrontDoor.Backend only]
    APIM1[APIM internal<br/>NSG: 443 from on-prem + AGW subnet]
    ACA1[Container Apps<br/>internal env]
  end
  subgraph CUS["vnet-drlab-cus 10.20.0.0/16"]
    AGW2[App Gateway]
    APIM2[APIM internal]
    ACA2[Container Apps]
    SRE[snet-sre-agent<br/>10.20.5.0/27]
  end
  subgraph ONP["vnet-drlab-onprem 10.0.0.0/16"]
    VM[Probe VM<br/>no public IP]
  end
  U -- HTTPS --> AFD
  AFD -- "HTTP :80 + X-Azure-FDID<br/>(lab shortcut)" --> AGW1 & AGW2
  AGW1 -- HTTPS --> APIM1 --> ACA1
  AGW2 -- HTTPS --> APIM2 --> ACA2
  VM -- "HTTPS via peering" --> APIM1 & APIM2
```

</details>

| Control | Where | Notes |
|---|---|---|
| Internal APIM | `snet-apim` both regions | No public gateway; management endpoint 3443 only from the `ApiManagement` service tag |
| APIM NSG inbound | `nsg-drlab-apim-*` | 443 from 10.0.0.0/16 (on-prem) and the regional App Gateway subnet; Azure Load Balancer; 3443 from ApiManagement |
| App Gateway NSG | `nsg-drlab-agw-*` | `allow-frontdoor-http` (AzureFrontDoor.Backend → 80); GatewayManager 65200-65535; AzureLoadBalancer |
| Front Door ID check | `orders-api` APIM policy | Requests from the App Gateway subnets must carry `X-Azure-FDID` = this profile's id, else **403**. `/health/` and `/health/deep` are exempt (needed by the probes) |
| Container Apps | Internal environments | Reachable only from inside the regional VNet (APIM) |
| On-prem VM | `snet-clients` | No public IP, no inbound rules; managed through `az vm run-command` |
| Peering | on-prem ↔ each region | Stands in for ExpressRoute/VPN; regional VNets are not peered to each other |
| Fault rules | `chaos-*`, `s05-deny-frontdoor` | Separate NSG rule resources, removed by the reset scripts |

---

## Identity and access

| Principal | Type | Roles (scope) | Purpose |
|---|---|---|---|
| Deployer | User | Owner/Contributor + User Access Administrator (subscription); Entra *Application Developer* or equivalent (owner of the lab apps); *Key Vault Certificates Officer* and *Key Vault Secrets Officer* (lab Key Vault) | Terraform, scripts; writes `orders-client-secret`; S10 inject/reset (including `CredentialRevoked`, which needs Graph rights on the app) |
| `drlab-orders-api-<s>` | Entra app | Exposes app role `Orders.Read`; identifier URI `api://<client id>` | Token audience |
| `drlab-orders-client-<s>` | Entra app + **client secret** | `Orders.Read` | Client-app probe (S10) and `scripts/call-api.ps1` (internet path) |
| VM managed identity | User-assigned | `Orders.Read`; *Monitoring Metrics Publisher* on the DCR; *Key Vault Secrets User* on the secret `orders-client-secret` only | Probes + ingestion; reads the client secret for the client-app probe (never written to disk) |
| APIM system identities | System-assigned | *Key Vault Secrets User* (or certificate get) | Custom-domain certificate |
| `sre-ops-eus2`, `sre-dr-cus` | UAMI + system identity | Reader, Monitoring Reader, Log Analytics Reader on the 4 lab RGs; *Key Vault Reader* on the lab Key Vault | Investigation; S10: secret **metadata** (versions, created, expiry, tags), never values |
| Same, after `enable-sre-remediation.ps1` | UAMI | Private DNS Zone Contributor (zone); API Management Service Contributor (DR APIM); Contributor (DR Container App; primary Container App = ops only). No Front Door write role | Approved failover steps |
| `id-drlab-controller-<s>` | User-assigned | AcrPull (controller ACR); Reader (5 lab RGs); Log Analytics Reader (workspace); Monitoring Metrics Publisher (DCR); SRE Agent Standard User (`sre-dr-cus`); custom `drlab-scenario-controller-<s>` on the resources the scenarios touch; *Key Vault Secrets Officer* on the secret `orders-client-secret` only; app role `Orders.Read` | Scenario Controller ([below](#scenario-controller)); S10 `BadRotation` / `Expiring` inject and reset |
| `drlab-scenario-controller-<s>` | Entra app + **client secret** | Graph `User.Read` (sign-in only) | Easy Auth sign-in for the controller |

Principles:

- **Read-only by default.** Write roles are opt-in, narrowly scoped and removable (`-Remove`).
- **No network write** for the agents: they must fail over *around* an outage, never "fix" it by deleting a fault NSG
  rule or re-enabling a peering.
- **Review mode** for both agents: every write is proposed with the exact command, blast radius and rollback, and waits
  for approval. Autonomous mode is not recommended for routing changes.
- **A2A is read-only by instruction**: the agents may ask each other questions; incoming A2A requests never trigger
  writes.

---

## Secrets management

| Secret | Where it exists | How it is handled | Production |
|---|---|---|---|
| Client secret of `drlab-orders-client-<s>` | Entra, **Key Vault** (`orders-client-secret`, expiry = Entra end date), Terraform state, Terraform output (sensitive) | Written to Key Vault by Terraform; the client-app probe reads the newest version on every run (VM identity, never on disk); `call-api.ps1` still reads it from `terraform output`; never printed. **Still in Terraform state** — Key Vault is an additional copy, not a replacement | Certificate credential or workload identity federation; if a secret is unavoidable, create it outside Terraform so it never lands in state |
| TLS private key (`api.contoso.internal`) | Key Vault | Generated in Key Vault, never exported; APIM reads it with its identity | Enterprise/private CA issued, auto-renewed |
| App Insights connection string | Terraform state, Container App env | Not a secret in the strict sense, but treat as sensitive | Key Vault reference / managed identity auth |
| API tokens | Memory only | IMDS (VM) or client credentials; never written to disk or logs | Same |
| HTTP trigger URL/token | SRE Agent, `.lab-state.json` (trigger id only) | Called with the deployer's Entra token | Store in the ITSM credential store |
| Client secret of `drlab-scenario-controller-<s>` | Entra, Terraform state, Container App secret `microsoft-provider-authentication-secret` | Created by Terraform, used only by Easy Auth; the app code never sees it | Federated identity credential for Easy Auth (managed identity as client assertion) |

`.gitignore` excludes `*.tfstate*`, `*.tfplan`, `tfplan`, `apply.log`, `*.tfvars` (except examples),
`terraform.auto.tfvars.json`, `.lab-state.json`, `*.pfx` and `*.pem`. The agents' instructions require redacting
tokens, keys and secrets as `***`.

---

## TLS certificates

| Hop | Certificate | Lab | Production |
|---|---|---|---|
| Client → Front Door | Microsoft-managed (`*.azurefd.net`) | ✓ | Custom domain + managed or BYO cert |
| Front Door → App Gateway | **none (HTTP 80)** | Lab shortcut | HTTPS listener with a public certificate, `certificate_name_check_enabled = true` |
| App Gateway → APIM | Self-signed `CN=api.contoso.internal` from Key Vault, trusted root on the App Gateway | ✓ | Enterprise/private CA |
| On-prem → APIM | Same self-signed cert; VM trusts its PEM (`/etc/ssl/lab/ca.pem`) | ✓ | Enterprise CA trusted by all clients |

**Certificate renewal trap (M1).** The lab pins the *leaf* certificate as the trusted root on the App Gateways and the
VM. Key Vault auto-renews the self-signed certificate (around month 11 of a 12-month validity); APIM picks up the new
version within 4 hours, but the App Gateways and clients still trust the old leaf → **both regions fail at the same
time**, which no regional failover can fix. Production: issue the gateway certificate from a private root CA and
distribute the **root**, so renewals are transparent. The DR readiness task warns from 30 days before expiry.

---

## Blast radius: what the agents and scripts can touch

| Actor | Can | Cannot |
|---|---|---|
| `sre-dr-cus` (default) | Read everything in the 4 lab RGs; query Log Analytics; run read-only `az` | Any write |
| `sre-dr-cus` (+ remediation) | Update the `api` A record; scale the DR Container App; change the DR APIM SKU | Front Door (read-only), delete DNS records/zones/links (instructions), NSGs, peerings, App Gateways, primary resources |
| `sre-ops-eus2` (+ remediation) | Scale/update the primary and DR Container Apps; DNS record update; DR APIM | Front Door, network |
| Scenario scripts | Add/remove the named fault NSG rules; toggle on-prem↔primary peerings; ingest simulated rows; change DR `APP_VERSION`; call the HTTP trigger; S10: write tagged versions of `orders-client-secret`, delete/re-create the `orders-client` credential (deployer's Graph rights) | Anything outside the lab RGs and the lab Entra apps |
| Scenario Controller | The same writes as the scenario scripts (fault NSG rules, peerings, Chaos start/cancel, DNS `api` record, Front Door origins, DR and primary orders-api, primary APIM `getOrder` operation policy, on-prem VM run command for the load generator) through a custom role assigned only on those resources; ingest simulated rows; fire the HTTP trigger; write versions of the one Key Vault secret `orders-client-secret` (S10) | APIM SKU/scale/settings (only operation policies on the primary APIM), other Key Vault secrets and certificates, Entra app credentials (no Graph rights — S10 `CredentialRevoked` is CLI-only), agent configuration, anything outside the lab resources |
| `destroy-lab.ps1` | Delete the 4 lab RGs and `rg-<prefix>-control-cus`, the Entra apps and the controller custom role, purge soft-deleted Key Vault/APIM | Other resources (it matches the lab prefix/suffix only) |

Every Azure write the agents make shows up in the Activity Log under their managed identity.

---

## Scenario Controller

The [Scenario Controller](CONTROLLER.md) is the lab's only public web application. It is designed so that signing in
is the only way in and its identity can do no more than the scenario scripts.

| Control | Implementation |
|---|---|
| Authentication | Container Apps built-in auth (Easy Auth) with Microsoft Entra ID, `unauthenticatedClientAction = RedirectToLoginPage`. Unauthenticated `/` and `/api/*` return 302 to `login.microsoftonline.com`. Single-tenant app registration, v2 issuer, HTTPS only. |
| Authorisation | Any user in the tenant by default. Set `controller_allowed_user_object_ids` to require app assignment and allow only listed users. |
| Anonymous surface | `/healthz` only: health booleans, the names of failing sources and the probe mode; no lab data. |
| Azure access | User-assigned identity, no secrets in the app. Reads are scoped to the lab RGs. Writes use the custom role `drlab-scenario-controller-<s>`, assigned only on the DNS zone, Front Door profile, DR and primary orders-api and their environments, the primary APIM (operation policies only), the on-prem VM (run command), the two primary NSGs, the primary and on-prem VNets, and the Chaos experiment. The only subscription-scope grant is the single-action, read-only custom role `drlab-scenario-controller-compute-ops-read-<s>` (`Microsoft.Compute/locations/operations/read`), which ARM requires to read the result of the asynchronous VM run command (S06–S08 load generator). The in-region monitor (`GET /api/inregion`) is read-only and needs **no extra role**: alert rules and alerts come from *Reader* on `rg-<prefix>-global`, `ApiManagementGatewayLogs` from *Log Analytics Reader* on the workspace, and the orders-api revisions and the `getOrder` policy from *Reader* and the existing custom-role read actions. S10 adds one data-plane grant: *Key Vault Secrets Officer* scoped to the single secret `orders-client-secret`, so the controller can write and restore its versions (`BadRotation`, `Expiring`); it has no Microsoft Graph permission, so it cannot touch the Entra credential. |
| State | The controller stores no scenario state. Resets derive the baseline from Azure (revision history, operation policy, the newest untagged Key Vault version), so a restart cannot leave a fault behind or restore a stale value. |
| Guard rails | Confirmation dialog on every action; one action at a time; manual failover/failback labelled as the fallback to the agents; failback refuses to run while East US 2 has active faults; no APIM SKU change from the UI. |
| Audit | Every action is written to the container log (Log Analytics) with the signed-in user. Azure writes appear in the Activity Log under the controller identity, labelled *Scenario Controller* on its own timeline. |
| Supply chain | Image built from this repository in the lab's own ACR (`az acr build`), pulled with the managed identity (no admin user). |

**Production:**

- Restrict sign-in to a group or use app assignment.
- Put the app behind Private Link or an IP restriction.
- Replace the Easy Auth client secret with a federated credential.
- Require PIM activation for the users who can run fault injection.

---

## Lab shortcuts vs production

The table summarises every place where the lab deliberately differs from what you should run in production. The
numbered items below give the detail.

| # | Area | Lab | Production |
|---|---|---|---|
| H-1 | Front Door → origin | HTTP 80, bearer tokens in cleartext, `AzureFrontDoor.Backend` tag (all tenants) + `X-Azure-FDID` policy check | HTTPS listener with a public cert, `HttpsOnly` forwarding, origin name check, **WAF_v2** with an `X-Azure-FDID` custom rule |
| H-2 | Failback | Internal path: deliberate, approved DNS swap. Internet path: automatic Front Door failback (≈ 1 min); stateless API tolerates both regions serving briefly | Coordinate failback across all paths when data is region-pinned: probe-driven pin or `failover.ps1 -ForceFrontDoor` |
| L-1 | APIM NSG outbound | Default outbound rules | Explicit outbound rules when a deny-all or UDR to a firewall is used |
| L-2 | APIM topology | Two standalone **Developer** instances (no SLA, 1 unit), optional promotion to Premium | Premium **multi-region**, or two warm standalone Premium instances with APIOps |
| L-3 | Zones | AGW + public IPs zone-redundant by platform default; APIM and Container Apps not | Zone-redundant APIM (Premium) and Container Apps |
| L-4 | WAF | None (App Gateway Standard_v2, Front Door Standard) | AGW WAF_v2 Prevention (DRS 2.1 + bot), Front Door Premium managed rules |
| L-5 | Global RG / LAW | In Central US (the DR region) | Third region, or per-region workspaces with alerts in both |
| L-6 | DNS cutover | TTL 30 s, one Linux client | Real RTO is minutes: OS/forwarder caches and pooled connections |
| L-7 | On-prem connectivity | VNet peering | ExpressRoute/VPN to **both** regions, resolver subnets advertised on both |
| L-8 | Key Vault | Public network, no purge protection | Purge protection, private endpoints in both regions |
| L-9 | Outbound internet | Default outbound access | NAT Gateway or firewall/UDR |
| L-10 | Entra / API policy | Client secret; no rate limit; default timeouts | Certificate or federated credential; `rate-limit-by-key`; `forward-request` timeout + `retry` |
| L-11 | Images | Floating public tag | Pin by digest; ACR with geo-replication |
| L-12 | Terraform state | Local | Remote backend in GRS / third-region storage |
| L-13 | Health endpoints | Anonymous `/health/` returns gateway name and region | Return a status code only |
| L-14 | Chaos | Experiment lives in East US 2 | Expected; a real outage makes it unavailable too |
| M-1 | Certificates | Self-signed leaf pinned as trusted root | Private root CA, distribute the root |
| — | Agent mode | Review | Review for routing changes; Autonomous only for read-only/verify tasks |

### H-1 · HTTPS and origin lock-down between Front Door and App Gateway

The lab sends `Authorization: Bearer …` over **HTTP** from the Front Door POP to the App Gateway public IP — the
token crosses the public internet unencrypted. The `AzureFrontDoor.Backend` service tag covers **every** Front Door
profile of every tenant, so the NSG alone does not stop someone else's Front Door from reaching your origin. The lab
mitigates the second issue with an APIM policy that checks `X-Azure-FDID`; it does not mitigate the first.

Production:

```hcl
# App Gateway: HTTPS listener with a public certificate from Key Vault (App Gateway UAMI with Key Vault Secrets User)
frontend_port   { name = "https"  port = 443 }
ssl_certificate { name = "public" key_vault_secret_id = azurerm_key_vault_certificate.public_api.versionless_secret_id }
http_listener {
  name = "https"  frontend_ip_configuration_name = "public"  frontend_port_name = "https"
  protocol = "Https"  ssl_certificate_name = "public"
}
# Front Door
forwarding_protocol            = "HttpsOnly"   # route
certificate_name_check_enabled = true          # origin
# NSG: allow 443 (not 80) from AzureFrontDoor.Backend
```

```hcl
# WAF_v2 policy on the App Gateway: only YOUR Front Door profile
custom_rules {
  name = "AllowOnlyOurFrontDoor"  priority = 1  rule_type = "MatchRule"  action = "Block"
  match_conditions {
    match_variables { variable_name = "RequestHeaders"  selector = "X-Azure-FDID" }
    operator = "Equal"  negation_condition = true
    match_values = [azurerm_cdn_frontdoor_profile.lab[0].resource_guid]
  }
}
policy_settings { enabled = true  mode = "Prevention" }
```

Keep the APIM `X-Azure-FDID` check as defence in depth.

### H-2 · Failback: internal deliberate, internet automatic

The internal path fails back only through a deliberate, approved DNS swap once the primary has been healthy for 15
minutes. The internet path fails back on its own: Front Door priority routing returns traffic to `agw-eus2` as soon as
its deep probe is healthy again (≈ 1 min in rehearsal; the configured 10-minute restore delay did not hold it back).
The runbook does not disable the origin, because origin enable/disable is a configuration change that took ≈ 12 minutes
to propagate and caused a flap (see [ARCHITECTURE.md](ARCHITECTURE.md#failover-and-failback)).

The trade-off: for a while, internet clients reach East US 2 while `api.contoso.internal` still points at Central US —
two regions serving live traffic. Harmless for this stateless sample, a data-consistency risk for an application with
region-pinned writable data. For such workloads:

- pin the internet path deliberately with `scripts/failover.ps1 -ForceFrontDoor` (disables `agw-eus2`; allow 3–20 min
  each way), and let `scripts/failback.ps1` re-enable it after DNS is back on the primary, or
- use a probe-driven pin, such as a flag that makes the primary's `/health/deep` return 503 until failback, which
  takes effect in about a minute.

Terraform ignores `enabled`/`priority` on the origins so an apply does not undo a manual pin.

### L-1 · Explicit APIM outbound NSG rules

When the APIM subnet has a deny-all outbound rule or a UDR to a firewall (typical in production), add explicit
outbound rules for the stv2 dependencies:

| Destination service tag | Ports | Why |
|---|---|---|
| `Storage` | 443 | Configuration, logs |
| `Sql` | 1433 | Internal configuration store |
| `AzureKeyVault` | 443 | Certificates / named values |
| `AzureMonitor` | 1886, 443 | Diagnostics, metrics |
| `AzureActiveDirectory` | 443 | `validate-jwt` OpenID configuration |
| Backend subnet (Container Apps) | 443 | API backends |

Premium with more than one unit also needs intra-subnet TCP 4290 and 6381–6383 (covered by the default
`AllowVnetInBound` unless you add a deny-all).

### L-2 · APIM topology

Two standalone Developer instances keep the lab cheap and make each region a fully independent failure domain, but
Developer has no SLA, one unit and no zones. Promoting Developer → Premium during a regional event takes 30–60+
minutes, causes downtime on that instance and competes for capacity in the paired region with every other customer
failing over. Production options:

1. **APIM Premium multi-region** — one control plane, gateways in both regions (≥ 2 zone-redundant units each),
   built-in regional gateway failover via regional endpoints + Front Door/Traffic Manager. The **management plane
   stays in the primary region**: during its outage you cannot change configuration.
2. **Two standalone Premium instances** (warm) with configuration synchronised by APIOps — the lab's model at
   production SKU; fully independent control planes.

See [COST.md](COST.md#production-deltas) for the price of each option.

### L-3 · Zone redundancy

App Gateway v2: omit the zone list (zone-redundant by platform default) and set `min_capacity ≥ 2` for warm capacity;
Standard public IPs: leave unpinned (zone-redundant by default — never pin to one zone); APIM Premium `zones` with
`capacity ≥ 2`; Container Apps environment `zone_redundancy_enabled = true` (needs a /23 or larger subnet and must be
set at creation); DNS Private Resolver is zone-resilient by default. Zones protect against datacentre loss — regional
failover is for region loss; you need both.

### L-4 · Web Application Firewall

App Gateway **WAF_v2** in Prevention mode with the Microsoft Default Rule Set 2.1 and bot protection, and/or Front Door
**Premium** managed rules (Standard supports custom rules such as rate limits only).

### L-5 · Where monitoring and the control plane live

The lab puts the global resource group (private DNS zone, Log Analytics, alerts, Front Door) in Central US so it
survives an East US 2 loss. A **Central US** loss would then blind monitoring and block the DNS edit needed for
failback. Production: a third region for shared monitoring/control resources, or a workspace per region with
alerts in both. (Private DNS zones and Front Door are global services; their resource-group region only holds
metadata.)

### L-6 · DNS TTL is not the cutover time

The `api` record has TTL 30 s, but real clients take longer:

- On-prem DNS servers may enforce a minimum TTL or cache negative answers (Windows DNS `MaxCacheTtl`); a Windows
  conditional forwarder waits 5 s per unresponsive forwarder — list the resolver inbound IPs of **both** regions.
- HTTP clients keep pooled keep-alive connections to the old IP: set .NET `SocketsHttpHandler.PooledConnectionLifetime`,
  Java `networkaddress.cache.ttl` (infinite with a SecurityManager) and API-client pool lifetimes to **≤ 60 s**.
- `systemd-resolved` sticks to the server that last answered until it fails.

Document the realistic RTO for the internal path in **minutes**, and test it with your real client estate.

### L-7 · Real on-prem resolver path

Production uses ExpressRoute/VPN to **both** regions. Advertise the resolver inbound subnets (10.x.4.0/28) on both
circuits, make sure the hub firewall does not drop DNS to them, and consider DNS forwarding rulesets with outbound
endpoints for Azure → on-prem name resolution.

### L-8 · Key Vault

`purge_protection_enabled = true`, public network access disabled, private endpoints in **both** regions with the
trusted-services bypass. APIM refreshes certificates every 4 hours and must reach Key Vault from either region.

### L-9 · Outbound internet access

The lab subnets use default outbound access. It is being retired for new VNets; production should use a NAT Gateway
or a firewall with UDRs.

### L-10 · Entra ID and API policy

- Replace the client secret with a certificate credential or workload identity federation.
- If a secret must stay: keep it in Key Vault only (not in IaC state), rotate **with overlap** (add the new credential,
  update consumers, then remove the old one), alert on Key Vault `SecretNearExpiry` Event Grid events, stream Entra
  sign-in logs (`AADServicePrincipalSignInLogs`) to Log Analytics, and grant the ops agent Graph
  `Application.Read.All` so it can see credential end dates. See [scenario 10](scenarios/10-app-identity-failure.md#production-guidance).
- Add per-caller throttling: `validate-jwt … output-token-variable-name="jwt"` + `rate-limit-by-key` on the `appid` claim.
- Add `forward-request timeout` and a `retry` on 5xx in the API policy.

### L-11 · Images

Pin container images by digest and serve them from an Azure Container Registry geo-replicated to both regions, so a
failover never depends on a single registry region or a mutable tag.

### L-12 · Terraform state

Use a remote backend in a storage account with GRS (or in a third region) so the state survives a regional outage.
Never commit `terraform.tfstate`, `tfplan` or `apply.log` — they contain the client secret and connection strings.
Storing the client secret in Key Vault (S10) does not remove it from state: Terraform creates both the Entra
credential and the vault secret, so the value is in state twice.

### L-13 · Health endpoints

`/health/` and `/health/deep` are anonymous because Front Door and App Gateway probes cannot authenticate. They return
the gateway name and region, which is useful for the demo but discloses topology. Production: return only a status
code, and keep `certificate_name_check_enabled = true` once the origin is HTTPS.

### L-14 · Chaos experiment location

The Chaos Studio experiment lives in East US 2 because it injects into East US 2. In a real East US 2 outage the
experiment resource is unavailable too — expected and harmless.

---

## Operational guidance

- Run in a **dedicated subscription**; destroy the lab when idle (`./scripts/destroy-lab.ps1`) — the agents bill
  until deleted.
- Grant remediation roles only for the demo (`./scripts/enable-sre-remediation.ps1`) and revoke afterwards (`-Remove`).
- Keep both agents in **Review** mode. Review the Activity Log for writes by the agent identities after each demo.
- Do not paste real incident data, customer names or credentials into the agents or the HTTP trigger.
- Rotate or delete the client secret after the lab (`destroy-lab.ps1` removes the Entra apps and the Key Vault).
- After S10, run its `reset.ps1` (or check that the newest `orders-client-secret` version has no `lab-scenario` tag).

## Reporting a problem

This is a sample. If you find a security issue in the lab code, open an issue in the repository **without** exploit
details or secrets, or contact the maintainers privately.
