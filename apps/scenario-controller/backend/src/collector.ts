/**
 * Background collector. Polls Azure on three cadences and keeps one cached
 * snapshot that every browser reads, so N viewers cost the same as one:
 *   - fast (ARM_POLL_SECONDS, 15 s): DNS, Front Door, Container Apps, APIM, Chaos, fault markers
 *   - slow (SLOW_POLL_SECONDS, 45 s): Log Analytics probes, activity log, alerts, SRE Agent threads
 *   - probes (PROBE_INTERVAL_SECONDS, 10 s): the controller's own internet calls (probes.ts)
 */

import { safely } from './azure.js';
import { config, regionOf } from './config.js';
import { readChanges, is } from './activity.js';
import { log } from './logger.js';
import { internetProbes, toSeries } from './probes.js';
import { deriveRunbook } from './runbook.js';
import { actionHistory } from './scenarios.js';
import { readThreads } from './sre.js';
import {
  findWorkbookUrl,
  portalLink,
  readAlerts,
  readApim,
  readApp,
  readChaos,
  readDns,
  readFaults,
  readOriginHealth,
  readOrigins,
} from './state.js';
import { activeServiceHealth, readProbeTelemetry, type ProbeTelemetry } from './telemetry.js';
import type {
  AlertItem,
  ApimState,
  AppState,
  Change,
  ChaosExecution,
  ClientView,
  Faults,
  OriginState,
  ProbeSample,
  Snapshot,
  SreThread,
  TimelineEvent,
} from './types.js';

type Err = { source: string; message: string };

interface Fast {
  dns: { ip: string; ttl?: number };
  origins: OriginState[];
  primary?: AppState;
  dr?: AppState;
  apimPrimary?: ApimState;
  apimDr?: ApimState;
  chaos?: ChaosExecution;
  faults: Faults;
  errors: Err[];
}

interface Slow {
  telemetry: ProbeTelemetry;
  changes: Change[];
  alerts: AlertItem[];
  threads: SreThread[];
  sreError?: string;
  serviceHealthActive: boolean;
  workbookUrl?: string;
  originHealth: Record<string, number | null>;
  errors: Err[];
}

let fast: Fast | undefined;
let slow: Slow | undefined;
let snapshot: Snapshot | undefined;
// In memory: the controller runs a single always-on replica; a restart falls back to the lookback window.
let clocksReset: { at: number; by: string } | undefined;

/** Operator "reset clocks" (e.g. after rehearsals): the runbook ignores everything before now. Only when idle. */
export function resetClocks(by: string): string {
  const phase = snapshot?.runbook.phase;
  if (phase !== 'normal' && phase !== 'restored') {
    throw Object.assign(new Error(`Clocks can only be reset when the lab is Normal or Restored (currently ${phase ?? 'unknown'})`), { status: 409 });
  }
  clocksReset = { at: Date.now(), by };
  log.info('runbook clocks reset', { by });
  build();
  return new Date(clocksReset.at).toISOString();
}

async function pollFast(): Promise<void> {
  const errors: Err[] = [];
  const [dns, origins, primary, dr, apimPrimary, apimDr, chaos, faults] = await Promise.all([
    safely('dns', errors, readDns, { ip: '' }),
    safely('frontdoor', errors, readOrigins, []),
    safely('app-primary', errors, () => readApp(config.rgPrimary), undefined),
    safely('app-dr', errors, () => readApp(config.rgDr), undefined),
    safely('apim-primary', errors, () => readApim(config.rgPrimary, config.apimPrimary), undefined),
    safely('apim-dr', errors, () => readApim(config.rgDr, config.apimDr), undefined),
    safely('chaos', errors, readChaos, undefined),
    safely('faults', errors, () => readFaults(slow?.serviceHealthActive ?? false), {
      chaosRule: false,
      frontDoorDeny: false,
      peeringsBlocked: false,
      serviceHealthActive: false,
    }),
  ]);
  fast = { dns, origins, primary, dr, apimPrimary, apimDr, chaos, faults, errors };
}

async function pollSlow(): Promise<void> {
  const errors: Err[] = [];
  const sreErrors: Err[] = [];
  const [telemetry, changes, alerts, threads, serviceHealth, workbookUrl, originHealth] = await Promise.all([
    safely('log-analytics', errors, readProbeTelemetry, slow?.telemetry ?? { series: { internal: [], internet: [] }, last: {} }),
    safely('activity-log', errors, () => readChanges(config.lookbackHours), slow?.changes ?? []),
    safely('alerts', errors, readAlerts, slow?.alerts ?? []),
    safely('sre-agent', sreErrors, readThreads, slow?.threads ?? []),
    safely('service-health', errors, activeServiceHealth, []),
    config.workbookUrl ? Promise.resolve(config.workbookUrl) : safely('workbook', errors, findWorkbookUrl, slow?.workbookUrl),
    safely('frontdoor-health', errors, readOriginHealth, {}),
  ]);
  slow = {
    telemetry,
    changes,
    alerts,
    threads,
    sreError: sreErrors[0]?.message,
    serviceHealthActive: serviceHealth.length > 0,
    workbookUrl,
    originHealth,
    errors,
  };
}

