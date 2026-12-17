/**
 * Controller manual failover (fallback to the SRE agents): every gate must pass before the private DNS
 * cutover, and success is only reported once the on-prem client is verified on the DR region.
 *
 *  1 establish state   fresh DNS (classified + etag), DR APIM and DR Container App from ARM
 *  2 parity            APP_VERSION + image vs primary (ARM, else ApiProbe_CL + deployment image); drift blocks
 *                      unless the operator typed `accept drift <DR version>` bound to the observed values
 *  3 warm + ready      minReplicas ≥ 1, wait for the latest revision (not an older one) to be ready
 *  4 smoke             /opt/lab/smoke.sh <DR IP> on the on-prem VM: IP-pinned, authenticated, region + version
 *  5 revalidate        DNS etag, serving revision, parity values and smoke freshness unchanged
 *  6 cutover           If-Match PATCH of the A record (TTL preserved), re-read to confirm
 *  7 verify            normal DNS from the on-prem VM, N consecutive authenticated 200s after the cutover
 *
 * Front Door is never written: internet failover and failback stay on its health probes.
 */

import { HttpError, sleep } from './azure.js';
import { config } from './config.js';
import {
  acceptanceMatches,
  classifyDns,
  compareParity,
  driftPhrase,
  evaluateSmoke,
  type DriftAcceptanceInput,
  type DriftValues,
  type ParityResult,
  type PrimaryEvidence,
  parseSmoke,
  parseVerify,
  revisionProblem,
  type RevisionReadiness,
  sampleProblem,
  type SmokeCheckId,
  smokeCommand,
  VERIFY_SCRIPT,
} from './failover-checks.js';
import { vmRunCommand } from './inregion.js';
import { readApim, readAppIdentity, readDnsRecord, readRevision, setDnsIfMatch, updateAppTemplate, type AppIdentity } from './state.js';
import { primaryVersionEvidence } from './telemetry.js';
import type { ActionCheck, ActionFacts, ActionRecord, CheckStatus, RecoveryOutcome, Snapshot } from './types.js';

type Logger = (level: ActionRecord['log'][number]['level'], message: string) => void;

export interface FailoverTiming {
  primaryReadMs: number;
  readyTimeoutMs: number;
  pollMs: number;
  smokeAttempts: number;
  smokeRetryMs: number;
  smokeMaxAgeMs: number;
  verifyTimeoutMs: number;
  verifyRetryMs: number;
  samplesNeeded: number;
}

const DEFAULT_TIMING: FailoverTiming = {
  primaryReadMs: 20_000,
  readyTimeoutMs: 240_000,
  pollMs: 10_000,
  smokeAttempts: 3,
  smokeRetryMs: 20_000,
  smokeMaxAgeMs: 180_000,
  verifyTimeoutMs: 300_000,
  verifyRetryMs: 10_000,
  samplesNeeded: 3,
};

export interface FailoverDeps {
  readDns: () => Promise<{ ips: string[]; ttl?: number; etag?: string }>;
  setDnsIfMatch: (ip: string, etag: string) => Promise<void>;
  readDrApim: () => Promise<{ provisioningState: string } | undefined>;
  readDrApp: () => Promise<AppIdentity | undefined>;
  readDrRevision: (name: string) => Promise<RevisionReadiness | undefined>;
  setDrMinReplicas: (n: number) => Promise<void>;
  readPrimaryApp: () => Promise<{ version: string; image: string } | undefined>;
  primaryVersionEvidence: () => Promise<{ version: string; at: string } | undefined>;
  expectedImage: string;
  /** Runs the fixed smoke command for the given IP on the on-prem VM; returns stdout. */
  runSmoke: (ip: string) => Promise<string>;
  /** Runs the fixed client verification script on the on-prem VM; returns stdout. */
  runVerify: () => Promise<string>;
  internetState: () => string | undefined;
  now: () => number;
  sleep: (ms: number) => Promise<void>;
  timing?: Partial<FailoverTiming>;
}

