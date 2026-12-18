/**
 * Read-only live monitoring for the in-region scenarios (S06-S10), served by GET /api/inregion:
 *   - the app-lab-* alert rules in the global resource group - scheduled query rules (5xx, latency,
 *     throttled) and metric alerts (restarts, replicas) - and their latest alert
 *     (Alerts Management API: fired / resolved / quiet),
 *   - orders-api health per region from the APIM gateway logs over the alert window (10 min):
 *     calls, getOrder 5xx %, p95 TotalTime / BackendTime and HTTP 429s,
 *   - the orders-api revision and FAULT_* env per region, and the getOrder operation policy,
 *   - orders-api container metrics per region (Replicas, RestartCount over the metric-alert window),
 *   - S10 identity (global, not per region): the client-app probe (ApiProbe_CL Target == "client-app"),
 *     the app-lab-client-* alerts and the Key Vault versions of the orders-client secret (metadata only).
 * Never touches the VM (run-command is one-at-a-time and reserved for the scenario actions).
 * Results are cached for CACHE_MS and concurrent callers share one in-flight refresh.
 */

import { arm, armList, kql, safely } from './azure.js';
import { config, ids, rgPath } from './config.js';
import { type ClientProbeSummary, type SecretVersion, listSecretVersions, readClientProbeSummary } from './identity.js';
import { faultNames, isThrottlePolicy, readAppEnv, readOperationPolicy } from './inregion.js';
import { readAlerts } from './state.js';

export type AlertKind = '5xx' | 'latency' | 'throttled' | 'restarts' | 'replicas';
type Region = 'primary' | 'dr';

export interface RuleStatus {
  name: string;
  kind: AlertKind;
  region: Region;
  /** log = scheduled query rule on the APIM gateway logs; metric = metric alert on the container app. */
  signal: 'log' | 'metric';
  severity?: string;
  enabled?: boolean;
  /** fired = an alert is open; resolved = fired in the last 24 h and auto-mitigated; quiet = no alert in 24 h. */
  status: 'fired' | 'resolved' | 'quiet' | 'missing';
  alertState?: string;
  firedAt?: string;
  resolvedAt?: string;
}

export interface GatewayHealth {
  calls: number;
  getOrderCalls: number;
  getOrder5xx: number;
  getOrder5xxPct: number | null;
  /** All orders-api operations: what app-lab-orders-5xx evaluates. */
  all5xxPct: number | null;
  p95Ms: number | null;
  p95BackendMs: number | null;
  throttled429: number;
  lastCallAt?: string;
}

export interface AppPosture {
  latestRevision: string;
  latestReady: string;
  appVersion: string;
  faults: Record<string, string>;
}

export interface ContainerMetrics {
  /** Replicas right now (last 1-min point, Maximum); null when the metric has no data. */
  replicas: number | null;
  /** Lowest per-minute replica count over the window: what app-lab-orders-replicas evaluates (< 1). */
  minReplicas: number | null;
  /** Highest RestartCount over the window: what app-lab-orders-restarts evaluates (> 2). */
  restarts: number | null;
}

export type IdentityAlertKind = 'client-auth-failures' | 'client-secret-expiring';

/** Global (tenant-wide) rule: not tied to a region. */
export interface IdentityRuleStatus extends Omit<RuleStatus, 'kind' | 'region' | 'signal'> {
  kind: IdentityAlertKind;
}

/** S10: the orders-client app registration, exercised by the client-app probe with a fresh Entra token every run. */
export interface IdentityStatus {
  thresholds: { failurePct: number; expiringDays: number };
  probe?: ClientProbeSummary;
  rules: IdentityRuleStatus[];
  secret?: { vault: string; name: string; versions: SecretVersion[] };
}

export interface InRegionStatus {
  generatedAt: string;
  windowMinutes: number;
  metricWindowMinutes: number;
  thresholds: { minCalls: number; errorPct: number; p95Ms: number; throttled: number; restarts: number; minReplicas: number };
  rules: RuleStatus[];
  gateway: Partial<Record<Region, GatewayHealth>>;
  apps: Partial<Record<Region, AppPosture>>;
  containers: Partial<Record<Region, ContainerMetrics>>;
  operationPolicy?: { operation: string; present: boolean; injectedThrottle: boolean };
  identity: IdentityStatus;
  errors: { source: string; message: string }[];
}

const WINDOW_MINUTES = 10;
const CACHE_MS = 20_000;
const METRIC_WINDOW_MINUTES = 15;
/** Every app-lab-* rule the monitor tracks. The DR app idles at 0 replicas by design, so replicas is primary-only. */
const RULES: { kind: AlertKind; region: Region; signal: 'log' | 'metric' }[] = [
  ...(['primary', 'dr'] as Region[]).flatMap((region) =>
    (['5xx', 'latency', 'throttled'] as AlertKind[]).map((kind) => ({ kind, region, signal: 'log' as const })),
  ),
  { kind: 'restarts', region: 'primary', signal: 'metric' },
  { kind: 'restarts', region: 'dr', signal: 'metric' },
  { kind: 'replicas', region: 'primary', signal: 'metric' },
];
const shortOf: Record<Region, string> = { primary: process.env.PRIMARY_SHORT || 'eus2', dr: process.env.DR_SHORT || 'cus' };
export const ruleName = (kind: AlertKind, region: Region = 'primary') => `${config.appAlertPrefix}orders-${kind}-${shortOf[region]}`;
export const IDENTITY_KINDS: IdentityAlertKind[] = ['client-auth-failures', 'client-secret-expiring'];
export const identityRuleName = (kind: IdentityAlertKind) => `${config.appAlertPrefix}${kind}`;

