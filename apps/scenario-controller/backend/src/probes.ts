/**
 * The controller's own "internet client": it calls the public Front Door
 * endpoint every few seconds, exactly like an external consumer.
 *   - GET /orders-api/orders with an Entra ID token for the Orders API (the
 *     controller identity holds the Orders.Read app role), and
 *   - GET /health/deep anonymously (what Front Door itself probes).
 * Responses carry x-apim-region / x-backend-region, which reveal the region
 * that actually served the call. Samples are kept in memory for one hour.
 */

import { getToken, resources } from './azure.js';
import { config } from './config.js';
import { log } from './logger.js';
import type { ProbeSample, SeriesPoint } from './types.js';

const WINDOW_MS = 60 * 60_000;
const orders: ProbeSample[] = [];
const health: ProbeSample[] = [];
let tokenError: string | undefined;

function trim(buffer: ProbeSample[]): void {
  const cutoff = Date.now() - WINDOW_MS;
  while (buffer.length && Date.parse(buffer[0]!.at) < cutoff) buffer.shift();
}

async function probe(path: string, token?: string): Promise<ProbeSample> {
  const started = Date.now();
  const at = new Date().toISOString();
  try {
    const response = await fetch(`https://${config.afdHostname}${path}`, {
      headers: token ? { authorization: `Bearer ${token}` } : {},
      signal: AbortSignal.timeout(10_000),
    });
    const text = await response.text();
    let apimRegion = response.headers.get('x-apim-region') ?? '';
    const backendRegion = response.headers.get('x-backend-region') ?? '';
    if (!apimRegion && text.startsWith('{')) {
      try {
        const body = JSON.parse(text) as { region?: string };
        apimRegion = body.region ?? '';
      } catch {
        /* not JSON */
      }
    }
    return {
      at,
      status: response.status,
      apimRegion,
      backendRegion,
      latencyMs: Date.now() - started,
      appVersion: response.headers.get('x-app-version') ?? undefined,
      resolved: response.headers.get('x-azure-ref') ? 'Front Door' : undefined,
      error: response.ok ? undefined : text.slice(0, 160),
    };
  } catch (error) {
    return {
      at,
      status: 0,
      apimRegion: '',
      backendRegion: '',
      latencyMs: Date.now() - started,
      error: error instanceof Error ? error.message : String(error),
    };
  }
}

async function tick(): Promise<void> {
  if (!config.afdHostname) return;
  let token: string | undefined;
  if (config.apiAudience) {
    try {
      token = await getToken(resources.ordersApi());
      tokenError = undefined;
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      if (message !== tokenError) log.warn('orders api token unavailable', { error: message });
      tokenError = message;
    }
  }
  const [o, h] = await Promise.all([token ? probe('/orders-api/orders', token) : Promise.resolve(undefined), probe('/health/deep')]);
  if (o) orders.push(o);
  health.push(h);
  trim(orders);
  trim(health);
}

export function startProbes(): void {
  if (!config.afdHostname) {
    log.warn('AFD_HOSTNAME not set; internet probes disabled');
    return;
  }
  void tick();
  setInterval(() => void tick(), config.probeIntervalSeconds * 1000).unref();
}

export function internetProbes(): { orders: ProbeSample[]; health: ProbeSample[]; tokenError?: string } {
  return { orders, health, tokenError };
}

/** Folds samples into per-minute buckets (same shape as the Log Analytics series). */
export function toSeries(samples: ProbeSample[]): SeriesPoint[] {
  const buckets = new Map<string, SeriesPoint & { latSum: number; latN: number }>();
  for (const s of samples) {
    const t = new Date(Math.floor(Date.parse(s.at) / 60_000) * 60_000).toISOString();
    const b = buckets.get(t) ?? { t, total: 0, ok: 0, okPrimary: 0, okDr: 0, latency: null, latSum: 0, latN: 0 };
    b.total++;
    if (s.status === 200) {
      b.ok++;
      if (/east\s*us\s*2/i.test(s.apimRegion)) b.okPrimary++;
      else if (/central\s*us/i.test(s.apimRegion)) b.okDr++;
      b.latSum += s.latencyMs;
      b.latN++;
    }
    buckets.set(t, b);
  }
  return [...buckets.values()].map(({ latSum, latN, ...p }) => ({ ...p, latency: latN ? Math.round(latSum / latN) : null }));
}
