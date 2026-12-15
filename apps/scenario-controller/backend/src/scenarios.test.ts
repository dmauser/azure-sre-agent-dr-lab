import assert from 'node:assert/strict';
import { test } from 'node:test';
import { scenarios, startAction } from './scenarios.js';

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