export const CHECKS: { id: string; label: string }[] = [
  { id: 'dns-validate', label: 'Current DNS target validated' },
  { id: 'apim-dr', label: 'DR gateway provisioning successful' },
  { id: 'app-dr', label: 'DR Container App provisioned' },
  { id: 'parity', label: 'Application version parity confirmed' },
  { id: 'warm', label: 'DR backend warmed' },
  { id: 'ready', label: 'DR replica ready (serving revision)' },
  { id: 'smoke-health', label: 'Gateway health: HTTP 200' },
  { id: 'smoke-deep', label: 'Deep health: HTTP 200' },
  { id: 'smoke-orders', label: 'Authenticated Orders API: HTTP 200' },
  { id: 'smoke-apim-region', label: 'APIM region: Central US' },
  { id: 'smoke-backend-region', label: 'Backend region: centralus' },
  { id: 'smoke-version', label: 'Expected application version served' },
  { id: 'revalidate', label: 'Pre-cutover revalidation' },
  { id: 'dns-update', label: 'Private DNS updated' },
  { id: 'client-dns', label: 'Client DNS convergence confirmed' },
  { id: 'client-recovery', label: 'Authenticated client recovery confirmed' },
];

export type FailoverRecord = Pick<ActionRecord, 'user' | 'checks' | 'facts' | 'outcome'>;

class Stop extends Error {}

function withTimeout<T>(p: Promise<T>, ms: number, what: string): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    const t = setTimeout(() => reject(new Error(`${what} timed out after ${Math.round(ms / 1000)}s`)), ms);
    p.then(
      (v) => {
        clearTimeout(t);
        resolve(v);
      },
      (e: unknown) => {
        clearTimeout(t);
        reject(e);
      },
    );
  });
}

const sameValues = (a: DriftValues, b: DriftValues) =>
  a.drVersion === b.drVersion && a.drImage === b.drImage && a.primaryVersion === b.primaryVersion && a.primaryImage === b.primaryImage;

const errMessage = (e: unknown) => (e instanceof Error ? e.message : String(e));

