import assert from 'node:assert/strict';
import { test } from 'node:test';
import { config } from './config.js';
import { deriveRunbook, type RunbookInput } from './runbook.js';

const now = Date.parse('2026-12-16T19:20:00Z');
const sample = (apimRegion: string) => ({ at: new Date(now).toISOString(), status: 200, apimRegion, backendRegion: '', latencyMs: 50 });
const origins = (primary: 'Enabled' | 'Disabled') => [
  { name: config.afdPrimaryOrigin, region: 'primary' as const, enabledState: primary, priority: 1, host: 'agw-eus2' },
  { name: config.afdDrOrigin, region: 'dr' as const, enabledState: 'Enabled', priority: 2, host: 'agw-cus' },
];
const input = (over: Partial<RunbookInput>): RunbookInput => ({
  now,
  dnsTarget: 'dr',
  origins: origins('Enabled'),
  drApp: { minReplicas: 1, maxReplicas: 3, runningReplicas: 1, latestReadyRevision: 'r1', provisioningState: 'Succeeded', runningStatus: 'Running', appVersion: '1.0.0' },
  faults: { chaosRule: true, frontDoorDeny: false, peeringsBlocked: false, serviceHealthActive: false },
  alerts: [],
  changes: [],
  series: [[], [], []],
  internal: sample('Central US'),
  internet: sample('Central US'),
  ...over,
});
const stepOf = (rb: ReturnType<typeof deriveRunbook>, key: string) => [...rb.failover, ...rb.failback].find((s) => s.key === key);

test('clocks reset hides earlier drills: no impact start, normal phase', () => {
  const drill = new Date(now - 2 * 3_600_000).toISOString();
  const base = input({
    dnsTarget: 'primary',
    drApp: { minReplicas: 0, maxReplicas: 3, runningReplicas: 0, latestReadyRevision: 'r1', provisioningState: 'Succeeded', runningStatus: 'Running', appVersion: '1.0.0' },
    faults: { chaosRule: false, frontDoorDeny: false, peeringsBlocked: false, serviceHealthActive: false },
    series: [[{ t: drill, ok: 0, total: 1, okPrimary: 0, okDr: 0 } as never], [], []],
    alerts: [{ name: 'apim-unreachable', firedAt: drill } as never],
    internal: sample('East US 2'),
    internet: sample('East US 2'),
  });
  assert.ok(deriveRunbook(base).impactStart, 'without a reset the drill drives the clocks');
  const rb = deriveRunbook({ ...base, clocksReset: { at: now - 60_000, by: 'demo' } });
  assert.equal(rb.impactStart, undefined);
  assert.equal(rb.rtoSeconds, undefined);
  assert.equal(rb.phase, 'normal');
  assert.equal(rb.clocksResetBy, 'demo');
});

test('internet failover is done by Front Door itself while the primary origin stays Enabled', () => {
  const afd = stepOf(deriveRunbook(input({})), 'afd');
  assert.equal(afd?.status, 'done');
  assert.equal(afd?.actor, 'Front Door');
  assert.match(afd?.detail ?? '', /health probes/);
});

test('internet failback is automatic once Front Door serves East US 2, no origin re-enable step required', () => {
  const back = stepOf(deriveRunbook(input({ internet: sample('East US 2') })), 'afd-back');
  assert.equal(back?.status, 'done');
  assert.equal(back?.actor, 'Front Door');
});

test('a manually Disabled primary origin is reported as a pin that blocks the automatic return', () => {
  const back = stepOf(deriveRunbook(input({ origins: origins('Disabled') })), 'afd-back');
  assert.equal(back?.status, 'pending');
  assert.match(back?.detail ?? '', /manual pin/);
});
