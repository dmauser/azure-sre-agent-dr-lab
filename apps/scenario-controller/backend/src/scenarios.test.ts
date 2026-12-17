import assert from 'node:assert/strict';
import { test } from 'node:test';
import { manualFailover, scenarios, startAction } from './scenarios.js';

test('S10 offers BadRotation (default) and Expiring only', () => {
  const s10 = scenarios.find((s) => s.id === 's10');
  assert.deepEqual(s10?.modes?.map((m) => m.id), ['BadRotation', 'Expiring']);
});

test('S10 inject rejects CredentialRevoked (CLI only) with HTTP 400 before running anything', () => {
  assert.throws(
    () => startAction('scenario:s10:inject', 'test', () => undefined, { mode: 'CredentialRevoked' }),
    (error: Error & { status?: number }) => error.status === 400 && /CLI only/.test(error.message),
  );
});

function fakeDeps(replicaReady: boolean) {
  const calls: string[] = [];
  return {
    calls,
    deps: {
      scaleDrUp: async () => { calls.push('scale'); },
      drReplicaRunning: async () => replicaReady,
      dnsIp: async () => 'primary-ip',
      setDnsIp: async (ip: string) => { calls.push(`dns:${ip}`); },
      timeoutMs: 30,
      pollMs: 5,
    },
  };
}

test('manual failover aborts before the DNS swap when the DR replica never becomes ready', async () => {
  const { calls, deps } = fakeDeps(false);
  const logs: string[] = [];
  const ok = await manualFailover((level, msg) => logs.push(`${level}:${msg}`), deps);
  assert.equal(ok, false);
  assert.deepEqual(calls, ['scale']);
  assert.ok(logs.some((l) => l.startsWith('error:') && /DNS NOT changed/.test(l)));
});

test('manual failover swaps DNS once the DR replica is running', async () => {
  const { calls, deps } = fakeDeps(true);
  const ok = await manualFailover(() => undefined, deps);
  assert.equal(ok, true);
  assert.equal(calls[0], 'scale');
  assert.ok(calls[1]?.startsWith('dns:'));
});