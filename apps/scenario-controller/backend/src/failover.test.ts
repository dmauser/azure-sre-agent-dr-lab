import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import type { RevisionReadiness } from './failover-checks.js';
import type { FailoverDeps, FailoverRecord } from './failover.js';
import type { AppIdentity } from './state.js';

// config is read at import time: pin the lab addresses before loading the workflow.
process.env.APIM_PRIMARY_IP = '10.10.1.4';
process.env.APIM_DR_IP = '10.20.1.4';
process.env.API_HOSTNAME = 'api.contoso.internal';
const { HttpError } = await import('./azure.js');
const { manualFailover } = await import('./failover.js');

const PRIMARY = '10.10.1.4';
const DR = '10.20.1.4';
const IMG = 'mcr.microsoft.com/azurelinux/base/nodejs:24.23';

interface Smoke {
  gateway?: string;
  health?: number;
  deep?: number;
  orders?: number;
  apim?: string;
  backend?: string;
  version?: string;
  result?: string;
}

function smokeOut(s: Smoke = {}): string {
  const st = { health: s.health ?? 200, deep: s.deep ?? 200, orders: s.orders ?? 200 };
  const apim = s.apim ?? 'Central US';
  const backend = s.backend ?? 'centralus';
  const version = s.version ?? '1.0.0';
  const pass = Object.values(st).every((x) => x === 200);
  return [
    `gateway=${s.gateway ?? DR} host=api.contoso.internal`,
    `health status=${st.health} time=0.1s apim=${apim} backend=? version=?`,
    `deep status=${st.deep} time=0.2s apim=${apim} backend=${backend} version=${version}`,
    `orders status=${st.orders} time=0.3s apim=${apim} backend=${backend} version=${version}`,
    `RESULT ${s.result ?? (pass ? 'PASS' : 'FAIL')}`,
    '',
  ].join('\n');
}

/** A fake lab: DR app with revision pointers, DNS with etag, on-prem VM outputs and a virtual clock. */
function world(opts: {
  dnsIps?: string[];
  apimState?: string;
  drVersion?: string;
  primary?: { version: string; image: string } | 'down' | 'hang';
  evidence?: { version: string; at: string };
  expectedImage?: string;
  /** Polls after warm-up before the new revision becomes the latest ready one; Infinity = never. */
  readyAfterPolls?: number;
  /** First N DR app reads report an in-flight provisioning operation (InProgress). */
  appBusyReads?: number;
  smoke?: (n: number) => string;
  /** Client view after the cutover: resolved IP per sample; default DR. */
  verify?: (n: number, at: number) => string;
  internet?: string;
  timing?: FailoverDeps['timing'];
}) {
  const calls: string[] = [];
  let now = 1_700_000_000_000;
  let etag = 'etag-1';
  let dnsIps = opts.dnsIps ?? [PRIMARY];
  const drVersion = opts.drVersion ?? '1.0.0';
  const app: AppIdentity = { provisioningState: 'Succeeded', minReplicas: 0, latestRevision: 'orders-api--r1', latestReadyRevision: 'orders-api--r1', version: drVersion, image: IMG };
  const revisions: Record<string, RevisionReadiness> = {
    'orders-api--r1': { runningState: 'Running', healthState: 'Healthy', provisioningState: 'Provisioned', replicas: 1, minReplicas: 0, version: drVersion, image: IMG },
  };
  let polls = 0;
  let appBusy = opts.appBusyReads ?? 0;
  let smokeN = 0;
  let verifyN = 0;
  const hooks: { afterSmoke?: () => void; afterWarm?: () => void } = {};
  let primary = opts.primary ?? { version: '1.0.0', image: IMG };

  const deps: FailoverDeps = {
    readDns: async () => ({ ips: [...dnsIps], ttl: 30, etag }),
    setDnsIfMatch: async (ip, match) => {
      calls.push(`dns:${ip}`);
      if (match !== etag) throw new HttpError('precondition failed', 412);
      dnsIps = [ip];
      etag = `etag-${Number(etag.split('-')[1]) + 1}`;
    },
    readDrApim: async () => ({ provisioningState: opts.apimState ?? 'Succeeded' }),
    readDrApp: async () => {
      if (appBusy > 0) {
        appBusy--;
        return { ...app, provisioningState: 'InProgress' };
      }
      if (app.latestRevision !== app.latestReadyRevision && ++polls > (opts.readyAfterPolls ?? 1)) app.latestReadyRevision = app.latestRevision;
      return { ...app };
    },
    readDrRevision: async (name) => revisions[name] && { ...revisions[name] },
    setDrMinReplicas: async (n) => {
      if (appBusy > 0) throw new HttpError('ContainerAppOperationInProgress', 409);
      calls.push(`warm:${n}`);
      app.minReplicas = n;
      app.latestRevision = 'orders-api--r2';
      revisions['orders-api--r2'] = { ...revisions['orders-api--r1']!, minReplicas: n };
      hooks.afterWarm?.();
    },
    readPrimaryApp: async () => {
      if (primary === 'down') throw new Error('ARM unreachable');
      if (primary === 'hang') return new Promise(() => undefined);
      return primary;
    },
    primaryVersionEvidence: async () => opts.evidence,
    expectedImage: opts.expectedImage ?? IMG,
    runSmoke: async (ip) => {
      calls.push(`smoke:${ip}`);
      now += 15_000;
      const out = opts.smoke ? opts.smoke(++smokeN) : smokeOut({ version: drVersion });
      hooks.afterSmoke?.();
      return out;
    },
    runVerify: async () => {
      calls.push('verify');
      now += 20_000;
      const n = ++verifyN;
      if (opts.verify) return opts.verify(n, now);
      const lines = [0, 1, 2, 3].map(
        (i) => `sample at=${Math.floor((now - 15_000 + i * 5_000) / 1000)} resolved=${dnsIps[0]} status=200 apim=Central US backend=centralus version=${drVersion}`,
      );
      return [...lines, 'VERIFY DONE', ''].join('\n');
    },
    internetState: () => opts.internet,
    now: () => now,
    sleep: async (ms) => {
      now += ms;
    },
    timing: { primaryReadMs: 50, ...(opts.timing ?? {}) },
  };
  const record: FailoverRecord = { user: 'operator@contoso.com' };
  const logs: string[] = [];
  const say = (level: string, msg: string) => logs.push(`${level}:${msg}`);
  return {
    calls,
    deps,
    record,
    logs,
    hooks,
    app,
    revisions,
    setPrimary: (p: typeof primary) => (primary = p),
    setDns: (ips: string[]) => {
      dnsIps = ips;
      etag = 'etag-other';
    },
    run: (accept?: Parameters<typeof manualFailover>[2]) => manualFailover(say as never, record, accept, deps),
  };
}