export async function manualFailover(
  say: Logger,
  record: FailoverRecord,
  acceptDrift: DriftAcceptanceInput | undefined,
  deps: FailoverDeps,
): Promise<boolean> {
  const t: FailoverTiming = { ...DEFAULT_TIMING, ...(deps.timing ?? {}) };
  const iso = () => new Date(deps.now()).toISOString();
  record.checks = CHECKS.map((c): ActionCheck => ({ ...c, status: 'pending' }));
  const facts: ActionFacts = { dnsChanged: false, drWarmed: false };
  record.facts = facts;
  record.outcome = 'IN_PROGRESS';

  const set = (id: string, status: CheckStatus, detail?: string) => {
    const c = record.checks!.find((x) => x.id === id);
    if (!c) return;
    c.status = status;
    if (detail !== undefined) c.detail = detail;
    c.at = iso();
  };
  const finish = (outcome: RecoveryOutcome, nextSteps: string[] = []) => {
    record.outcome = outcome;
    if (nextSteps.length) facts.nextSteps = nextSteps;
    return outcome === 'RECOVERED';
  };
  const warmNote = () => (facts.drWarmed ? 'DR orders-api was warmed (minReplicas 1) and is left warm' : 'DR warm-up was not changed by this run');
  /** Stops before the cutover: DNS is untouched by definition. */
  const block = (id: string, status: CheckStatus, reason: string, nextSteps: string[] = []): never => {
    set(id, status, reason);
    say('error', `${reason} - DNS NOT changed (${config.apiHostname} stays on its current target). ${warmNote()}.`);
    finish('BLOCKED', [...nextSteps, ...(facts.drWarmed ? ['Run Manual failback (or set DR minReplicas back to 0) if you abandon this failover.'] : [])]);
    throw new Stop();
  };

  say('info', 'MANUAL FALLBACK - the SRE agents are the primary actors for failover. East US 2 → Central US.');
  let current = 'dns-validate';
  try {
    // ---------------------------------------------------------------- 1 establish state
    set('dns-validate', 'running');
    const dns = await deps.readDns();
    const cls = classifyDns(dns.ips, config.primaryIp, config.drIp);
    if (cls.target === 'unexpected')
      block('dns-validate', 'blocked', `Unexpected DNS state: ${cls.reason}`, [
        'Inspect the private DNS record - another operator or agent may be mid-recovery. The controller will not overwrite it.',
      ]);
    if (cls.target === 'primary' && !dns.etag) block('dns-validate', 'blocked', 'DNS record has no etag, so a conditional update is impossible');
    const alreadyOnDr = cls.target === 'dr';
    set('dns-validate', 'passed', `${dns.ips[0]} (${alreadyOnDr ? 'already on DR - verifying recovery, no DNS write' : 'primary'}), TTL ${dns.ttl ?? '?'}s`);
    say('ok', `DNS ${config.apiHostname} → ${dns.ips[0]} (${cls.target}), TTL ${dns.ttl ?? '?'}s`);

    current = 'apim-dr';
    set('apim-dr', 'running');
    const apim = await deps.readDrApim();
    if (!apim) block('apim-dr', 'failed', `DR APIM ${config.apimDr} not found`);
    if (apim!.provisioningState !== 'Succeeded') block('apim-dr', 'failed', `DR APIM provisioning state is ${apim!.provisioningState}`);
    set('apim-dr', 'passed', `${config.apimDr}: Succeeded`);

    current = 'app-dr';
    set('app-dr', 'running');
    let drApp = await deps.readDrApp();
    if (!drApp) block('app-dr', 'failed', 'DR orders-api Container App not found');
    // An in-flight update (e.g. a just-finished failback scaling DR to 0) makes any PATCH fail with 409 - wait it out.
    const settleBy = deps.now() + t.readyTimeoutMs;
    while (drApp && !/^(Succeeded|Failed|Canceled)$/i.test(drApp.provisioningState) && deps.now() < settleBy) {
      set('app-dr', 'running', `provisioning ${drApp.provisioningState} - waiting for the in-flight operation`);
      await deps.sleep(t.pollMs);
      drApp = await deps.readDrApp();
    }
    if (!drApp) block('app-dr', 'failed', 'DR orders-api Container App not found');
    if (/^(Failed|Canceled)$/i.test(drApp!.provisioningState)) block('app-dr', 'failed', `DR orders-api provisioning state is ${drApp!.provisioningState}`);
    if (drApp!.provisioningState !== 'Succeeded')
      block('app-dr', 'timed_out', `DR orders-api still ${drApp!.provisioningState} after ${Math.round(t.readyTimeoutMs / 1000)}s`, [
        'Another operation is updating the DR app. Wait for it to finish, then retry.',
      ]);
    set('app-dr', 'passed', `${drApp!.provisioningState}, revision ${drApp!.latestRevision}, ${drApp!.version} / ${drApp!.image}`);
    const dr = drApp!;

    // ---------------------------------------------------------------- 2 parity (S04 semantics)
    current = 'parity';
    set('parity', 'running');
    const observeParity = async (quiet = false): Promise<ParityResult & { source: string }> => {
      let primary: PrimaryEvidence;
      try {
        const p = await withTimeout(deps.readPrimaryApp(), t.primaryReadMs, 'primary Container App read');
        if (!p) throw new Error('primary orders-api not found');
        primary = { version: p.version, image: p.image, source: 'primary Container App (live ARM read)' };
      } catch (error) {
        if (!quiet) say('warn', `Primary control plane unavailable (${errMessage(error)}) - using fallback evidence.`);
        const ev = await deps.primaryVersionEvidence().catch(() => undefined);
        const age = ev ? Math.max(0, Math.round((deps.now() - Date.parse(ev.at)) / 60_000)) : undefined;
        primary = {
          version: ev?.version,
          image: deps.expectedImage || undefined,
          ageMinutes: age,
          source: [
            ev ? `version from ApiProbe_CL East US 2 sample ${age} min old` : 'no known-good East US 2 probe sample in the last 60 min',
            deps.expectedImage ? 'image from deployment configuration (EXPECTED_APP_IMAGE)' : 'no expected image configured',
          ].join('; '),
        };
      }
      const dr2 = quiet ? await deps.readDrApp() : dr;
      return { ...compareParity(primary, { version: dr2?.version ?? '', image: dr2?.image ?? '' }), source: primary.source };
    };
    const parity = await observeParity();
    facts.drift = { status: parity.status, ...parity.values, primarySource: parity.source, details: parity.details, phrase: driftPhrase(parity.values.drVersion) };
    if (parity.status === 'match') {
      set('parity', 'passed', `${parity.values.drVersion} / ${parity.values.drImage} on both regions (${parity.source})`);
      say('ok', `Configuration parity confirmed: ${parity.values.drVersion} (${parity.source})`);
    } else if (acceptanceMatches(acceptDrift, parity.values)) {
      facts.driftAcceptance = { by: record.user, at: iso(), values: { ...parity.values } };
      set('parity', 'passed', `Drift accepted by ${record.user}: ${parity.details.join('; ')}`);
      say('warn', `Operator ${record.user} explicitly accepted ${parity.status === 'drift' ? 'drift' : 'unverified parity'}: ${parity.details.join('; ')}. Health and authentication gates still apply.`);
    } else {
      const what = parity.status === 'drift' ? 'Configuration drift between primary and DR' : 'Configuration parity could not be established';
      block(
        'parity',
        parity.status === 'drift' ? 'blocked' : 'unknown',
        `${what}: ${parity.details.join('; ')}${acceptDrift ? ' (the submitted acceptance does not match the observed values - re-review and accept again)' : ''}`,
        [
          parity.status === 'drift'
            ? 'Failing over now would serve customers a different application version than primary. Align DR first (reset S04 or redeploy DR), then retry.'
            : `Primary evidence: ${parity.source}. Restore evidence or verify the versions manually.`,
          `To fail over anyway, accept deliberately by typing "${driftPhrase(parity.values.drVersion)}" - acceptance is bound to these exact values.`,
        ],
      );
    }

    // ---------------------------------------------------------------- 3 warm + revision-exact readiness
    current = 'warm';
    set('warm', 'running');
    if (dr.minReplicas < 1) {
      await deps.setDrMinReplicas(1);
      facts.drWarmed = true;
      set('warm', 'passed', `minReplicas ${dr.minReplicas} → 1`);
      say('ok', 'DR orders-api minReplicas → 1');
    } else {
      set('warm', 'passed', `minReplicas already ${dr.minReplicas} - no update`);
      say('info', `DR orders-api minReplicas already ${dr.minReplicas} - no update`);
    }

    current = 'ready';
    set('ready', 'running');
    let serving = '';
    let why = 'not checked yet';
    const readyDeadline = deps.now() + t.readyTimeoutMs;
    while (deps.now() < readyDeadline) {
      const app = await deps.readDrApp();
      if (!app) why = 'DR app not found';
      else if (app.provisioningState !== 'Succeeded') why = `app provisioning ${app.provisioningState}`;
      else if (app.minReplicas < 1) why = 'app template still has minReplicas 0';
      else if (!app.latestRevision || app.latestReadyRevision !== app.latestRevision)
        why = `latest revision ${app.latestRevision || '?'} not ready yet (ready: ${app.latestReadyRevision || 'none'})`;
      else {
        const problem = revisionProblem(await deps.readDrRevision(app.latestRevision), { version: dr.version, image: dr.image });
        if (!problem) {
          serving = app.latestRevision;
          break;
        }
        why = `${app.latestRevision}: ${problem}`;
      }
      await deps.sleep(t.pollMs);
    }
    if (!serving)
      block('ready', 'timed_out', `DR orders-api has no ready replica on its latest revision after ${Math.round(t.readyTimeoutMs / 1000)}s (${why})`, [
        'Check the DR Container App revisions and logs, then retry.',
      ]);
    set('ready', 'passed', `${serving} running, healthy`);
    say('ok', `DR replica ready on revision ${serving}`);

    // ---------------------------------------------------------------- 4 authenticated IP-pinned smoke test
    current = 'smoke-health';
    const smokeIds: SmokeCheckId[] = ['smoke-health', 'smoke-deep', 'smoke-orders', 'smoke-apim-region', 'smoke-backend-region', 'smoke-version'];
    for (const id of smokeIds) set(id, 'running');
    let smokeAt = 0;
    for (let attempt = 1; attempt <= t.smokeAttempts; attempt++) {
      let out: string;
      try {
        out = await deps.runSmoke(config.drIp);
      } catch (error) {
        if (error instanceof HttpError && (error.status === 401 || error.status === 403))
          block('smoke-orders', 'failed', `The controller identity cannot run the smoke test on ${config.onpremVm} (HTTP ${error.status})`, [
            'Grant the controller Run Command on the on-prem VM via Terraform (controller_action_scopes).',
          ]);
        if (attempt >= t.smokeAttempts) block('smoke-orders', 'failed', `Smoke test could not run: ${errMessage(error)}`);
        say('warn', `Smoke attempt ${attempt} could not run (${errMessage(error)}) - retrying`);
        await deps.sleep(t.smokeRetryMs);
        continue;
      }
      const ev = evaluateSmoke(parseSmoke(out), { ip: config.drIp, version: dr.version });
      for (const id of smokeIds) set(id, ev.checks[id].ok ? 'passed' : 'failed', ev.checks[id].detail);
      if (ev.ok) {
        smokeAt = deps.now();
        say('ok', `DR smoke test passed against ${config.drIp}: health, deep health and authenticated orders 200 from Central US / centralus, version ${dr.version}`);
        break;
      }
      const failedId = smokeIds.find((id) => !ev.checks[id].ok) ?? 'smoke-orders';
      if (!ev.transient || attempt >= t.smokeAttempts)
        block(failedId, 'failed', `DR smoke test failed${attempt > 1 ? ` after ${attempt} attempts` : ''}: ${ev.problems.join('; ')}`, [
          'Investigate the DR gateway / backend (scripts/failover.ps1 -WhatIf, or /opt/lab/smoke.sh on the on-prem VM), then retry.',
        ]);
      say('warn', `Smoke attempt ${attempt} transient failure (${ev.problems.join('; ')}) - retrying`);
      for (const id of smokeIds) set(id, 'running');
      await deps.sleep(t.smokeRetryMs);
    }

    // ---------------------------------------------------------------- 5 revalidate immediately before the cutover
    current = 'revalidate';
    set('revalidate', 'running');
    if (deps.now() - smokeAt > t.smokeMaxAgeMs)
      block('revalidate', 'timed_out', `Smoke evidence is ${Math.round((deps.now() - smokeAt) / 1000)}s old (limit ${t.smokeMaxAgeMs / 1000}s)`, ['Retry the failover.']);
    const dns2 = await deps.readDns();
    if (dns2.ips.join(',') !== dns.ips.join(',') || (!alreadyOnDr && dns2.etag !== dns.etag))
      block('revalidate', 'blocked', `DNS changed during the readiness checks (${dns.ips.join(',')} → ${dns2.ips.join(',') || 'none'}) - another recovery may be in progress`, [
        'Do not overwrite another operator decision: review the record, then retry.',
      ]);
    const app2 = await deps.readDrApp();
    if (!app2 || app2.latestRevision !== serving || app2.latestReadyRevision !== serving)
      block('revalidate', 'blocked', `DR serving revision changed (${serving} → ${app2?.latestRevision ?? 'none'})`, ['Retry so the new revision is validated.']);
    const parity2 = await observeParity(true);
    if (!sameValues(parity2.values, parity.values))
      block(
        'revalidate',
        'blocked',
        `Configuration changed since it was validated (${parity.values.drVersion}/${parity.values.primaryVersion} → ${parity2.values.drVersion}/${parity2.values.primaryVersion})${facts.driftAcceptance ? ' - the drift acceptance is no longer valid' : ''}`,
        ['Retry and review the new configuration.'],
      );
    set('revalidate', 'passed', 'DNS, serving revision, configuration and smoke evidence unchanged');

    // ---------------------------------------------------------------- 6 cutover
    current = 'dns-update';
    let cutoverAt = deps.now();
    if (alreadyOnDr) {
      set('dns-update', 'passed', `already ${config.drIp} - no write`);
      say('info', 'DNS already on DR - no write; verifying client recovery.');
    } else {
      set('dns-update', 'running');
      try {
        await deps.setDnsIfMatch(config.drIp, dns.etag!);
      } catch (error) {
        if (error instanceof HttpError && error.status === 412)
          block('dns-update', 'blocked', 'DNS record changed concurrently (If-Match precondition failed)', ['Another operator or agent changed the record - review it before retrying.']);
        throw error;
      }
      cutoverAt = deps.now();
      const after = await deps.readDns();
      if (after.ips.length !== 1 || after.ips[0] !== config.drIp) {
        set('dns-update', 'failed', `record reads ${after.ips.join(',') || 'empty'} after the update`);
        say('error', `DNS update did not take effect (record reads ${after.ips.join(',') || 'empty'}).`);
        return finish('FAILED', ['Inspect the private DNS record before retrying.']);
      }
      facts.dnsChanged = true;
      set('dns-update', 'passed', `${config.apiHostname} → ${config.drIp}, TTL ${after.ttl ?? dns.ttl ?? '?'}s preserved`);
      say('ok', `${config.apiHostname} → ${config.drIp} (conditional update, TTL ${after.ttl ?? dns.ttl ?? '?'}s)`);
    }
    facts.cutoverAt = new Date(cutoverAt).toISOString();
    record.outcome = 'CUTOVER_PENDING_VERIFICATION';

    // ---------------------------------------------------------------- 7 client verification over normal DNS
    current = 'client-recovery';
    set('client-dns', 'running');
    set('client-recovery', 'running');
    say('info', `Verifying from the on-prem client over normal DNS (TTL ${dns.ttl ?? '?'}s; up to ${Math.round(t.verifyTimeoutMs / 1000)}s)...`);
    let streak = 0;
    let dnsSeen = false;
    let lastProblem = 'no client sample yet';
    const verifyDeadline = deps.now() + t.verifyTimeoutMs;
    while (deps.now() < verifyDeadline && streak < t.samplesNeeded) {
      let out = '';
      try {
        out = await deps.runVerify();
      } catch (error) {
        lastProblem = `verification could not run: ${errMessage(error)}`;
        streak = 0;
      }
      const { samples } = parseVerify(out);
      if (out && samples.length === 0) lastProblem = 'verification output missing or malformed';
      for (const s of samples) {
        if (s.at >= Math.floor(cutoverAt / 1000) * 1000 && s.resolved === config.drIp) dnsSeen = true;
        const problem = sampleProblem(s, { drIp: config.drIp, version: dr.version, notBefore: Math.floor(cutoverAt / 1000) * 1000 });
        if (problem) {
          streak = 0;
          lastProblem = problem;
        } else streak++;
      }
      if (dnsSeen) set('client-dns', 'passed', `${config.apiHostname} resolves to ${config.drIp} on the on-prem client`);
      if (streak < t.samplesNeeded) await deps.sleep(t.verifyRetryMs);
    }

    facts.internet = deps.internetState();
    if (facts.internet) say('info', `Internet (Front Door, independent): ${facts.internet}`);
    say('info', 'Front Door is not modified - it fails over and back on its own health probes.');

    if (streak >= t.samplesNeeded) {
      set('client-recovery', 'passed', `${streak} consecutive authenticated 200s via Central US / centralus, version ${dr.version}`);
      say('ok', `Internal recovery verified: ${streak} consecutive authenticated client requests served by Central US.`);
      say('info', 'APIM DR stays on its current SKU - promote it with scripts/failover.ps1 -PromoteApim if needed.');
      return finish('RECOVERED');
    }
    if (!dnsSeen) set('client-dns', 'timed_out', `client still not resolving ${config.drIp}: ${lastProblem}`);
    set('client-recovery', 'timed_out', lastProblem);
    say(
      'error',
      `Client recovery NOT verified within ${Math.round(t.verifyTimeoutMs / 1000)}s: ${lastProblem}. ${facts.dnsChanged ? 'DNS HAS been changed to DR' : 'DNS was already on DR'}; DR stays warm.`,
    );
    return finish('DEGRADED', [
      `${config.apiHostname} points to DR (${config.drIp}); DNS is NOT reverted automatically.`,
      'Investigate the reported problem, then run Manual failover again - it detects DNS already on DR and only re-verifies (no DNS write).',
    ]);
  } catch (error) {
    if (error instanceof Stop) return false;
    set(current, 'failed', errMessage(error));
    say('error', `Manual failover error at "${CHECKS.find((c) => c.id === current)?.label ?? current}": ${errMessage(error)}. DNS ${facts.dnsChanged ? 'HAS been changed to DR' : 'NOT changed'}. ${warmNote()}.`);
    return finish('FAILED', [facts.dnsChanged ? 'DNS points to DR - re-run Manual failover to verify recovery.' : 'Fix the error and retry.']);
  }
}