type RuleResource = { name: string; properties?: { severity?: number; enabled?: boolean } };

type AlertRow = Awaited<ReturnType<typeof readAlerts>>[number];

function statusOf(name: string, def: RuleResource | undefined, alerts: AlertRow[]) {
  const same = (x?: string) => x?.toLowerCase() === name.toLowerCase();
  const latest = alerts.find((a) => same(a.rule) || same(a.name)); // newest first
  return {
    name,
    severity: def?.properties?.severity !== undefined ? `Sev${def.properties.severity}` : latest?.severity,
    enabled: def?.properties?.enabled,
    status: (latest ? (latest.condition === 'Fired' ? 'fired' : 'resolved') : def ? 'quiet' : 'missing') as RuleStatus['status'],
    alertState: latest?.state,
    firedAt: latest?.firedAt,
    resolvedAt: latest?.resolvedAt,
  };
}

/** Regional app-lab-orders-* rules plus the global app-lab-client-* (S10) rules, from one set of ARM reads. */
async function readRules(): Promise<{ rules: RuleStatus[]; identity: IdentityRuleStatus[] }> {
  const [logDefs, metricDefs, alerts] = await Promise.all([
    armList<RuleResource>(`${rgPath(config.rgGlobal)}/providers/Microsoft.Insights/scheduledQueryRules?api-version=2023-03-15-preview`, 2),
    armList<RuleResource>(`${rgPath(config.rgGlobal)}/providers/Microsoft.Insights/metricAlerts?api-version=2018-03-01`, 2),
    readAlerts(config.appAlertPrefix),
  ]);
  const defOf = (defs: RuleResource[], name: string) => defs.find((d) => d.name?.toLowerCase() === name.toLowerCase());
  return {
    rules: RULES.map(({ kind, region, signal }) => {
      const name = ruleName(kind, region);
      return { kind, region, signal, ...statusOf(name, defOf(signal === 'log' ? logDefs : metricDefs, name), alerts) };
    }),
    identity: IDENTITY_KINDS.map((kind) => {
      const name = identityRuleName(kind);
      return { kind, ...statusOf(name, defOf(logDefs, name), alerts) };
    }),
  };
}

type MetricsResponse = { value?: { name?: { value?: string }; timeseries?: { data?: { timeStamp: string; maximum?: number }[] }[] }[] };

/** Replicas and RestartCount of one orders-api over the metric-alert window (Reader on the app's resource group). */
async function readContainerMetrics(rg: string): Promise<ContainerMetrics> {
  const res = await arm<MetricsResponse>(
    'GET',
    `${ids.app(rg)}/providers/Microsoft.Insights/metrics?api-version=2023-10-01&metricnames=Replicas,RestartCount&aggregation=Maximum&interval=PT1M&timespan=PT${METRIC_WINDOW_MINUTES}M`,
  );
  const points = (metric: string) =>
    (res.body?.value?.find((m) => m.name?.value?.toLowerCase() === metric.toLowerCase())?.timeseries ?? [])
      .flatMap((ts) => ts.data ?? [])
      .filter((d) => typeof d.maximum === 'number')
      .sort((a, b) => a.timeStamp.localeCompare(b.timeStamp))
      .map((d) => d.maximum as number);
  const replicas = points('Replicas');
  const restarts = points('RestartCount');
  return {
    replicas: replicas.length ? replicas[replicas.length - 1]! : null,
    minReplicas: replicas.length ? Math.min(...replicas) : null,
    restarts: restarts.length ? Math.max(...restarts) : null,
  };
}

type GatewayRow = {
  Apim: string;
  Calls: number;
  GetOrder: number;
  GetOrder5xx: number;
  E5xx: number;
  T429: number;
  P95: number | null;
  P95Backend: number | null;
  Last: string;
};

const pct = (n: number, d: number) => (d > 0 ? Math.round((1000 * n) / d) / 10 : null);
const num = (x: unknown) => (x === null || x === undefined || x === '' || Number.isNaN(Number(x)) ? null : Math.round(Number(x)));

