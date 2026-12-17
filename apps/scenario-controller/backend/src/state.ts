/**
 * Reads the live lab state from Azure Resource Manager: private DNS, Front Door
 * origins, both orders-api Container Apps, both APIM gateways, Chaos Studio,
 * fault markers (NSG deny rules, peerings) and Azure Monitor alerts.
 */

import { arm, armList } from './azure.js';
import { config, ids, rgPath, sub } from './config.js';
import type { AlertItem, ApimState, AppState, ChaosExecution, Faults, OriginState } from './types.js';

const v = config.apiVersions;

/** Normalises ARM timestamps (some carry a local offset) to UTC ISO so they sort as strings. */
const toIso = (t: string | undefined) => (t && !Number.isNaN(Date.parse(t)) ? new Date(t).toISOString() : undefined);

export async function readDns(): Promise<{ ip: string; ttl?: number }> {
  const r = await arm<{ properties?: { aRecords?: { ipv4Address: string }[]; ttl?: number } }>(
    'GET',
    `${ids.dnsRecord()}?api-version=${v.dns}`,
  );
  return { ip: r.body?.properties?.aRecords?.[0]?.ipv4Address ?? '', ttl: r.body?.properties?.ttl };
}

export async function setDns(ip: string): Promise<void> {
  await arm('PATCH', `${ids.dnsRecord()}?api-version=${v.dns}`, { properties: { aRecords: [{ ipv4Address: ip }] } });
}

/** Every address on the record plus its etag, for a conditional (If-Match) cutover. */
export async function readDnsRecord(): Promise<{ ips: string[]; ttl?: number; etag?: string }> {
  const r = await arm<{ etag?: string; properties?: { aRecords?: { ipv4Address: string }[]; ttl?: number } }>(
    'GET',
    `${ids.dnsRecord()}?api-version=${v.dns}`,
  );
  if (r.status === 404) return { ips: [] };
  return {
    ips: (r.body?.properties?.aRecords ?? []).map((a) => a.ipv4Address),
    ttl: r.body?.properties?.ttl,
    etag: r.body?.etag ?? r.headers.get('etag') ?? undefined,
  };
}

/** PATCH only aRecords (TTL and metadata are preserved); fails with HTTP 412 if the record changed since `etag`. */
export async function setDnsIfMatch(ip: string, etag: string): Promise<void> {
  await arm('PATCH', `${ids.dnsRecord()}?api-version=${v.dns}`, { properties: { aRecords: [{ ipv4Address: ip }] } }, { 'If-Match': etag });
}

interface OriginResource {
  name: string;
  properties: { enabledState: string; priority: number; hostName: string };
}

export async function readOrigins(): Promise<OriginState[]> {
  if (!config.afdProfile) return [];
  const list = await armList<OriginResource>(`${ids.afdOrigins()}?api-version=${v.cdn}`);
  return list
    .map((o) => ({
      name: o.name,
      region: (o.name === config.afdDrOrigin ? 'dr' : 'primary') as OriginState['region'],
      enabledState: o.properties.enabledState,
      priority: o.properties.priority,
      host: o.properties.hostName,
    }))
    .sort((a, b) => a.priority - b.priority);
}

export async function setOriginState(origin: string, state: 'Enabled' | 'Disabled'): Promise<void> {
  await arm('PATCH', `${ids.afdOrigins()}/${origin}?api-version=${v.cdn}`, { properties: { enabledState: state } });
}

/** Front Door OriginHealthPercentage per origin over the last 15 minutes (latest non-empty 5-min bucket). */
export async function readOriginHealth(): Promise<Record<string, number | null>> {
  if (!config.afdProfile) return {};
  const end = new Date();
  const start = new Date(end.getTime() - 15 * 60_000);
  const timespan = `${start.toISOString()}/${end.toISOString()}`;
  const r = await arm<{
    value?: { timeseries?: { metadatavalues?: { value: string }[]; data?: { average?: number }[] }[] }[];
  }>(
    'GET',
    `${ids.afdProfile()}/providers/Microsoft.Insights/metrics?api-version=${v.metrics}&metricnames=OriginHealthPercentage&aggregation=Average&interval=PT5M&timespan=${encodeURIComponent(timespan)}&$filter=${encodeURIComponent("Origin eq '*'")}`,
  );
  const result: Record<string, number | null> = {};
  for (const ts of r.body?.value?.[0]?.timeseries ?? []) {
    const label = ts.metadatavalues?.[0]?.value ?? 'all';
    const points = (ts.data ?? []).filter((d) => typeof d.average === 'number');
    const last = points[points.length - 1];
    // The metric dimension is the origin host name (or origin name) depending on the SKU version.
    result[label] = last?.average !== undefined ? Math.round(last.average * 10) / 10 : null;
  }
  return result;
}

