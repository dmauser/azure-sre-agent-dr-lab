/**
 * Controller configuration. In Azure every value is injected as an environment
 * variable by infra/terraform/controller.tf. For local development point
 * LAB_OUTPUTS_FILE at the output of `terraform output -json` and the same
 * settings are read from the Terraform outputs instead.
 */

import { readFileSync } from 'node:fs';

type Outputs = Record<string, { value: unknown }>;

function loadOutputs(): Outputs {
  const file = process.env.LAB_OUTPUTS_FILE;
  if (!file) return {};
  try {
    return JSON.parse(readFileSync(file, 'utf8')) as Outputs;
  } catch {
    return {};
  }
}

const outputs = loadOutputs();

function setting(envName: string, outputName?: string, fallback = ''): string {
  const fromEnv = process.env[envName];
  if (fromEnv !== undefined && fromEnv !== '') return fromEnv;
  if (outputName) {
    const v = outputs[outputName]?.value;
    if (typeof v === 'string' && v) return v;
  }
  return fallback;
}

function num(envName: string, fallback: number): number {
  const n = Number(process.env[envName]);
  return Number.isFinite(n) && n > 0 ? n : fallback;
}

/** Principal object id -> friendly actor label, used to say who changed what in the activity log. */
function actors(): Record<string, string> {
  const map: Record<string, string> = {};
  const add = (id: string, label: string) => {
    if (id) map[id.toLowerCase()] = label;
  };
  try {
    const fromEnv = JSON.parse(process.env.ACTORS_JSON ?? '{}') as Record<string, string>;
    for (const [id, label] of Object.entries(fromEnv)) add(id, label);
  } catch {
    /* ignore malformed ACTORS_JSON */
  }
  add(setting('SRE_DR_PRINCIPAL_ID', 'sre_dr_principal_id'), 'SRE Agent sre-dr-cus');
  add(setting('SRE_DR_SYSTEM_PRINCIPAL_ID', 'sre_dr_system_principal_id'), 'SRE Agent sre-dr-cus');
  add(setting('SRE_OPS_PRINCIPAL_ID', 'sre_ops_principal_id'), 'SRE Agent sre-ops-eus2');
  add(setting('SRE_OPS_SYSTEM_PRINCIPAL_ID', 'sre_ops_system_principal_id'), 'SRE Agent sre-ops-eus2');
  add(setting('CONTROLLER_PRINCIPAL_ID'), 'Scenario Controller');
  add(setting('CHAOS_PRINCIPAL_ID'), 'Chaos Studio');
  return map;
}