/** Same source and window as the app-lab-* rules: ApiManagementGatewayLogs, ApiId == 'orders-api', per regional APIM. */
export async function readGatewayHealth(minutes = WINDOW_MINUTES): Promise<Partial<Record<Region, GatewayHealth>>> {
  const rows = await kql<GatewayRow>(
    `ApiManagementGatewayLogs
| where TimeGenerated > ago(${minutes}m)
| where ApiId == "orders-api"
| extend Apim = tolower(tostring(split(_ResourceId, "/")[-1]))
| summarize Calls = count(), GetOrder = countif(OperationId == "getOrder"), GetOrder5xx = countif(OperationId == "getOrder" and ResponseCode >= 500 and BackendResponseCode >= 500),
    E5xx = countif(ResponseCode >= 500 and BackendResponseCode >= 500), T429 = countif(ResponseCode == 429),
    P95 = percentile(iff(BackendResponseCode > 0, TotalTime, long(null)), 95), P95Backend = percentile(BackendTime, 95), Last = max(TimeGenerated) by Apim`,
    `PT${minutes + 5}M`,
  );
  const out: Partial<Record<Region, GatewayHealth>> = {};
  for (const [region, apim] of [['primary', config.apimPrimary], ['dr', config.apimDr]] as [Region, string][]) {
    const r = rows.find((x) => x.Apim === apim.toLowerCase());
    out[region] = r
      ? {
          calls: Number(r.Calls),
          getOrderCalls: Number(r.GetOrder),
          getOrder5xx: Number(r.GetOrder5xx),
          getOrder5xxPct: pct(Number(r.GetOrder5xx), Number(r.GetOrder)),
          all5xxPct: pct(Number(r.E5xx), Number(r.Calls)),
          p95Ms: num(r.P95),
          p95BackendMs: num(r.P95Backend),
          throttled429: Number(r.T429),
          lastCallAt: r.Last,
        }
      : { calls: 0, getOrderCalls: 0, getOrder5xx: 0, getOrder5xxPct: null, all5xxPct: null, p95Ms: null, p95BackendMs: null, throttled429: 0 };
  }
  return out;
}

async function readPosture(rg: string): Promise<AppPosture> {
  const { env, latestRevision, latestReady } = await readAppEnv(rg);
  return {
    latestRevision,
    latestReady,
    appVersion: env.APP_VERSION ?? '',
    faults: Object.fromEntries(faultNames(env).map((k) => [k, env[k]!])),
  };
}

async function build(): Promise<InRegionStatus> {
  const errors: InRegionStatus['errors'] = [];
  const [rules, gateway, primary, dr, policy, metricsPrimary, metricsDr, clientProbe, versions] = await Promise.all([
    safely<Awaited<ReturnType<typeof readRules>>>('app-lab alerts', errors, readRules, { rules: [], identity: [] }),
    safely<InRegionStatus['gateway']>('gateway logs', errors, () => readGatewayHealth(), {}),
    safely<AppPosture | undefined>('orders-api primary', errors, () => readPosture(config.rgPrimary), undefined),
    safely<AppPosture | undefined>('orders-api dr', errors, () => readPosture(config.rgDr), undefined),
    safely<{ xml?: string } | undefined>('apim operation policy', errors, async () => ({ xml: await readOperationPolicy() }), undefined),
    safely<ContainerMetrics | undefined>('metrics primary', errors, () => readContainerMetrics(config.rgPrimary), undefined),
    safely<ContainerMetrics | undefined>('metrics dr', errors, () => readContainerMetrics(config.rgDr), undefined),
    safely<ClientProbeSummary | undefined>('client-app probe', errors, () => readClientProbeSummary(WINDOW_MINUTES), undefined),
    safely<SecretVersion[] | undefined>('key vault versions', errors, async () => (config.keyVaultName ? (await listSecretVersions()).slice(0, 5) : undefined), undefined),
  ]);
  return {
    generatedAt: new Date().toISOString(),
    windowMinutes: WINDOW_MINUTES,
    metricWindowMinutes: METRIC_WINDOW_MINUTES,
    thresholds: { minCalls: 20, errorPct: 5, p95Ms: 1000, throttled: 10, restarts: 2, minReplicas: 1 },
    rules: rules.rules,
    gateway,
    apps: { ...(primary ? { primary } : {}), ...(dr ? { dr } : {}) },
    containers: { ...(metricsPrimary ? { primary: metricsPrimary } : {}), ...(metricsDr ? { dr: metricsDr } : {}) },
    operationPolicy: policy
      ? { operation: `${config.apimPrimary}/${config.apimApiId}/${config.apimThrottledOperation}`, present: policy.xml !== undefined, injectedThrottle: isThrottlePolicy(policy.xml) }
      : undefined,
    identity: {
      thresholds: { failurePct: 50, expiringDays: 14 },
      probe: clientProbe,
      rules: rules.identity,
      secret: versions ? { vault: config.keyVaultName, name: config.clientSecretName, versions } : undefined,
    },
    errors,
  };
}

let cached: { at: number; value: InRegionStatus } | undefined;
let inflight: Promise<InRegionStatus> | undefined;

export async function inRegionStatus(force = false): Promise<InRegionStatus> {
  if (!force && cached && Date.now() - cached.at < CACHE_MS) return cached.value;
  inflight ??= build()
    .then((value) => {
      cached = { at: Date.now(), value };
      return value;
    })
    .finally(() => {
      inflight = undefined;
    });
  return inflight;
}