function pathOf(s: ProbeSample | undefined): ClientView['path'] {
  if (!s) return 'unknown';
  if (s.status !== 200) return 'down';
  return regionOf(s.apimRegion) ?? 'unknown';
}

function describe(c: Change): { title: string; severity: TimelineEvent['severity'] } {
  const op = c.operation.toLowerCase();
  const failed = /failed/i.test(c.status);
  const sev = failed ? 'error' : 'info';
  if (is.dns(c)) return { title: `DNS record ${c.resource} updated`, severity: failed ? 'error' : 'warn' };
  if (op.includes('origins/write')) return { title: `Front Door origin ${c.resource} updated`, severity: failed ? 'error' : 'warn' };
  if (op.includes('containerapps/write')) return { title: `Container App ${c.resource} updated (${c.resourceGroup})`, severity: sev };
  if (op.includes('runcommand')) return { title: `Run Command on ${c.resource} (smoke test)`, severity: failed ? 'error' : 'ok' };
  if (op.includes('securityrules/write')) return { title: `NSG rule ${c.resource} added`, severity: failed ? 'error' : 'warn' };
  if (op.includes('securityrules/delete')) return { title: `NSG rule ${c.resource} removed`, severity: failed ? 'error' : 'ok' };
  if (op.includes('peerings/write')) return { title: `VNet peering ${c.resource} updated`, severity: sev };
  if (op.includes('experiments/start')) return { title: 'Chaos experiment start requested', severity: 'warn' };
  if (op.includes('experiments/cancel')) return { title: 'Chaos experiment cancel requested', severity: 'ok' };
  if (op.includes('apimanagement')) return { title: `APIM ${c.resource} updated`, severity: sev };
  if (op.includes('alerts/changestate')) return { title: 'Alert acknowledged', severity: 'info' };
  return { title: `${c.operation} on ${c.resource}`, severity: sev };
}

function buildTimeline(f: Fast, s: Slow): TimelineEvent[] {
  const events: TimelineEvent[] = [];
  for (const c of s.changes) {
    const d = describe(c);
    events.push({ at: c.at, kind: 'change', title: d.title, detail: c.status, actor: c.actor, actorKind: c.actorKind, severity: d.severity });
  }
  for (const a of s.alerts) {
    events.push({ at: a.firedAt, kind: 'alert', title: `Alert fired: ${a.name}`, detail: a.severity, actor: 'Azure Monitor', actorKind: 'platform', severity: 'error' });
    if (a.resolvedAt)
      events.push({ at: a.resolvedAt, kind: 'alert', title: `Alert resolved: ${a.name}`, actor: 'Azure Monitor', actorKind: 'platform', severity: 'ok' });
  }
  if (f.chaos?.startedAt)
    events.push({ at: f.chaos.startedAt, kind: 'chaos', title: 'Chaos experiment execution started', detail: f.chaos.status, actor: 'Chaos Studio', actorKind: 'platform', severity: 'error' });
  if (f.chaos?.stoppedAt)
    events.push({ at: f.chaos.stoppedAt, kind: 'chaos', title: `Chaos experiment ${f.chaos.status.toLowerCase()}`, actor: 'Chaos Studio', actorKind: 'platform', severity: 'ok' });
  for (const t of s.threads) {
    if (t.createdAt) events.push({ at: t.createdAt, kind: 'agent', title: `SRE Agent thread: ${t.title}`, detail: t.priority, actor: config.sreDrAgentName, actorKind: 'agent', severity: 'info' });
  }
  for (const a of actionHistory()) {
    events.push({
      at: a.startedAt,
      kind: 'controller',
      title: `Controller: ${a.action.replace(/:/g, ' ')}`,
      detail: a.ok === undefined ? 'running' : a.ok ? 'completed' : 'failed',
      actor: a.user,
      actorKind: 'user',
      severity: a.ok === false ? 'error' : 'info',
    });
  }
  const cutoff = Date.now() - config.lookbackHours * 3_600_000;
  return events
    .filter((e) => Date.parse(e.at) >= cutoff)
    .sort((a, b) => b.at.localeCompare(a.at))
    .slice(0, 120);
}

function lastChange(changes: Change[], pred: (c: Change) => boolean): Change | undefined {
  return [...changes].reverse().find(pred);
}