interface ContainerAppResource {
  properties: {
    provisioningState: string;
    runningStatus?: string;
    latestReadyRevisionName?: string;
    latestRevisionName?: string;
    managedEnvironmentId?: string;
    environmentId?: string;
    template: {
      containers: { name: string; image?: string; env?: { name: string; value?: string; secretRef?: string }[] }[];
      scale?: { minReplicas?: number; maxReplicas?: number };
    } & Record<string, unknown>;
  };
}

export async function getApp(rg: string): Promise<ContainerAppResource | undefined> {
  const r = await arm<ContainerAppResource>('GET', `${ids.app(rg)}?api-version=${v.app}`);
  return r.status === 404 ? undefined : r.body;
}

export async function readApp(rg: string): Promise<AppState | undefined> {
  const app = await getApp(rg);
  if (!app) return undefined;
  const p = app.properties;
  let runningReplicas = 0;
  if (p.latestReadyRevisionName) {
    const rev = await arm<{ properties?: { replicas?: number; runningState?: string } }>(
      'GET',
      `${ids.app(rg)}/revisions/${p.latestReadyRevisionName}?api-version=${v.app}`,
    );
    const state = rev.body?.properties?.runningState ?? '';
    runningReplicas = /running/i.test(state) ? (rev.body?.properties?.replicas ?? 0) : 0;
  }
  return {
    minReplicas: p.template.scale?.minReplicas ?? 0,
    maxReplicas: p.template.scale?.maxReplicas ?? 0,
    runningReplicas,
    latestReadyRevision: p.latestReadyRevisionName ?? '',
    provisioningState: p.provisioningState,
    runningStatus: p.runningStatus ?? '',
    appVersion: p.template.containers[0]?.env?.find((e) => e.name === 'APP_VERSION')?.value ?? '',
  };
}

export interface AppIdentity {
  provisioningState: string;
  minReplicas: number;
  latestRevision: string;
  latestReadyRevision: string;
  version: string;
  image: string;
}

/** Configuration identity (version + image) and revision pointers, without the extra revision read. */
export async function readAppIdentity(rg: string): Promise<AppIdentity | undefined> {
  const app = await getApp(rg);
  if (!app) return undefined;
  const p = app.properties;
  const c = p.template.containers[0];
  return {
    provisioningState: p.provisioningState,
    minReplicas: p.template.scale?.minReplicas ?? 0,
    latestRevision: p.latestRevisionName ?? '',
    latestReadyRevision: p.latestReadyRevisionName ?? '',
    version: c?.env?.find((e) => e.name === 'APP_VERSION')?.value ?? '',
    image: c?.image ?? '',
  };
}

export interface RevisionState {
  runningState: string;
  healthState: string;
  provisioningState: string;
  replicas: number;
  minReplicas: number;
  version: string;
  image: string;
}

export async function readRevision(rg: string, name: string): Promise<RevisionState | undefined> {
  const r = await arm<{
    properties?: {
      runningState?: string;
      healthState?: string;
      provisioningState?: string;
      replicas?: number;
      template?: { containers?: { image?: string; env?: { name: string; value?: string }[] }[]; scale?: { minReplicas?: number } };
    };
  }>('GET', `${ids.app(rg)}/revisions/${encodeURIComponent(name)}?api-version=${v.app}`);
  const p = r.body?.properties;
  if (r.status === 404 || !p) return undefined;
  const c = p.template?.containers?.[0];
  return {
    runningState: p.runningState ?? '',
    healthState: p.healthState ?? '',
    provisioningState: p.provisioningState ?? '',
    replicas: p.replicas ?? 0,
    minReplicas: p.template?.scale?.minReplicas ?? 0,
    version: c?.env?.find((e) => e.name === 'APP_VERSION')?.value ?? '',
    image: c?.image ?? '',
  };
}

