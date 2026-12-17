import assert from 'node:assert/strict';
import { test } from 'node:test';
import { acceptanceMatches, classifyDns, compareParity, evaluateSmoke, parseSmoke, parseVerify, smokeCommand } from './failover-checks.js';

const DR = '10.20.1.4';
const smoke = (apim = 'Central US', orders = 200, result = 'PASS') =>
  `gateway=${DR} host=api.contoso.internal\nhealth status=200 time=0.1s apim=${apim} backend=? version=?\n` +
  `deep status=200 time=0.1s apim=${apim} backend=centralus version=1.0.0\norders status=${orders} time=0.2s apim=${apim} backend=centralus version=1.0.0\nRESULT ${result}\n`;

test('smokeCommand only runs the installed script against a validated IPv4', () => {
  assert.equal(smokeCommand(DR), '/opt/lab/smoke.sh 10.20.1.4\n');
  for (const bad of ['10.20.1.4; rm -rf /', '$(id)', '10.20.1', 'api.contoso.internal', '999.1.1.1']) assert.throws(() => smokeCommand(bad));
});

test('parseSmoke keeps multi-word APIM regions and evaluateSmoke passes a clean DR run', () => {
  const p = parseSmoke(smoke());
  assert.equal(p.lines.orders?.apim, 'Central US');
  const ev = evaluateSmoke(p, { ip: DR, version: '1.0.0' });
  assert.equal(ev.ok, true, ev.problems.join('; '));
});

test('RESULT FAIL fails even when every parsed line looks healthy', () => {
  const ev = evaluateSmoke(parseSmoke(smoke('Central US', 200, 'FAIL')), { ip: DR, version: '1.0.0' });
  assert.equal(ev.ok, false);
  assert.equal(ev.transient, false);
});

test('502/503/504/000 are transient; 401 and wrong region are deterministic', () => {
  assert.equal(evaluateSmoke(parseSmoke(smoke('Central US', 503, 'FAIL')), { ip: DR, version: '1.0.0' }).transient, true);
  assert.equal(evaluateSmoke(parseSmoke(smoke('Central US', 401, 'FAIL')), { ip: DR, version: '1.0.0' }).transient, false);
  assert.equal(evaluateSmoke(parseSmoke(smoke('East US 2')), { ip: DR, version: '1.0.0' }).ok, false);
});

test('classifyDns recognises primary, DR and anything else as unexpected', () => {
  assert.equal(classifyDns(['10.10.1.4'], '10.10.1.4', DR).target, 'primary');
  assert.equal(classifyDns([DR], '10.10.1.4', DR).target, 'dr');
  assert.equal(classifyDns(['10.99.0.1'], '10.10.1.4', DR).target, 'unexpected');
  assert.equal(classifyDns([], '10.10.1.4', DR).target, 'unexpected');
});

test('parity ignores nothing but version + image, and missing evidence is unknown, not drift', () => {
  assert.equal(compareParity({ version: '1.0.0', image: 'a', source: 'x' }, { version: '1.0.0', image: 'a' }).status, 'match');
  assert.equal(compareParity({ version: '1.0.0', image: 'a', source: 'x' }, { version: '1.0.0', image: 'b' }).status, 'drift');
  assert.equal(compareParity({ source: 'none' }, { version: '1.0.0', image: 'a' }).status, 'unknown');
});

test('drift acceptance is bound to the phrase AND every observed value', () => {
  const observed = { drVersion: '0.9.0-stale', drImage: 'img', primaryVersion: '1.0.0', primaryImage: 'img' };
  assert.equal(acceptanceMatches({ ...observed, phrase: 'accept drift 0.9.0-stale' }, observed), true);
  assert.equal(acceptanceMatches({ ...observed, phrase: 'confirm' }, observed), false);
  assert.equal(acceptanceMatches({ ...observed, primaryVersion: '0.9.9', phrase: 'accept drift 0.9.0-stale' }, observed), false);
  assert.equal(acceptanceMatches({ ...observed, drImage: 'other', phrase: 'accept drift 0.9.0-stale' }, observed), false);
  assert.equal(acceptanceMatches(undefined, observed), false);
});

test('parseVerify reads samples and the completion marker', () => {
  const v = parseVerify('sample at=1700000000 resolved=10.20.1.4 status=200 apim=Central US backend=centralus version=1.0.0\nVERIFY DONE\n');
  assert.equal(v.complete, true);
  assert.equal(v.samples[0]?.at, 1_700_000_000_000);
  assert.equal(v.samples[0]?.apim, 'Central US');
});