export function describeInternet(snap: Snapshot | undefined): string | undefined {
  const c = snap?.clients.internet;
  if (!c) return undefined;
  const where = c.path === 'primary' ? 'East US 2' : c.path === 'dr' ? 'Central US' : c.path;
  return `${where}${c.last ? ` (last probe HTTP ${c.last.status} at ${c.last.at})` : ''}`;
}

export function liveFailoverDeps(snapshot: () => Snapshot | undefined): FailoverDeps {
  return {
    readDns: readDnsRecord,
    setDnsIfMatch,
    readDrApim: () => readApim(config.rgDr, config.apimDr),
    readDrApp: () => readAppIdentity(config.rgDr),
    readDrRevision: (name) => readRevision(config.rgDr, name),
    setDrMinReplicas: (n) =>
      updateAppTemplate(config.rgDr, (tpl) => {
        tpl.scale = { ...(tpl.scale ?? {}), minReplicas: Math.max(tpl.scale?.minReplicas ?? 0, n) };
      }),
    readPrimaryApp: async () => {
      const a = await readAppIdentity(config.rgPrimary);
      return a && { version: a.version, image: a.image };
    },
    primaryVersionEvidence,
    expectedImage: config.expectedAppImage,
    runSmoke: (ip) => vmRunCommand(smokeCommand(ip), 180_000),
    runVerify: () => vmRunCommand(VERIFY_SCRIPT, 180_000),
    internetState: () => describeInternet(snapshot()),
    now: Date.now,
    sleep: async (ms) => {
      await sleep(ms);
    },
  };
}
