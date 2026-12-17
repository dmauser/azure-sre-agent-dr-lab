/**
 * Runbook progress tracker. Derives, from real state only, which step of the
 * regional failover (sre-agent/subagents/regional-failover.md) or failback the
 * lab is in, with timestamps and the actor that performed each step.
 *
 * Inputs are the live resource state (DNS, Front Door, Container Apps, fault
 * markers), the activity log (who changed what, when), Azure Monitor alerts
 * and the per-minute probe series from Log Analytics / the controller.
 */

import { is } from './activity.js';
import { config, regionOf } from './config.js';
import type {
  AlertItem,
  AppState,
  Change,
  ChaosExecution,
  Faults,
  OriginState,
  Phase,
  ProbeSample,
  Runbook,
  RunbookStep,
  SeriesPoint,
} from './types.js';

export interface RunbookInput {
  now: number;
  dnsTarget: 'primary' | 'dr' | 'unknown';
  origins: OriginState[];
  drApp?: AppState;
  chaos?: ChaosExecution;
  faults: Faults;
  alerts: AlertItem[];
  changes: Change[];
  series: SeriesPoint[][];
  internal?: ProbeSample;
  internet?: ProbeSample;
  /** Operator "reset clocks": probes, alerts and changes before this instant are ignored. */
  clocksReset?: { at: number; by: string };
}

const EPISODE_GAP_MS = 20 * 60_000;
const ms = (iso: string | undefined) => (iso ? Date.parse(iso) : NaN);
const iso = (t: number) => new Date(t).toISOString();

function step(
  key: string,
  title: string,
  status: RunbookStep['status'],
  detail: string,
  focus: string[],
  change?: Change,
  at?: string,
): RunbookStep {
  return {
    key,
    title,
    status,
    detail,
    focus,
    at: change?.at ?? at,
    actor: change?.actor,
    actorKind: change?.actorKind,
  };
}

/** Start of the most recent cluster of failed probe minutes, and the last failed minute. */
function episode(series: SeriesPoint[][]): { start?: number; lastBad?: number } {
  const bad = series
    .flat()
    .filter((p) => p.total > 0 && p.ok < p.total)
    .map((p) => ms(p.t))
    .sort((a, b) => a - b);
  if (!bad.length) return {};
  let start = bad[bad.length - 1]!;
  for (let i = bad.length - 2; i >= 0; i--) {
    if (start - bad[i]! > EPISODE_GAP_MS) break;
    start = bad[i]!;
  }
  return { start, lastBad: bad[bad.length - 1]! + 60_000 };
}

/** First minute at/after `after` where the internal series is served OK by the given region. */
function firstServed(series: SeriesPoint[], region: 'primary' | 'dr', after: number): number | undefined {
  const hit = series.find((p) => ms(p.t) >= after - 60_000 && (region === 'dr' ? p.okDr : p.okPrimary) > 0 && p.ok === p.total);
  return hit ? Math.max(ms(hit.t), after) : undefined;
}

const servedBy = (s: ProbeSample | undefined, region: 'primary' | 'dr') =>
  Boolean(s && s.status === 200 && regionOf(s.apimRegion) === region);

/** Drops everything that happened before the operator's clock reset (e.g. rehearsals before a demo). */
function sinceReset(input: RunbookInput): RunbookInput {
  const r = input.clocksReset?.at;
  if (r === undefined) return input;
  const chaos = input.chaos?.startedAt && ms(input.chaos.startedAt) < r ? { ...input.chaos, startedAt: iso(r) } : input.chaos;
  return {
    ...input,
    chaos,
    alerts: input.alerts.filter((a) => ms(a.firedAt) >= r),
    changes: input.changes.filter((c) => ms(c.at) >= r),
    series: input.series.map((s) => s.filter((p) => ms(p.t) >= r)),
  };
}

