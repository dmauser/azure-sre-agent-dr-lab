/**
 * Log Analytics reads (ApiProbe_CL written by the on-prem probe VM every
 * minute, SimulatedServiceHealth_CL written by S02) and Logs Ingestion writes
 * for the simulated Service Health scenario.
 */

import { call, kql, resources } from './azure.js';
import { config } from './config.js';
import type { ProbeSample, SeriesPoint } from './types.js';

export interface ProbeTelemetry {
  /** Per-minute buckets per target over the lookback window. */
  series: Record<'internal' | 'internet', SeriesPoint[]>;
  last: Partial<Record<'internal' | 'internet', ProbeSample>>;
}

interface BucketRow {
  Target: string;
  TimeGenerated: string;
  total: number;
  ok: number;
  okPrimary: number;
  okDr: number;
  latency: number | null;
}

interface LastRow {
  Target: string;
  TimeGenerated: string;
  Status: number;
  ApimRegion: string;
  BackendRegion: string;
  LatencyMs: number;
  AppVersion: string;
  ResolvedIp: string;
  Error: string;
}

/**
 * Only the managed-identity probes (internal / internet) feed the regional view, the runbook and the DR
 * episode. The client-app probe (S10) fails on identity problems, which are global - never a regional outage.
 */
const MI_TARGETS = '"internal", "internet"';

export async function readProbeTelemetry(): Promise<ProbeTelemetry> {
  const hours = config.lookbackHours;
  const [buckets, last] = await Promise.all([
    kql<BucketRow>(
      `ApiProbe_CL
| where TimeGenerated > ago(${hours}h)
| where Target in (${MI_TARGETS})
| summarize total = count(), ok = countif(Status == 200),
    okPrimary = countif(Status == 200 and ApimRegion == 'East US 2'),
    okDr = countif(Status == 200 and ApimRegion == 'Central US'),
    latency = avgif(LatencyMs, Status == 200)
  by Target, TimeGenerated = bin(TimeGenerated, 1m)
| order by TimeGenerated asc`,
      `PT${hours}H`,
    ),
    kql<LastRow>(
      `ApiProbe_CL
| where TimeGenerated > ago(60m)
| where Target in (${MI_TARGETS})
| summarize arg_max(TimeGenerated, Status, ApimRegion, BackendRegion, LatencyMs, AppVersion, ResolvedIp, Error) by Target`,
      'PT1H',
    ),
  ]);

  const series: ProbeTelemetry['series'] = { internal: [], internet: [] };
  for (const b of buckets) {
    const key = b.Target === 'internet' ? 'internet' : b.Target === 'internal' ? 'internal' : undefined;
    if (!key) continue;
    series[key].push({
      t: b.TimeGenerated,
      total: Number(b.total),
      ok: Number(b.ok),
      okPrimary: Number(b.okPrimary),
      okDr: Number(b.okDr),
      latency: b.latency === null || b.latency === undefined || Number.isNaN(Number(b.latency)) ? null : Math.round(Number(b.latency)),
    });
  }

  const lastMap: ProbeTelemetry['last'] = {};
  for (const r of last) {
    const key = r.Target === 'internet' ? 'internet' : r.Target === 'internal' ? 'internal' : undefined;
    if (!key) continue;
    lastMap[key] = {
      at: r.TimeGenerated,
      status: Number(r.Status),
      apimRegion: r.ApimRegion ?? '',
      backendRegion: r.BackendRegion ?? '',
      latencyMs: Number(r.LatencyMs),
      appVersion: r.AppVersion || undefined,
      resolved: r.ResolvedIp || undefined,
      error: r.Error || undefined,
    };
  }
  return { series, last: lastMap };
}

/**
 * Newest known-good primary APP_VERSION seen by the managed-identity probes in the last hour: fallback parity
 * evidence when the primary ARM control plane is unreachable. Never a default - undefined when there is none.
 */
export async function primaryVersionEvidence(): Promise<{ version: string; at: string } | undefined> {
  const rows = await kql<{ AppVersion: string; TimeGenerated: string }>(
    `ApiProbe_CL
| where TimeGenerated > ago(60m)
| where Target in (${MI_TARGETS}) and Status == 200 and ApimRegion == 'East US 2' and BackendRegion == 'eastus2' and isnotempty(AppVersion)
| summarize arg_max(TimeGenerated, AppVersion)`,
    'PT1H',
  );
  const r = rows[0];
  return r?.AppVersion ? { version: r.AppVersion, at: r.TimeGenerated } : undefined;
}

/** TrackingIds of simulated Service Health incidents whose latest row is still Active (last 24h). */
export async function activeServiceHealth(): Promise<{ trackingId: string; region: string; at: string; title: string }[]> {
  const rows = await kql<{ TrackingId: string; Status: string; Region: string; TimeGenerated: string; Title: string }>(
    `SimulatedServiceHealth_CL
| where TimeGenerated > ago(1d)
| summarize arg_max(TimeGenerated, Status, Region, Title) by TrackingId
| where Status == 'Active'`,
    'P1D',
  );
  return rows.map((r) => ({ trackingId: r.TrackingId, region: r.Region, at: r.TimeGenerated, title: r.Title }));
}

export async function sendServiceHealth(trackingId: string, status: 'Active' | 'Resolved'): Promise<void> {
  const now = new Date().toISOString();
  const row = {
    TimeGenerated: now,
    TrackingId: trackingId,
    Region: 'eastus2',
    Services: 'API Management, Container Apps, Virtual Network',
    Status: status,
    Severity: 'Incident',
    Title: 'Service degradation - API Management - East US 2',
    Description:
      status === 'Active'
        ? `Starting at ${now} customers using API Management, Container Apps and Virtual Network in East US 2 may experience intermittent failures or timeouts reaching their resources. Engineers are investigating. (SIMULATED for the Contoso DR lab)`
        : 'Mitigated. Engineers confirmed the issue is resolved. (SIMULATED for the Contoso DR lab)',
  };
  await call(
    'POST',
    `${config.dceEndpoint}/dataCollectionRules/${config.dcrImmutableId}/streams/Custom-SimulatedServiceHealth_CL?api-version=2023-01-01`,
    resources.monitor,
    [row],
  );
}

export function newTrackingId(): string {
  const letters = Array.from({ length: 3 }, () => String.fromCharCode(65 + Math.floor(Math.random() * 26))).join('');
  return `${100 + Math.floor(Math.random() * 900)}-${letters}`;
}