const check = (r: FailoverRecord, id: string) => r.checks?.find((c) => c.id === id)?.status;
const dnsWrites = (calls: string[]) => calls.filter((c) => c.startsWith('dns:'));

function assertBlocked(w: ReturnType<typeof world>, ok: boolean, id: string) {
  assert.equal(ok, false);
  assert.equal(w.record.outcome, 'BLOCKED');
  assert.deepEqual(dnsWrites(w.calls), [], 'DNS must not be written');
  assert.equal(w.record.facts?.dnsChanged, false);
  assert.ok(['blocked', 'failed', 'timed_out', 'unknown'].includes(check(w.record, id) ?? ''), `${id} is ${check(w.record, id)}`);
  assert.ok(w.logs.some((l) => l.startsWith('error:') && /DNS NOT changed/.test(l)));
}

// 1 + ordering
test('healthy DR: warm → ready → smoke → DNS (If-Match) → client verification → RECOVERED', async () => {
  const w = world({ internet: 'East US 2 (last probe HTTP 200)' });
  const ok = await w.run();
  assert.equal(ok, true);
  assert.equal(w.record.outcome, 'RECOVERED');
  assert.deepEqual(w.calls, ['warm:1', `smoke:${DR}`, `dns:${DR}`, 'verify']);
  assert.ok(w.record.checks!.every((c) => c.status === 'passed'), JSON.stringify(w.record.checks));
  assert.equal(w.record.facts?.dnsChanged, true);
  assert.equal(w.record.facts?.drWarmed, true);
  // 21 internet still on primary is reported, not a failure
  assert.match(w.record.facts?.internet ?? '', /East US 2/);
});

// 2
test('DR replica never ready: BLOCKED before DNS, warm-up reported', async () => {
  const w = world({ readyAfterPolls: Infinity, timing: { readyTimeoutMs: 60_000, pollMs: 10_000 } });
  const ok = await w.run();
  assertBlocked(w, ok, 'ready');
  assert.equal(check(w.record, 'ready'), 'timed_out');
  assert.equal(w.record.facts?.drWarmed, true);
  assert.deepEqual(w.calls, ['warm:1']);
});

// 3
test('an older ready revision does not satisfy readiness for the warmed revision', async () => {
  const w = world({ readyAfterPolls: Infinity, timing: { readyTimeoutMs: 60_000 } });
  const ok = await w.run();
  assertBlocked(w, ok, 'ready');
  assert.match(w.record.checks!.find((c) => c.id === 'ready')!.detail!, /orders-api--r2 not ready yet \(ready: orders-api--r1\)/);
});