export function deriveRunbook(raw: RunbookInput): Runbook {
  const input = sinceReset(raw);
  const { now, changes, faults } = input;
  const internalSeries = input.series[0] ?? [];
  const primaryOrigin = input.origins.find((o) => o.name === config.afdPrimaryOrigin);
  const drMin = input.drApp?.minReplicas ?? 0;
  const drRunning = input.drApp?.runningReplicas ?? 0;
  const dnsOnDr = input.dnsTarget === 'dr';
  const afdPinned = primaryOrigin?.enabledState === 'Disabled';
  const drWarm = drMin >= 1;

  const ep = episode(input.series);
  const recentBad = ep.lastBad !== undefined && now - ep.lastBad < 5 * 60_000;
  const lookbackStart = Math.max(now - config.lookbackHours * 3_600_000, input.clocksReset?.at ?? 0);

  // Impact start: first failed probe of the current episode, else the first failover-related signal.
  const firingAlert = input.alerts
    .filter((a) => /unreachable|service-health/.test(a.name) && ms(a.firedAt) >= lookbackStart)
    .sort((a, b) => ms(a.firedAt) - ms(b.firedAt))[0];
  let impactStart = ep.start;
  let detectDetail = ep.start ? 'First failed probe (ApiProbe_CL / controller probes)' : '';
  if (impactStart === undefined && firingAlert) {
    impactStart = ms(firingAlert.firedAt);
    detectDetail = `Alert ${firingAlert.name} fired`;
  }
  if (impactStart === undefined && input.chaos?.active && input.chaos.startedAt) {
    impactStart = ms(input.chaos.startedAt);
    detectDetail = 'Chaos experiment running (no failed probe yet)';
  }
  const anyFailoverChange = changes.find((c) => (is.drApp(c) || is.dns(c) || is.origin(c)) && is.ok(c));
  if (impactStart === undefined && (dnsOnDr || afdPinned || drWarm) && anyFailoverChange) {
    impactStart = ms(anyFailoverChange.at);
    detectDetail = 'Failover started without a detected outage (planned drill)';
  }

  const faultReasons = [
    input.chaos?.active ? `Chaos experiment ${input.chaos.status}` : '',
    faults.chaosRule ? `NSG deny rule on ${config.apimPrimaryNsg}` : '',
    faults.frontDoorDeny ? `Front Door blocked on ${config.agwPrimaryNsg}` : '',
    faults.peeringsBlocked ? 'on-prem ↔ East US 2 peering cut' : '',
    faults.serviceHealthActive ? 'Service Health incident active' : '',
    !dnsOnDr && recentBad ? 'probes failing' : '',
  ].filter(Boolean);
  const faultsActive = faultReasons.length > 0;

  // ------------------------------------------------- changes in this episode
  const since = (impactStart ?? lookbackStart) - 2 * 60_000;
  const inEpisode = (c: Change) => is.ok(c) && ms(c.at) >= since;
  const dnsChanges = changes.filter((c) => is.dns(c) && inEpisode(c));
  const originChanges = changes.filter((c) => is.origin(c) && inEpisode(c));
  const appChanges = changes.filter((c) => is.drApp(c) && inEpisode(c));

  // The record/origin is back on primary but was changed during the episode => it was failed back.
  const dnsBack = !dnsOnDr && dnsChanges.length ? dnsChanges[dnsChanges.length - 1] : undefined;
  const dnsFailover = dnsOnDr ? dnsChanges[dnsChanges.length - 1] : dnsChanges.length > 1 ? dnsChanges[0] : undefined;
  const afdBack = !afdPinned && originChanges.length ? originChanges[originChanges.length - 1] : undefined;
  const afdPin = afdPinned ? originChanges[originChanges.length - 1] : originChanges.length > 1 ? originChanges[0] : undefined;

  const failedOver = dnsOnDr || afdPinned;
  const failingBack = !failedOver && Boolean(dnsBack || afdBack);
  const failoverHappened = failedOver || failingBack;

  const failoverEnd = dnsFailover ? ms(dnsFailover.at) : now;
  const warmChange = appChanges.find((c) => ms(c.at) <= failoverEnd + 60_000);
  const smokeChange = [...changes]
    .reverse()
    .find((c) => is.runCommand(c) && ms(c.at) >= since && ms(c.at) <= failoverEnd + 60_000);
  const backStart = Math.min(dnsBack ? ms(dnsBack.at) : Infinity, afdBack ? ms(afdBack.at) : Infinity);
  const scaleBackChange = failingBack ? [...appChanges].reverse().find((c) => ms(c.at) >= backStart - 60_000) : undefined;

  // ---------------------------------------------------------------- failover
  const detect = impactStart
    ? step('detect', 'Detect', 'done', detectDetail, ['monitor', 'apim-primary'], undefined, iso(impactStart))
    : step('detect', 'Detect', 'pending', 'Watching probes, alerts and Chaos Studio', ['monitor']);
  if (impactStart) {
    detect.actor = firingAlert ? `Azure Monitor (${firingAlert.name})` : 'Azure Monitor';
    detect.actorKind = 'platform';
  }

  const warmup =
    failingBack && !drWarm
      ? step('warmup', 'DR warm-up', 'done', 'DR orders-api was warmed up for the failover', ['app-dr'], warmChange)
      : drWarm && drRunning >= 1
        ? step('warmup', 'DR warm-up', 'done', `minReplicas ${drMin}, ${drRunning} replica(s) running (${input.drApp?.latestReadyRevision})`, ['app-dr'], warmChange)
        : drWarm
          ? step('warmup', 'DR warm-up', 'in_progress', 'minReplicas 1 - waiting for a running replica', ['app-dr'], warmChange)
          : step('warmup', 'DR warm-up', 'pending', 'DR orders-api is warm standby (minReplicas 0)', ['app-dr']);

  const smokeStatus: RunbookStep['status'] = smokeChange
    ? /succeeded/i.test(smokeChange.status)
      ? 'done'
      : /failed/i.test(smokeChange.status)
        ? 'failed'
        : 'in_progress'
    : failoverHappened
      ? 'skipped'
      : 'pending';
  const smoke = step(
    'smoke',
    'Smoke test DR gateway',
    smokeStatus,
    smokeChange
      ? `Run Command on ${config.onpremVm}: ${smokeChange.status}`
      : smokeStatus === 'skipped'
        ? 'No Run Command smoke test recorded before the DNS swap'
        : 'Run Command on the on-prem VM against the DR gateway with a real JWT',
    ['onprem', 'apim-dr'],
    smokeChange,
  );

  const dns =
    dnsOnDr || dnsBack
      ? step('dns', 'DNS swap', 'done', `${config.apiHostname} → ${config.drIp}`, ['dns'], dnsFailover)
      : step('dns', 'DNS swap', 'pending', `${config.apiHostname} → ${config.drIp} (now ${config.primaryIp})`, ['dns']);

  // Internet path: Front Door priority routing fails over and back on its own health probes. The runbook never
  // toggles origins (a config change takes 3-20 min to propagate); a Disabled origin is a manual pin (-ForceFrontDoor).
  const internetSeries = input.series[1] ?? [];
  const internetOnDr = servedBy(input.internet, 'dr');
  const internetOnPrimary = servedBy(input.internet, 'primary');
  const internetDrAt = firstServed(internetSeries, 'dr', since);
  const afd =
    afdPinned || afdBack
      ? step('afd', 'Internet failover', 'done', `Front Door origin ${config.afdPrimaryOrigin} Disabled (manual pin)`, ['afd', 'agw-primary'], afdPin)
      : internetOnDr
        ? step('afd', 'Internet failover', 'done', 'Front Door moved internet traffic to Central US on its health probes', ['afd', 'agw-dr'], undefined, internetDrAt ? iso(internetDrAt) : undefined)
        : failoverHappened
          ? step('afd', 'Internet failover', 'skipped', 'Internet not on Central US - Front Door decides on its health probes, no runbook action', ['afd'])
          : step('afd', 'Internet failover', 'pending', `Automatic: Front Door switches to ${config.afdDrOrigin} when ${config.afdPrimaryOrigin} fails /health/deep`, ['afd']);
  if (afd.status === 'done' && !afd.actor) {
    afd.actor = 'Front Door';
    afd.actorKind = 'platform';
  }

  let mitigatedAt: number | undefined;
  if (dnsFailover) mitigatedAt = firstServed(internalSeries, 'dr', ms(dnsFailover.at));
  const verifyNow = servedBy(input.internal, 'dr') && (servedBy(input.internet, 'dr') || !config.afdHostname);
  if (!mitigatedAt && dnsOnDr && verifyNow) mitigatedAt = ms(input.internal?.at) || now;
  const verify = mitigatedAt
    ? step('verify', 'Verify', 'done', 'Internal + internet probes 200 from Central US', ['onprem', 'internet', 'apim-dr'], undefined, iso(mitigatedAt))
    : failingBack
      ? step('verify', 'Verify', 'skipped', 'No Central US probe data around the DNS swap', ['onprem'])
      : dnsOnDr
        ? step('verify', 'Verify', 'in_progress', 'Waiting for internal + internet probes 200 from Central US (ingestion lags 1-3 min)', ['onprem', 'internet', 'apim-dr'])
        : step('verify', 'Verify', 'pending', 'Internal + internet probes 200 from Central US', ['onprem', 'internet']);
  if (mitigatedAt) {
    verify.actor = 'Probes';
    verify.actorKind = 'platform';
  }

  const failover = [detect, warmup, smoke, dns, afd, verify];

  // ---------------------------------------------------------------- failback
  const faultCleared = Math.max(
    ms(input.chaos?.stoppedAt) || 0,
    ...changes.filter((c) => is.faultRemoval(c) && ms(c.at) >= since).map((c) => ms(c.at)),
    ep.lastBad ?? 0,
  );
  const stabilityMs = config.stabilityMinutes * 60_000;
  const stableFor = faultCleared ? now - faultCleared : Infinity;
  const stabilityRemaining =
    failedOver && !faultsActive && stableFor < stabilityMs ? Math.ceil((stabilityMs - stableFor) / 1000) : undefined;

  const primaryHealthy = faultsActive
    ? step('primary', 'Primary healthy', failoverHappened ? 'in_progress' : 'pending', `East US 2 still impaired: ${faultReasons.join(', ')}`, ['apim-primary'])
    : stabilityRemaining !== undefined
      ? step('primary', 'Primary healthy', 'in_progress', `Fault cleared - ${config.stabilityMinutes} min stability window before failback`, ['apim-primary'], undefined, iso(faultCleared))
      : step(
          'primary',
          'Primary healthy',
          failoverHappened ? 'done' : 'pending',
          `No fault signals on East US 2${faultCleared ? ` (stable since ${new Date(faultCleared).toISOString().slice(11, 16)}Z)` : ''}`,
          ['apim-primary'],
          undefined,
          failoverHappened && faultCleared ? iso(faultCleared + stabilityMs) : undefined,
        );

  const fbDns = dnsBack
    ? step('dns-back', 'DNS back to primary', 'done', `${config.apiHostname} → ${config.primaryIp}`, ['dns'], dnsBack)
    : step('dns-back', 'DNS back to primary', 'pending', `${config.apiHostname} → ${config.primaryIp}`, ['dns']);
  const fbAfd = afdBack
    ? step('afd-back', 'Internet back to primary', 'done', `Front Door origin ${config.afdPrimaryOrigin} re-enabled (manual pin removed)`, ['afd', 'agw-primary'], afdBack)
    : afdPinned
      ? step('afd-back', 'Internet back to primary', 'pending', `Origin ${config.afdPrimaryOrigin} Disabled (manual pin) - failback.ps1 re-enables it (3-20 min to apply)`, ['afd', 'agw-primary'])
      : internetOnPrimary && failoverHappened
        ? step('afd-back', 'Internet back to primary', 'done', 'Front Door returned internet traffic to East US 2 on its health probes', ['afd', 'agw-primary'])
        : failoverHappened
          ? step('afd-back', 'Internet back to primary', 'in_progress', `Automatic once ${config.afdPrimaryOrigin} passes /health/deep (~1 min)`, ['afd', 'agw-primary'])
          : step('afd-back', 'Internet back to primary', 'pending', 'Automatic - Front Door returns traffic when the primary origin is healthy', ['afd']);
  if (fbAfd.status === 'done' && !fbAfd.actor) {
    fbAfd.actor = 'Front Door';
    fbAfd.actorKind = 'platform';
  }
  const fbScale =
    failingBack && !drWarm
      ? step('scale-back', 'DR back to warm standby', 'done', 'DR orders-api minReplicas 0', ['app-dr'], scaleBackChange)
      : step('scale-back', 'DR back to warm standby', failingBack ? 'in_progress' : 'pending', `DR orders-api minReplicas ${drMin} → 0 (after probes are stable on East US 2)`, ['app-dr']);

  const restoredNow = servedBy(input.internal, 'primary') && (servedBy(input.internet, 'primary') || !config.afdHostname);
  let restoredAt: number | undefined;
  if (failingBack && !drWarm && restoredNow) {
    const served = dnsBack ? firstServed(internalSeries, 'primary', ms(dnsBack.at)) : undefined;
    restoredAt = Math.max(served ?? 0, scaleBackChange ? ms(scaleBackChange.at) : 0) || ms(input.internal?.at) || now;
  }
  const fbVerify = restoredAt
    ? step('verify-back', 'Verify primary', 'done', 'Internal + internet probes 200 from East US 2', ['onprem', 'internet', 'apim-primary'], undefined, iso(restoredAt))
    : failingBack && restoredNow
      ? step('verify-back', 'Verify primary', 'in_progress', 'Probes 200 from East US 2 - waiting for DR scale-down', ['onprem', 'internet', 'apim-primary'])
      : failingBack
        ? step('verify-back', 'Verify primary', 'in_progress', 'Waiting for probes 200 from East US 2 (ingestion lags 1-3 min)', ['onprem', 'internet'])
        : step('verify-back', 'Verify primary', 'pending', 'Internal + internet probes 200 from East US 2', ['onprem', 'internet']);
  if (restoredAt) {
    fbVerify.actor = 'Probes';
    fbVerify.actorKind = 'platform';
  }

  const failback = [primaryHealthy, fbDns, fbAfd, fbScale, fbVerify];

  // ------------------------------------------------------------------ phase
  let phase: Phase;
  if (failingBack) phase = restoredAt ? 'restored' : 'failback';
  else if (failedOver) phase = faultsActive || stabilityRemaining !== undefined ? 'mitigated' : 'failback';
  else if (faultsActive || (drWarm && impactStart !== undefined && now - impactStart < config.lookbackHours * 3_600_000 && recentBad))
    phase = 'incident';
  else phase = 'normal';
  if (phase === 'mitigated' && verify.status !== 'done') phase = 'incident';

  const headlines: Record<Phase, string> = {
    normal: impactStart ? 'Normal - last disruption recovered without failover' : 'Normal operations - East US 2 serves all traffic',
    incident: 'Incident - East US 2 impaired, failover in progress',
    mitigated: 'Mitigated - traffic served from Central US',
    failback: failingBack ? 'Failback in progress - returning traffic to East US 2' : 'Primary healthy - ready to fail back',
    restored: 'Restored - East US 2 serves all traffic again',
  };

  const active = phase === 'failback' ? failback : phase === 'incident' || phase === 'mitigated' ? (phase === 'mitigated' ? failback : failover) : [];
  const current = active.find((s) => s.status === 'in_progress') ?? active.find((s) => s.status === 'pending' || s.status === 'failed');

  const rtoEnd = mitigatedAt ?? (phase === 'incident' ? now : undefined);
  return {
    phase,
    headline: headlines[phase],
    impactStart: impactStart ? iso(impactStart) : undefined,
    mitigatedAt: mitigatedAt ? iso(mitigatedAt) : undefined,
    restoredAt: restoredAt ? iso(restoredAt) : undefined,
    rtoSeconds: impactStart && rtoEnd ? Math.max(0, Math.round((rtoEnd - impactStart) / 1000)) : undefined,
    rtoRunning: phase === 'incident' && !mitigatedAt && impactStart !== undefined,
    rtoTargetMinutes: config.rtoTargetMinutes,
    totalSeconds: impactStart ? Math.round(((restoredAt ?? now) - impactStart) / 1000) : undefined,
    stabilityRemainingSeconds: stabilityRemaining,
    clocksResetAt: input.clocksReset ? iso(input.clocksReset.at) : undefined,
    clocksResetBy: input.clocksReset?.by,
    failover,
    failback,
    currentStep: current?.key,
    focus: current?.focus ?? [],
  };
}
