import express, { type NextFunction, type Request, type Response } from 'express';
import { existsSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { config } from './config.js';
import { currentSnapshot, refreshSoon, resetClocks, startCollector } from './collector.js';
import { log } from './logger.js';
import { startProbes } from './probes.js';
import { zonePosture } from './inregion.js';
import { inRegionStatus } from './monitor.js';
import { BusyError, NotFoundError, actionHistory, getAction, scenarios, startAction } from './scenarios.js';
import type { DriftAcceptanceInput } from './failover-checks.js';

const publicDir = process.env.PUBLIC_DIR ?? join(dirname(fileURLToPath(import.meta.url)), '..', 'public');

startCollector();
startProbes();

const app = express();
app.disable('x-powered-by');
app.use(express.json({ limit: '16kb' }));

type Handler = (req: Request, res: Response) => Promise<unknown> | unknown;
const wrap = (handler: Handler) => (req: Request, res: Response, next: NextFunction) =>
  Promise.resolve(handler(req, res)).catch(next);

/** Container Apps authentication injects the signed-in user; locally there is none. */
function userOf(req: Request): string {
  return String(req.headers['x-ms-client-principal-name'] ?? (process.env.IDENTITY_ENDPOINT ? 'unknown user' : 'local developer'));
}

/**
 * Mutating calls must be JSON with an explicit {"confirm": true}. Browsers cannot send a cross-site
 * application/json POST without a CORS preflight (which this app never answers), so this also blocks CSRF.
 */
function requireConfirm(req: Request): void {
  if (!req.is('application/json') || req.body?.confirm !== true) {
    throw Object.assign(new Error('Send Content-Type: application/json with {"confirm": true}'), { status: 400 });
  }
}

// Unauthenticated (excluded from Easy Auth) so probes and validate.ps1 can see that the
// managed identity reaches every source. Only source names, never data.
app.get('/healthz', (_req, res) => {
  const snap = currentSnapshot();
  res.json({
    ok: true,
    snapshot: Boolean(snap),
    generatedAt: snap?.generatedAt,
    failingSources: snap ? [...new Set(snap.errors.map((e) => e.source))] : [],
    internetProbe: snap?.clients.internet.source,
  });
});

app.get('/api/me', (req, res) => res.json({ user: userOf(req) }));

app.get('/api/snapshot', (_req, res) => {
  const snapshot = currentSnapshot();
  if (!snapshot) return res.status(503).json({ error: 'collecting first snapshot, retry in a few seconds' });
  res.setHeader('cache-control', 'no-store');
  return res.json(snapshot);
});

app.get('/api/scenarios', (_req, res) =>
  res.json(
    scenarios.map(({ id, title, summary, story, expected, severity, group, owner, alert, agentAction, drStance, prompt, noFault, modes, cliOnly }) => ({
      id,
      title,
      summary,
      story,
      expected,
      severity,
      group: group ?? 'failover',
      owner: owner ?? config.sreDrAgentName,
      alert,
      agentAction,
      drStance,
      prompt,
      noFault: Boolean(noFault),
      modes,
      cliOnly,
    })),
  ),
);

// S09: zone posture of both regions (read-only; a dozen ARM reads, so cached for a minute).
let zonesCache: { at: number; rows: Awaited<ReturnType<typeof zonePosture>> } | undefined;
app.get(
  '/api/zones',
  wrap(async (req, res) => {
    if (!zonesCache || Date.now() - zonesCache.at > 60_000 || req.query.refresh === '1') zonesCache = { at: Date.now(), rows: await zonePosture() };
    res.setHeader('cache-control', 'no-store');
    res.json(zonesCache.rows);
  }),
);

// S06-S10 live monitor: app-lab-* alert state, gateway-log health, revision / FAULT_* env, getOrder policy,
// client-app probe + Key Vault secret versions (metadata only). Read-only.
app.get(
  '/api/inregion',
  wrap(async (_req, res) => {
    res.setHeader('cache-control', 'no-store');
    res.json(await inRegionStatus());
  }),
);

app.get('/api/actions', (_req, res) => res.json(actionHistory()));
app.get('/api/actions/:id', (req, res) => {
  const action = getAction(String(req.params.id));
  return action ? res.json(action) : res.status(404).json({ error: 'not found' });
});

app.post(
  '/api/scenarios/:id/:verb',
  wrap((req, res) => {
    requireConfirm(req);
    const mode = typeof req.body?.mode === 'string' ? req.body.mode : undefined;
    const record = startAction(`scenario:${req.params.id}:${req.params.verb}`, userOf(req), currentSnapshot, { mode });
    refreshSoon();
    res.status(202).json(record);
  }),
);

/**
 * Explicit drift acceptance for manual failover: the typed phrase plus the exact values the operator reviewed.
 * The generic `confirm: true` never implies acceptance; the workflow re-binds these to what it observes.
 */
function parseAcceptDrift(raw: unknown): DriftAcceptanceInput | undefined {
  if (raw === undefined || raw === null) return undefined;
  const keys = ['phrase', 'drVersion', 'drImage', 'primaryVersion', 'primaryImage'] as const;
  const o = raw as Record<string, unknown>;
  if (typeof raw !== 'object' || keys.some((k) => typeof o[k] !== 'string' || (o[k] as string).length > 300))
    throw Object.assign(new Error('acceptDrift must contain phrase, drVersion, drImage, primaryVersion and primaryImage strings'), { status: 400 });
  return Object.fromEntries(keys.map((k) => [k, o[k] as string])) as unknown as DriftAcceptanceInput;
}

app.post(
  '/api/manual/:kind',
  wrap((req, res) => {
    requireConfirm(req);
    const record = startAction(`manual:${req.params.kind}`, userOf(req), currentSnapshot, {
      ...(req.params.kind === 'failover' ? { acceptDrift: parseAcceptDrift((req.body as { acceptDrift?: unknown } | undefined)?.acceptDrift) } : {}),
    });
    refreshSoon();
    res.status(202).json(record);
  }),
);

app.post(
  '/api/runbook/reset-clocks',
  wrap((req, res) => {
    requireConfirm(req);
    res.json({ clocksResetAt: resetClocks(userOf(req)) });
  }),
);

if (existsSync(publicDir)) {
  app.use(express.static(publicDir, { index: 'index.html', maxAge: '1h', setHeaders: (res, path) => {
    if (path.endsWith('index.html')) res.setHeader('cache-control', 'no-store');
  } }));
  app.get('*', (_req, res) => res.sendFile(join(publicDir, 'index.html')));
}

app.use((error: Error & { status?: number }, _req: Request, res: Response, _next: NextFunction) => {
  const status = error instanceof BusyError ? 409 : error instanceof NotFoundError ? 404 : (error.status ?? 500);
  if (status >= 500) log.error('request failed', { error: error.message });
  res.status(status).json({ error: error.message });
});

app.listen(config.port, () =>
  log.info('scenario controller listening', {
    port: config.port,
    subscription: config.subscriptionId,
    afd: config.afdHostname,
    publicDir,
  }),
);