test('a ready revision still at minReplicas 0 is not the warmed revision', async () => {
  const w = world({ timing: { readyTimeoutMs: 30_000 } });
  w.hooks.afterWarm = () => {
    w.revisions['orders-api--r2']!.minReplicas = 0;
  };
  assertBlocked(w, await w.run(), 'ready');
});

// 4
test('DR APIM not Succeeded: BLOCKED before any change', async () => {
  const w = world({ apimState: 'Failed' });
  assertBlocked(w, await w.run(), 'apim-dr');
  assert.deepEqual(w.calls, []);
});

// Found live: a failback's scale-to-0 still provisioning made the warm-up PATCH fail with 409.
test('DR app with an in-flight operation: waits for it, then proceeds', async () => {
  const w = world({ appBusyReads: 3 });
  assert.equal(await w.run(), true);
  assert.equal(w.record.outcome, 'RECOVERED');
  assert.deepEqual(w.calls, ['warm:1', `smoke:${DR}`, `dns:${DR}`, 'verify']);
});

test('DR app stuck InProgress: timed out and BLOCKED without touching it', async () => {
  const w = world({ appBusyReads: Infinity, timing: { readyTimeoutMs: 60_000 } });
  assertBlocked(w, await w.run(), 'app-dr');
  assert.equal(check(w.record, 'app-dr'), 'timed_out');
  assert.deepEqual(w.calls, []);
});

// 5
test('gateway health failure blocks DNS', async () => {
  const w = world({ smoke: () => smokeOut({ health: 500 }) });
  assertBlocked(w, await w.run(), 'smoke-health');
  assert.equal(check(w.record, 'smoke-health'), 'failed');
});

// 6 (+ bounded transient retry)
test('deep health 503 is retried a bounded number of times, then blocks DNS', async () => {
  const w = world({ smoke: () => smokeOut({ deep: 503 }) });
  assertBlocked(w, await w.run(), 'smoke-deep');
  assert.equal(w.calls.filter((c) => c.startsWith('smoke:')).length, 3);
});

test('a transient cold-start 503 that clears on retry proceeds', async () => {
  const w = world({ smoke: (n) => (n === 1 ? smokeOut({ deep: 503, orders: 503 }) : smokeOut()) });
  assert.equal(await w.run(), true);
  assert.equal(w.calls.filter((c) => c.startsWith('smoke:')).length, 2);
});

// 7
test('authenticated Orders API 401 blocks DNS without retrying a deterministic failure', async () => {
  const w = world({ smoke: () => smokeOut({ orders: 401 }) });
  assertBlocked(w, await w.run(), 'smoke-orders');
  assert.equal(w.calls.filter((c) => c.startsWith('smoke:')).length, 1);
});

// 8
test('Run Command "Succeeded" with RESULT FAIL, empty or truncated output blocks DNS', async () => {
  for (const out of ['RESULT FAIL\n', '', smokeOut().replace(/RESULT PASS\n/, ''), smokeOut({ gateway: PRIMARY }), smokeOut({ result: 'FAIL' })]) {
    const w = world({ smoke: () => out });
    assertBlocked(w, await w.run(), 'smoke-orders');
  }
});

test('the controller cannot run the smoke test (403): BLOCKED with a permission explanation', async () => {
  const w = world({});
  w.deps.runSmoke = async () => {
    throw new HttpError('AuthorizationFailed', 403);
  };
  assertBlocked(w, await w.run(), 'smoke-orders');
  assert.ok(w.logs.some((l) => /cannot run the smoke test/.test(l)));
});

// 9
test('wrong APIM or backend region blocks DNS', async () => {
  for (const s of [{ apim: 'East US 2' }, { backend: 'eastus2' }]) {
    const w = world({ smoke: () => smokeOut(s) });
    const ok = await w.run();
    assert.equal(ok, false);
    assert.deepEqual(dnsWrites(w.calls), []);
    assert.equal(w.record.outcome, 'BLOCKED');
  }
});

// 10 + 12
test('version drift blocks before warm-up; the generic confirmation is not acceptance', async () => {
  const w = world({ drVersion: '0.9.0-stale' });
  assertBlocked(w, await w.run(), 'parity');
  assert.deepEqual(w.calls, []);
  assert.equal(w.record.facts?.drift?.status, 'drift');
  assert.equal(w.record.facts?.drift?.phrase, 'accept drift 0.9.0-stale');
  assert.equal(w.record.facts?.drift?.primaryVersion, '1.0.0');
});