export const config = {
  port: num('PORT', 8080),
  subscriptionId: setting('AZURE_SUBSCRIPTION_ID', 'subscription_id'),
  tenantId: setting('AZURE_TENANT_ID', 'tenant_id'),
  prefix: setting('LAB_PREFIX', 'prefix', 'drlab'),

  rgGlobal: setting('RG_GLOBAL', 'rg_global'),
  rgPrimary: setting('RG_PRIMARY', 'rg_primary'),
  rgDr: setting('RG_DR', 'rg_dr'),
  rgOnprem: setting('RG_ONPREM', 'rg_onprem'),

  apiHostname: setting('API_HOSTNAME', 'api_hostname', 'api.contoso.internal'),
  dnsZone: setting('DNS_ZONE', 'dns_zone_name', 'contoso.internal'),
  dnsRecord: setting('DNS_RECORD', 'dns_record_name', 'api'),
  primaryIp: setting('APIM_PRIMARY_IP', 'apim_primary_private_ip'),
  drIp: setting('APIM_DR_IP', 'apim_dr_private_ip'),
  apimPrimary: setting('APIM_PRIMARY_NAME', 'apim_primary_name'),
  apimDr: setting('APIM_DR_NAME', 'apim_dr_name'),
  apimPrimaryNsg: setting('APIM_PRIMARY_NSG', 'apim_primary_nsg'),
  agwPrimaryNsg: setting('AGW_PRIMARY_NSG', 'agw_primary_nsg'),

  appName: setting('ACA_APP_NAME', 'aca_app_name', 'orders-api'),
  /** Image both regions are deployed with (Terraform var.app_image): parity evidence when the primary ARM plane is down. */
  expectedAppImage: setting('EXPECTED_APP_IMAGE'),
  apimApiId: setting('APIM_API_ID', undefined, 'orders-api'),
  apimThrottledOperation: setting('APIM_THROTTLED_OPERATION', undefined, 'getOrder'),
  appAlertPrefix: 'app-lab-',
  drAlertPrefix: 'dr-lab-',

  afdProfile: setting('AFD_PROFILE', 'frontdoor_profile_name'),
  afdOriginGroup: setting('AFD_ORIGIN_GROUP', 'frontdoor_origin_group_name', 'og-apim'),
  afdHostname: setting('AFD_HOSTNAME', 'frontdoor_endpoint_hostname'),
  afdPrimaryOrigin: setting('AFD_PRIMARY_ORIGIN', undefined, 'agw-eus2'),
  afdDrOrigin: setting('AFD_DR_ORIGIN', undefined, 'agw-cus'),

  chaosExperimentId: setting('CHAOS_EXPERIMENT_ID', 'chaos_experiment_id'),
  chaosRuleName: 'chaos-deny-apim-clients',
  frontDoorDenyRuleName: 's05-deny-frontdoor',
  onpremCidr: '10.0.0.0/16',
  primaryAgwSubnet: '10.10.6.0/24',

  lawCustomerId: setting('LAW_CUSTOMER_ID', 'law_customer_id'),
  lawId: setting('LAW_ID', 'law_id'),
  appInsightsId: setting('APPINSIGHTS_ID', 'appinsights_id'),
  dceEndpoint: setting('DCE_ENDPOINT', 'dce_ingest_endpoint'),
  dcrImmutableId: setting('DCR_IMMUTABLE_ID', 'dcr_immutable_id'),

  onpremVm: setting('ONPREM_VM_NAME', 'onprem_vm_name'),
  onpremVnet: setting('ONPREM_VNET', 'onprem_vnet_name'),
  primaryVnet: setting('PRIMARY_VNET', 'primary_vnet_name'),
  peeringOnpremToPrimary: setting('PEERING_ONPREM_TO_PRIMARY', 'peering_onprem_to_primary'),
  peeringPrimaryToOnprem: setting('PEERING_PRIMARY_TO_ONPREM', 'peering_primary_to_onprem'),

  apiAudience: setting('API_AUDIENCE', 'api_audience'),

  /** S10: the orders-client secret in Key Vault (data plane on that one secret: Key Vault Secrets Officer). */
  keyVaultName: setting('KEY_VAULT_NAME', 'key_vault_name'),
  clientSecretName: setting('CLIENT_SECRET_NAME', 'client_secret_kv_name', 'orders-client-secret'),
  clientAppId: setting('CLIENT_APP_ID', 'client_app_id'),
  keyVaultApiVersion: '7.4',

  sreDrAgentName: setting('SRE_DR_AGENT_NAME', 'sre_dr_agent_name', 'sre-dr-cus'),
  sreOpsAgentName: setting('SRE_OPS_AGENT_NAME', 'sre_ops_agent_name', 'sre-ops-eus2'),
  sreDrEndpoint: setting('SRE_DR_ENDPOINT', 'sre_dr_agent_endpoint'),
  sreTokenResource: setting('SRE_TOKEN_RESOURCE', undefined, 'https://azuresre.ai'),
  sreTriggerName: setting('SRE_TRIGGER_NAME', undefined, 'major-incident-p1'),
  srePortalUrl: setting('SRE_PORTAL_URL', undefined, 'https://sre.azure.com'),

  workbookUrl: setting('WORKBOOK_URL', 'workbook_url'),
  actors: actors(),
  controllerPrincipalId: setting('CONTROLLER_PRINCIPAL_ID').toLowerCase(),

  /** How far back the runbook tracker and the timeline look for the current episode. */
  lookbackHours: num('LOOKBACK_HOURS', 6),
  rtoTargetMinutes: num('RTO_TARGET_MINUTES', 15),
  stabilityMinutes: num('STABILITY_MINUTES', 15),
  armPollSeconds: num('ARM_POLL_SECONDS', 15),
  slowPollSeconds: num('SLOW_POLL_SECONDS', 45),
  probeIntervalSeconds: num('PROBE_INTERVAL_SECONDS', 10),

  apiVersions: {
    dns: '2024-06-01',
    cdn: '2024-02-01',
    app: '2024-03-01',
    apim: '2022-08-01',
    chaos: '2024-01-01',
    network: '2024-05-01',
    alerts: '2019-05-05-preview',
    activity: '2015-04-01',
    metrics: '2023-10-01',
    workbooks: '2022-04-01',
    compute: '2024-07-01',
  },
};

export const sub = () => `/subscriptions/${config.subscriptionId}`;
export const rgPath = (rg: string) => `${sub()}/resourceGroups/${rg}`;

export const ids = {
  dnsRecord: () =>
    `${rgPath(config.rgGlobal)}/providers/Microsoft.Network/privateDnsZones/${config.dnsZone}/A/${config.dnsRecord}`,
  afdProfile: () => `${rgPath(config.rgGlobal)}/providers/Microsoft.Cdn/profiles/${config.afdProfile}`,
  afdOrigins: () => `${ids.afdProfile()}/originGroups/${config.afdOriginGroup}/origins`,
  app: (rg: string) => `${rgPath(rg)}/providers/Microsoft.App/containerApps/${config.appName}`,
  apim: (rg: string, name: string) => `${rgPath(rg)}/providers/Microsoft.ApiManagement/service/${name}`,
  nsg: (rg: string, name: string) => `${rgPath(rg)}/providers/Microsoft.Network/networkSecurityGroups/${name}`,
  peering: (rg: string, vnet: string, name: string) =>
    `${rgPath(rg)}/providers/Microsoft.Network/virtualNetworks/${vnet}/virtualNetworkPeerings/${name}`,
  vm: () => `${rgPath(config.rgOnprem)}/providers/Microsoft.Compute/virtualMachines/${config.onpremVm}`,
};

export const regionOf = (apimRegion: string | undefined): 'primary' | 'dr' | undefined => {
  const r = (apimRegion ?? '').toLowerCase().replace(/\s/g, '');
  if (r.includes('eastus2')) return 'primary';
  if (r.includes('centralus')) return 'dr';
  return undefined;
};