/** PATCHes the full template back (Container Apps replaces template as a whole), like `az containerapp update`. */
export async function updateAppTemplate(
  rg: string,
  mutate: (template: ContainerAppResource['properties']['template']) => void,
): Promise<void> {
  const app = await getApp(rg);
  if (!app) throw new Error(`${config.appName} not found in ${rg}`);
  const template = structuredClone(app.properties.template);
  mutate(template);
  await arm('PATCH', `${ids.app(rg)}?api-version=${v.app}`, { properties: { template } });
}

export async function readApim(rg: string, name: string): Promise<ApimState | undefined> {
  if (!name) return undefined;
  const r = await arm<{ sku: { name: string; capacity: number }; properties: { provisioningState: string } }>(
    'GET',
    `${ids.apim(rg, name)}?api-version=${v.apim}`,
  );
  if (!r.body) return undefined;
  return { name, sku: r.body.sku.name, capacity: r.body.sku.capacity, provisioningState: r.body.properties.provisioningState };
}

const ACTIVE_CHAOS = ['Running', 'PreProcessingQueued', 'PostProcessingQueued', 'Queued', 'Starting'];

export async function readChaos(): Promise<ChaosExecution | undefined> {
  if (!config.chaosExperimentId) return undefined;
  const list = await armList<{ properties: { status: string; startedAt?: string; stoppedAt?: string } }>(
    `${config.chaosExperimentId}/executions?api-version=${v.chaos}`,
    1,
  );
  const latest = list.sort((a, b) => (b.properties.startedAt ?? '').localeCompare(a.properties.startedAt ?? ''))[0];
  if (!latest) return { status: 'NeverRun', active: false };
  const status = latest.properties.status;
  return {
    status,
    active: ACTIVE_CHAOS.includes(status),
    startedAt: toIso(latest.properties.startedAt),
    stoppedAt: toIso(latest.properties.stoppedAt),
  };
}

export async function startChaos(): Promise<void> {
  await arm('POST', `${config.chaosExperimentId}/start?api-version=${v.chaos}`);
}

export async function cancelChaos(): Promise<void> {
  await arm('POST', `${config.chaosExperimentId}/cancel?api-version=${v.chaos}`);
}

interface SecurityRule {
  name: string;
  properties: Record<string, unknown>;
}

export async function listRules(rg: string, nsg: string): Promise<SecurityRule[]> {
  if (!nsg) return [];
  return armList<SecurityRule>(`${ids.nsg(rg, nsg)}/securityRules?api-version=${v.network}`, 2);
}

/** Chaos Studio appends a suffix to the configured rule name, so match exact first, then by prefix. */
export async function findRule(rg: string, nsg: string, name: string): Promise<string | undefined> {
  const rules = await listRules(rg, nsg);
  return (rules.find((r) => r.name === name) ?? rules.find((r) => r.name.startsWith(name)))?.name;
}

export async function addDenyRule(rg: string, nsg: string, name: string, sources: string[], description: string): Promise<boolean> {
  if (await findRule(rg, nsg, name)) return false;
  const properties: Record<string, unknown> = {
    priority: 100,
    direction: 'Inbound',
    access: 'Deny',
    protocol: '*',
    sourcePortRange: '*',
    destinationAddressPrefix: '*',
    destinationPortRange: '*',
    description,
  };
  if (sources.length === 1) properties.sourceAddressPrefix = sources[0];
  else properties.sourceAddressPrefixes = sources;
  await arm('PUT', `${ids.nsg(rg, nsg)}/securityRules/${name}?api-version=${v.network}`, { properties });
  return true;
}

export async function removeRule(rg: string, nsg: string, name: string): Promise<string | undefined> {
  const actual = await findRule(rg, nsg, name);
  if (!actual) return undefined;
  await arm('DELETE', `${ids.nsg(rg, nsg)}/securityRules/${actual}?api-version=${v.network}`);
  return actual;
}

const peerings = () => [
  { rg: config.rgOnprem, vnet: config.onpremVnet, name: config.peeringOnpremToPrimary },
  { rg: config.rgPrimary, vnet: config.primaryVnet, name: config.peeringPrimaryToOnprem },
];