test('a wrong phrase is not acceptance', async () => {
  const w = world({ drVersion: '0.9.0-stale' });
  const values = { drVersion: '0.9.0-stale', drImage: IMG, primaryVersion: '1.0.0', primaryImage: IMG };
  assertBlocked(w, await w.run({ ...values, phrase: 'yes' }), 'parity');
});

// 11
test('explicit acceptance of the observed drift proceeds, is recorded, and serves the accepted version', async () => {
  const w = world({ drVersion: '0.9.0-stale' });
  const values = { drVersion: '0.9.0-stale', drImage: IMG, primaryVersion: '1.0.0', primaryImage: IMG };
  const ok = await w.run({ ...values, phrase: 'accept drift 0.9.0-stale' });
  assert.equal(ok, true);
  assert.equal(w.record.outcome, 'RECOVERED');
  assert.equal(w.record.facts?.driftAcceptance?.by, 'operator@contoso.com');
  assert.deepEqual(w.record.facts?.driftAcceptance?.values, values);
});

// 13
test('acceptance of different values (version changed since review) does not count', async () => {
  const w = world({ drVersion: '0.9.0-stale' });
  const ok = await w.run({ drVersion: '0.8.0', drImage: IMG, primaryVersion: '1.0.0', primaryImage: IMG, phrase: 'accept drift 0.8.0' });
  assertBlocked(w, ok, 'parity');
  const w2 = world({ drVersion: '0.9.0-stale' });
  const ok2 = await w2.run({ drVersion: '0.9.0-stale', drImage: IMG, primaryVersion: '0.9.9', primaryImage: IMG, phrase: 'accept drift 0.9.0-stale' });
  assertBlocked(w2, ok2, 'parity');
});

test('a deployment change after acceptance invalidates it at pre-cutover revalidation', async () => {
  const w = world({ drVersion: '0.9.0-stale' });
  w.hooks.afterSmoke = () => w.setPrimary({ version: '1.0.1', image: IMG });
  const values = { drVersion: '0.9.0-stale', drImage: IMG, primaryVersion: '1.0.0', primaryImage: IMG };
  const ok = await w.run({ ...values, phrase: 'accept drift 0.9.0-stale' });
  assertBlocked(w, ok, 'revalidate');
  assert.ok(w.logs.some((l) => /acceptance is no longer valid/.test(l)));
});

// 14
test('drift acceptance does not bypass the authenticated smoke test', async () => {
  const w = world({ drVersion: '0.9.0-stale', smoke: () => smokeOut({ orders: 401, version: '0.9.0-stale' }) });
  const values = { drVersion: '0.9.0-stale', drImage: IMG, primaryVersion: '1.0.0', primaryImage: IMG };
  assertBlocked(w, await w.run({ ...values, phrase: 'accept drift 0.9.0-stale' }), 'smoke-orders');
});

// 15
test('no primary evidence: parity unknown blocks (never assumes a default version)', async () => {
  const w = world({ primary: 'down', evidence: undefined });
  assertBlocked(w, await w.run(), 'parity');
  assert.equal(check(w.record, 'parity'), 'unknown');
  assert.equal(w.record.facts?.drift?.status, 'unknown');
  assert.equal(w.record.facts?.drift?.primaryVersion, 'unknown');
});

test('smoke evidence older than the freshness limit at cutover time blocks DNS', async () => {
  const w = world({ timing: { smokeMaxAgeMs: 0 } });
  const base = w.deps.now;
  let tick = 0;
  w.deps.now = () => base() + ++tick; // any elapsed time makes the evidence stale
  assertBlocked(w, await w.run(), 'revalidate');
  assert.equal(check(w.record, 'revalidate'), 'timed_out');
});
// 16
test('primary control plane down: recent ApiProbe evidence + deployment image establish parity', async () => {
  const w = world({ primary: 'down', evidence: { version: '1.0.0', at: new Date(1_700_000_000_000 - 5 * 60_000).toISOString() } });
  assert.equal(await w.run(), true);
  assert.equal(w.record.facts?.drift?.status, 'match');
  assert.match(w.record.facts?.drift?.primarySource ?? '', /ApiProbe_CL East US 2 sample 5 min old.*EXPECTED_APP_IMAGE/);
});

test('a hanging primary ARM read times out to fallback evidence instead of stalling recovery', async () => {
  const w = world({ primary: 'hang', evidence: { version: '1.0.0', at: new Date(1_700_000_000_000).toISOString() } });
  assert.equal(await w.run(), true);
  assert.ok(w.logs.some((l) => /Primary control plane unavailable.*timed out/.test(l)));
});