function build(): void {
  if (!fast || !slow) return;
  const f = fast;
  const s = slow;
  const now = Date.now();

  const probes = internetProbes();
  const ordersLast = probes.orders[probes.orders.length - 1];
  const healthLast = probes.health[probes.health.length - 1];
  const internetLast = ordersLast ?? healthLast;
  const internetSeries = toSeries(probes.orders.length ? probes.orders : probes.health);

  const internalLast = s.telemetry.last.internal;
  const internalSeries = s.telemetry.series.internal.filter((p) => Date.parse(p.t) >= now - 60 * 60_000);
  const lag = internalLast ? Math.round((now - Date.parse(internalLast.at)) / 1000) : undefined;

  const clients: Snapshot['clients'] = {
    internet: {
      key: 'internet',
      title: 'Internet client',
      source: probes.orders.length
        ? 'Live: controller → Front Door (/orders-api/orders, Entra token)'
        : 'Live: controller → Front Door (/health/deep)',
      last: internetLast,
      asOf: internetLast?.at,
      lagSeconds: internetLast ? Math.round((now - Date.parse(internetLast.at)) / 1000) : undefined,
      path: pathOf(internetLast),
      series: internetSeries,
      note: probes.tokenError
        ? `Authenticated probe unavailable (${probes.tokenError.slice(0, 80)}); showing /health/deep`
        : `Every ${config.probeIntervalSeconds}s from Central US through ${config.afdHostname}`,
      extra: ordersLast ? healthLast : undefined,
    },
    internal: {
      key: 'internal',
      title: 'Internal (on-prem) client',
      source: `ApiProbe_CL from ${config.onpremVm || 'the on-prem VM'} → https://${config.apiHostname}`,
      last: internalLast,
      asOf: internalLast?.at,
      lagSeconds: lag,
      path: pathOf(internalLast),
      series: internalSeries,
      note: 'Probed every minute on-prem; Log Analytics ingestion adds ~1-3 min of lag',
    },
  };

  const dnsTarget = f.dns.ip === config.primaryIp ? 'primary' : f.dns.ip === config.drIp ? 'dr' : 'unknown';
  const origins = f.origins.map((o) => ({ ...o, health: s.originHealth[o.host] ?? s.originHealth[o.name] ?? null }));
  const faults = { ...f.faults, serviceHealthActive: s.serviceHealthActive };

  const runbook = deriveRunbook({
    now,
    dnsTarget,
    origins,
    drApp: f.dr,
    chaos: f.chaos,
    faults,
    alerts: s.alerts,
    changes: s.changes,
    series: [s.telemetry.series.internal, s.telemetry.series.internet, internetSeries],
    internal: internalLast,
    internet: internetLast,
    clocksReset,
  });

  const lawId = config.lawId;
  snapshot = {
    generatedAt: new Date(now).toISOString(),
    lab: {
      prefix: config.prefix,
      primaryIp: config.primaryIp,
      drIp: config.drIp,
      apiHostname: config.apiHostname,
      afdHostname: config.afdHostname,
      links: {
        sre: config.srePortalUrl,
        workbook: s.workbookUrl,
        logs: portalLink(lawId, '/logs'),
        appInsights: portalLink(config.appInsightsId),
        frontDoor: config.afdProfile ? portalLink(`/subscriptions/${config.subscriptionId}/resourceGroups/${config.rgGlobal}/providers/Microsoft.Cdn/profiles/${config.afdProfile}`) : undefined,
      },
    },
    dns: { ip: f.dns.ip, target: dnsTarget, ttl: f.dns.ttl, lastChange: lastChange(s.changes, is.dns) },
    afd: { origins, lastChange: lastChange(s.changes, is.origin) },
    apps: { primary: f.primary, dr: f.dr, drLastChange: lastChange(s.changes, is.drApp) },
    apim: { primary: f.apimPrimary, dr: f.apimDr },
    chaos: f.chaos,
    faults,
    alerts: s.alerts,
    clients,
    runbook,
    timeline: buildTimeline(f, s),
    sre: { threads: s.threads, reachable: !s.sreError, error: s.sreError },
    actions: actionHistory(),
    errors: [...f.errors, ...s.errors],
  };
}

function loop(name: string, fn: () => Promise<void>, seconds: number): void {
  const run = async () => {
    try {
      await fn();
      build();
    } catch (error) {
      log.error('collector loop failed', { loop: name, error: error instanceof Error ? error.message : String(error) });
    }
    setTimeout(() => void run(), seconds * 1000).unref();
  };
  void run();
}

export function startCollector(): void {
  loop('fast', pollFast, config.armPollSeconds);
  loop('slow', pollSlow, config.slowPollSeconds);
  // Rebuild between polls so internet probes and countdowns stay fresh.
  setInterval(build, 5_000).unref();
}

export function currentSnapshot(): Snapshot | undefined {
  return snapshot;
}

export function refreshSoon(): void {
  setTimeout(() => void pollFast().then(build).catch(() => undefined), 3_000).unref();
}