export async function readPeeringsBlocked(): Promise<boolean> {
  for (const p of peerings()) {
    if (!p.vnet || !p.name) continue;
    const r = await arm<{ properties?: { allowVirtualNetworkAccess?: boolean } }>(
      'GET',
      `${ids.peering(p.rg, p.vnet, p.name)}?api-version=${v.network}`,
    );
    if (r.body?.properties?.allowVirtualNetworkAccess === false) return true;
  }
  return false;
}

export async function setPeeringAccess(allow: boolean): Promise<string[]> {
  const done: string[] = [];
  for (const p of peerings()) {
    const path = `${ids.peering(p.rg, p.vnet, p.name)}?api-version=${v.network}`;
    const current = await arm<{ properties: Record<string, unknown> }>('GET', path);
    if (!current.body) continue;
    const properties: Record<string, unknown> = { ...current.body.properties, allowVirtualNetworkAccess: allow };
    delete properties.provisioningState;
    delete properties.resourceGuid;
    await arm('PUT', path, { properties });
    done.push(`${p.vnet}/${p.name}`);
  }
  return done;
}

export async function readFaults(serviceHealthActive: boolean): Promise<Faults> {
  const [apimRules, agwRules, peeringsBlocked] = await Promise.all([
    listRules(config.rgPrimary, config.apimPrimaryNsg),
    listRules(config.rgPrimary, config.agwPrimaryNsg),
    readPeeringsBlocked(),
  ]);
  return {
    chaosRule: apimRules.some((r) => r.name.startsWith(config.chaosRuleName)),
    frontDoorDeny: agwRules.some((r) => r.name.startsWith(config.frontDoorDenyRuleName)),
    peeringsBlocked,
    serviceHealthActive,
  };
}

interface AlertResource {
  id: string;
  name: string;
  properties: {
    essentials: {
      severity: string;
      monitorCondition: string;
      alertState: string;
      startDateTime: string;
      monitorConditionResolvedDateTime?: string;
      alertRule?: string;
    };
  };
}

/** Fired alerts in the last day whose name or rule starts with `prefix` (dr-lab-* by default). Alerts on log/metric rules live with the target resource (rg-global). */
export async function readAlerts(prefix = config.drAlertPrefix): Promise<AlertItem[]> {
  const groups = [...new Set([config.rgGlobal, config.rgPrimary, config.rgDr])];
  const all: AlertItem[] = [];
  for (const rg of groups) {
    const list = await armList<AlertResource>(
      `${rgPath(rg)}/providers/Microsoft.AlertsManagement/alerts?api-version=${v.alerts}&timeRange=1d`,
      2,
    );
    for (const a of list) {
      const e = a.properties.essentials;
      const rule = (e.alertRule ?? '').split('/').pop() ?? '';
      if (!a.name.startsWith(prefix) && !rule.startsWith(prefix)) continue;
      all.push({
        id: a.id,
        name: a.name,
        severity: e.severity,
        condition: e.monitorCondition,
        state: e.alertState,
        firedAt: toIso(e.startDateTime) ?? e.startDateTime,
        resolvedAt: toIso(e.monitorConditionResolvedDateTime),
        rule: rule || undefined,
      });
    }
  }
  const seen = new Set<string>();
  return all
    .filter((a) => (seen.has(a.id) ? false : (seen.add(a.id), true)))
    .sort((a, b) => b.firedAt.localeCompare(a.firedAt));
}

/**
 * Closes an alert (workflow state). This does NOT re-arm a stateful rule: it raises a new alert only
 * after monitorCondition goes back to Resolved (three clean evaluations, ~20-30 min).
 */
export async function closeAlert(id: string): Promise<void> {
  await arm('POST', `${id}/changestate?api-version=${v.alerts}&newState=Closed`);
}

/** Azure Monitor workbooks in the global resource group: used for the "Workbook" link when WORKBOOK_URL is not set. */
export async function findWorkbookUrl(): Promise<string | undefined> {
  const list = await armList<{ id: string; properties?: { displayName?: string } }>(
    `${rgPath(config.rgGlobal)}/providers/Microsoft.Insights/workbooks?category=workbook&api-version=${v.workbooks}`,
    1,
  );
  const wb = list[0];
  if (!wb) return undefined;
  return `https://portal.azure.com/#@${config.tenantId}/resource${wb.id}/workbook`;
}

export const portalLink = (resourceId: string, blade = '') =>
  resourceId ? `https://portal.azure.com/#@${config.tenantId}/resource${resourceId}${blade}` : undefined;

export { sub };