// 17
test('unexpected DNS target is never overwritten', async () => {
  for (const ips of [['10.99.0.9'], [], [PRIMARY, DR]]) {
    const w = world({ dnsIps: ips });
    assertBlocked(w, await w.run(), 'dns-validate');
    assert.deepEqual(w.calls, []);
  }
});

test('DNS changed by someone else during readiness: no conflicting update', async () => {
  const w = world({});
  w.hooks.afterSmoke = () => w.setDns(['10.99.0.9']);
  assertBlocked(w, await w.run(), 'revalidate');
});

test('already on DR, but someone fails back during the checks: re-verification stops', async () => {
  const w = world({ dnsIps: [DR] });
  w.hooks.afterSmoke = () => w.setDns([PRIMARY]);
  assertBlocked(w, await w.run(), 'revalidate');
  assert.ok(!w.calls.includes('verify'));
});

test('concurrent DNS change at write time (412 If-Match) is reported as a conflict', async () => {
  const w = world({});
  const orig = w.deps.readDns;
  let reads = 0;
  w.deps.readDns = async () => {
    const r = await orig();
    // revalidation sees the original etag; the record changes between revalidation and the PATCH
    if (++reads === 2) w.setDns([PRIMARY]);
    return r;
  };
  const ok = await w.run();
  assert.equal(ok, false);
  assert.equal(w.record.outcome, 'BLOCKED');
  assert.equal(check(w.record, 'dns-update'), 'blocked');
  assert.equal(w.record.facts?.dnsChanged, false);
});

// 18
test('DNS already on DR: no write, recovery is re-verified', async () => {
  const w = world({ dnsIps: [DR] });
  assert.equal(await w.run(), true);
  assert.deepEqual(dnsWrites(w.calls), []);
  assert.equal(w.record.outcome, 'RECOVERED');
  assert.match(w.record.checks!.find((c) => c.id === 'dns-update')!.detail!, /no write/);
});

// 19
test('client never converges after cutover: DEGRADED, DNS reported as changed, not reverted', async () => {
  const w = world({
    verify: (_n, at) =>
      `sample at=${Math.floor(at / 1000)} resolved=${PRIMARY} status=200 apim=East US 2 backend=eastus2 version=1.0.0\nVERIFY DONE\n`,
    timing: { verifyTimeoutMs: 120_000 },
  });
  const ok = await w.run();
  assert.equal(ok, false);
  assert.equal(w.record.outcome, 'DEGRADED');
  assert.equal(w.record.facts?.dnsChanged, true);
  assert.equal(check(w.record, 'client-dns'), 'timed_out');
  assert.deepEqual(dnsWrites(w.calls), [`dns:${DR}`]);
  assert.ok(w.record.facts?.nextSteps?.some((s) => /NOT reverted/.test(s)));
});

// 20
test('client samples from before the cutover never count as recovery', async () => {
  const w = world({
    verify: () => `sample at=${Math.floor(1_600_000_000)} resolved=${DR} status=200 apim=Central US backend=centralus version=1.0.0\n`.repeat(4) + 'VERIFY DONE\n',
    timing: { verifyTimeoutMs: 60_000 },
  });
  assert.equal(await w.run(), false);
  assert.equal(w.record.outcome, 'DEGRADED');
});

test('recovery needs consecutive successes: an intermittent failure resets the streak', async () => {
  const w = world({
    verify: (_n, at) =>
      [200, 500, 200, 200]
        .map((s, i) => `sample at=${Math.floor(at / 1000) - 15 + i * 5} resolved=${DR} status=${s} apim=Central US backend=centralus version=1.0.0`)
        .join('\n') + '\nVERIFY DONE\n',
    timing: { verifyTimeoutMs: 15_000 },
  });
  assert.equal(await w.run(), false);
  assert.equal(w.record.outcome, 'DEGRADED');
});

test('verification that cannot run leaves DEGRADED (never RECOVERED)', async () => {
  const w = world({ timing: { verifyTimeoutMs: 30_000 } });
  w.deps.runVerify = async () => {
    await w.deps.sleep(10_000);
    throw new Error('Run Command conflict');
  };
  assert.equal(await w.run(), false);
  assert.equal(w.record.outcome, 'DEGRADED');
});

// 22
test('manual failover never touches Front Door', () => {
  const dist = dirname(fileURLToPath(import.meta.url));
  for (const file of ['failover.js', 'failover-checks.js']) {
    const src = readFileSync(join(dist, file), 'utf8');
    for (const banned of ['setOriginState', 'readOrigins', 'afdEndpoints', 'afdOrigins', 'originGroups'])
      assert.ok(!src.includes(banned), `${file} references ${banned}`);
  }
});
