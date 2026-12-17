/**
 * Pure readiness logic for the controller's manual failover: DNS classification, configuration
 * parity / drift acceptance, smoke-test and client-verification parsing. No Azure calls here, so
 * every gate is unit-testable; failover.ts wires these to ARM, Log Analytics and VM Run Command.
 */

import { regionOf } from './config.js';

// ------------------------------------------------------------------ DNS

export type DnsTarget = 'primary' | 'dr' | 'unexpected';

export function classifyDns(ips: string[], primaryIp: string, drIp: string): { target: DnsTarget; reason?: string } {
  if (ips.length === 0) return { target: 'unexpected', reason: 'the A record has no address' };
  if (ips.length > 1) return { target: 'unexpected', reason: `the A record has ${ips.length} addresses (${ips.join(', ')})` };
  if (ips[0] === primaryIp) return { target: 'primary' };
  if (ips[0] === drIp) return { target: 'dr' };
  return { target: 'unexpected', reason: `the A record points to ${ips[0]}, which is neither the primary (${primaryIp}) nor the DR (${drIp}) gateway` };
}

// ------------------------------------------------------------------ parity / drift

export interface DriftValues {
  drVersion: string;
  drImage: string;
  primaryVersion: string;
  primaryImage: string;
}

export interface PrimaryEvidence {
  version?: string;
  image?: string;
  /** Where the primary values came from (ARM, ApiProbe_CL, deployment configuration). */
  source: string;
  /** Age of the version evidence in minutes, when it is not a live read. */
  ageMinutes?: number;
}

export type ParityStatus = 'match' | 'drift' | 'unknown';

export interface ParityResult {
  status: ParityStatus;
  values: DriftValues;
  /** Human-readable differences or missing evidence. */
  details: string[];
}

export const UNKNOWN = 'unknown';

/** Compares only APP_VERSION and image - REGION, REGION_ROLE and replica counts differ by design. */
export function compareParity(primary: PrimaryEvidence, dr: { version: string; image: string }): ParityResult {
  const values: DriftValues = {
    drVersion: dr.version || UNKNOWN,
    drImage: dr.image || UNKNOWN,
    primaryVersion: primary.version || UNKNOWN,
    primaryImage: primary.image || UNKNOWN,
  };
  const details: string[] = [];
  let drift = false;
  let unknown = false;
  for (const [label, p, d] of [
    ['APP_VERSION', values.primaryVersion, values.drVersion],
    ['image', values.primaryImage, values.drImage],
  ] as const) {
    if (p === UNKNOWN || d === UNKNOWN) {
      unknown = true;
      details.push(`${label}: ${p === UNKNOWN ? 'primary value unavailable' : 'DR value unavailable'} (primary ${p}, DR ${d})`);
    } else if (p !== d) {
      drift = true;
      details.push(`${label}: primary ${p} ≠ DR ${d}`);
    }
  }
  return { status: drift ? 'drift' : unknown ? 'unknown' : 'match', values, details };
}

/** The controller equivalent of the agents' `accept drift <DR version>` convention. */
export const driftPhrase = (drVersion: string) => `accept drift ${drVersion}`;

export interface DriftAcceptanceInput extends DriftValues {
  phrase: string;
}

/**
 * Acceptance is bound to every observed value, not just the phrase: a redeploy of either region
 * between the blocked attempt and the accepted one invalidates it.
 */
export function acceptanceMatches(acceptance: DriftAcceptanceInput | undefined, observed: DriftValues): boolean {
  if (!acceptance) return false;
  if (acceptance.phrase.trim() !== driftPhrase(observed.drVersion)) return false;
  return (
    acceptance.drVersion === observed.drVersion &&
    acceptance.drImage === observed.drImage &&
    acceptance.primaryVersion === observed.primaryVersion &&
    acceptance.primaryImage === observed.primaryImage
  );
}

// ------------------------------------------------------------------ revision readiness

export interface RevisionReadiness {
  runningState: string;
  healthState: string;
  provisioningState: string;
  replicas: number;
  minReplicas: number;
  version: string;
  image: string;
}

/** Why a revision is not the warmed, serving DR revision, or undefined when it is. */
export function revisionProblem(rev: RevisionReadiness | undefined, expected: { version: string; image: string }): string | undefined {
  if (!rev) return 'revision not found';
  if (!/^(Provisioned|Succeeded)$/i.test(rev.provisioningState)) return `revision provisioning ${rev.provisioningState || 'unknown'}`;
  if (!/^Running/i.test(rev.runningState)) return `revision running state ${rev.runningState || 'unknown'}`;
  if (/^Unhealthy$/i.test(rev.healthState)) return 'revision health Unhealthy';
  if (rev.minReplicas < 1) return `revision has minReplicas ${rev.minReplicas} (not the warmed revision)`;
  if (rev.replicas < 1) return 'no running replica yet';
  if (rev.version !== expected.version || rev.image !== expected.image)
    return `revision runs ${rev.version}/${rev.image}, expected ${expected.version}/${expected.image}`;
  return undefined;
}

// ------------------------------------------------------------------ smoke test (/opt/lab/smoke.sh <ip>)

const IPV4 = /^(25[0-5]|2[0-4]\d|1?\d?\d)(\.(25[0-5]|2[0-4]\d|1?\d?\d)){3}$/;

/** The only command the controller sends for the smoke test: the installed script with a validated IP. */
export function smokeCommand(ip: string): string {
  if (!IPV4.test(ip)) throw new Error(`Refusing to run the smoke test against a non-IPv4 target: ${ip}`);
  return `/opt/lab/smoke.sh ${ip}\n`;
}

export interface SmokeLine {
  status: number;
  apim: string;
  backend: string;
  version: string;
}

export interface SmokeParse {
  gateway?: string;
  result?: 'PASS' | 'FAIL';
  lines: Partial<Record<'health' | 'deep' | 'orders', SmokeLine>>;
}

export function parseSmoke(stdout: string): SmokeParse {
  const parsed: SmokeParse = { lines: {} };
  for (const raw of stdout.split(/\r?\n/)) {
    const line = raw.trim();
    const gw = /^gateway=(\S+)/.exec(line);
    if (gw) parsed.gateway = gw[1];
    const res = /^RESULT (PASS|FAIL)$/.exec(line);
    if (res) parsed.result = res[1] as 'PASS' | 'FAIL';
    const m = /^(health|deep|orders) status=(\d{3}) time=\S* apim=(.*?) backend=(\S*) version=(\S*)$/.exec(line);
    if (m) parsed.lines[m[1] as 'health' | 'deep' | 'orders'] = { status: Number(m[2]), apim: m[3]!, backend: m[4]!, version: m[5]! };
  }
  return parsed;
}

export type SmokeCheckId = 'smoke-health' | 'smoke-deep' | 'smoke-orders' | 'smoke-apim-region' | 'smoke-backend-region' | 'smoke-version';

export interface SmokeEvaluation {
  ok: boolean;
  /** Worth one more attempt (cold start, 502/503/504, timeout) rather than a deterministic failure. */
  transient: boolean;
  checks: Record<SmokeCheckId, { ok: boolean; detail: string }>;
  problems: string[];
}

const TRANSIENT_STATUS = new Set([0, 502, 503, 504]);
export const isTransientStatus = (status: number) => TRANSIENT_STATUS.has(status);

export function evaluateSmoke(parsed: SmokeParse, expected: { ip: string; version: string }): SmokeEvaluation {
  const problems: string[] = [];
  const checks = {} as SmokeEvaluation['checks'];
  let transient = false;
  let deterministic = false;

  const formatOk = parsed.gateway === expected.ip && parsed.result !== undefined;
  if (parsed.gateway !== expected.ip)
    problems.push(parsed.gateway ? `smoke test targeted ${parsed.gateway}, not ${expected.ip}` : 'smoke test output is missing or malformed (no gateway line)');
  if (parsed.result === undefined) problems.push('smoke test output is incomplete (no RESULT line)');

  for (const [id, key, label] of [
    ['smoke-health', 'health', 'Gateway health'],
    ['smoke-deep', 'deep', 'Deep health'],
    ['smoke-orders', 'orders', 'Authenticated Orders API'],
  ] as const) {
    const l = parsed.lines[key];
    if (!l) {
      checks[id] = { ok: false, detail: 'no result in smoke output' };
      problems.push(`${label}: no result`);
      deterministic = true;
      continue;
    }
    const ok = l.status === 200;
    checks[id] = { ok, detail: `HTTP ${l.status === 0 ? '000 (connection, DNS or TLS failure)' : l.status}` };
    if (!ok) {
      problems.push(`${label}: HTTP ${l.status}`);
      if (isTransientStatus(l.status)) transient = true;
      else deterministic = true;
    }
  }

  // APIM region must be Central US wherever the gateway reported it; the Orders call must report it.
  const orders = parsed.lines.orders;
  const apimSeen = (['health', 'deep', 'orders'] as const)
    .map((k) => parsed.lines[k]?.apim)
    .filter((a): a is string => !!a && a !== '?');
  const wrongApim = apimSeen.filter((a) => regionOf(a) !== 'dr');
  const apimOk = !!orders && orders.apim !== '?' && regionOf(orders.apim) === 'dr' && wrongApim.length === 0;
  checks['smoke-apim-region'] = { ok: apimOk, detail: orders?.apim && orders.apim !== '?' ? `x-apim-region: ${wrongApim[0] ?? orders.apim}` : 'x-apim-region missing' };
  if (!apimOk && orders?.status === 200) {
    problems.push(`APIM region ${wrongApim[0] ?? orders.apim} is not Central US`);
    deterministic = true;
  }

  const backendOk = !!orders && orders.backend.toLowerCase().replace(/\s/g, '') === 'centralus';
  checks['smoke-backend-region'] = { ok: backendOk, detail: orders && orders.backend !== '?' ? `x-backend-region: ${orders.backend}` : 'x-backend-region missing' };
  if (!backendOk && orders?.status === 200) {
    problems.push(`backend region ${orders.backend} is not centralus`);
    deterministic = true;
  }

  const versionOk = !!orders && orders.version === expected.version;
  checks['smoke-version'] = { ok: versionOk, detail: orders && orders.version !== '?' ? `x-app-version: ${orders.version} (expected ${expected.version})` : 'x-app-version missing' };
  if (!versionOk && orders?.status === 200) {
    problems.push(`application version ${orders.version} is not the expected ${expected.version}`);
    deterministic = true;
  }

  const allOk = formatOk && parsed.result === 'PASS' && Object.values(checks).every((c) => c.ok);
  if (!allOk && parsed.result === 'PASS' && problems.length === 0) problems.push('smoke test reported PASS but a required check is missing');
  if (!allOk && parsed.result === 'FAIL' && problems.length === 0) problems.push('smoke test reported RESULT FAIL');
  if (!formatOk) deterministic = deterministic || parsed.gateway !== undefined;
  return { ok: allOk, transient: !allOk && transient && !deterministic, checks, problems };
}

// ------------------------------------------------------------------ post-cutover client verification

/**
 * Fixed client-side check: normal DNS resolution (no --resolve), managed-identity token, CA-pinned TLS.
 * Prints one `sample` line per request; never prints the token.
 */
export const VERIFY_SCRIPT = `set -uo pipefail
source /etc/lab/probe.env
TOKEN=$(curl -s --max-time 5 -H Metadata:true "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=$API_AUDIENCE&client_id=$IDENTITY_CLIENT_ID" | jq -r '.access_token // empty')
[[ -z "$TOKEN" ]] && echo "WARN no managed identity token"
for i in 1 2 3 4; do
  resolved=$(getent ahostsv4 "$API_HOSTNAME" | awk 'NR==1{print $1}')
  hdr=$(mktemp)
  out=$(curl -s -o /dev/null -D "$hdr" --max-time 20 -w '%{http_code}' --cacert /etc/ssl/lab/ca.pem -H "Authorization: Bearer $TOKEN" "https://$API_HOSTNAME/orders-api/orders" 2>/dev/null) || out=000
  apim=$(grep -i '^x-apim-region:' "$hdr" | head -1 | cut -d' ' -f2- | tr -d '\\r')
  backend=$(grep -i '^x-backend-region:' "$hdr" | head -1 | cut -d' ' -f2- | tr -d '\\r')
  version=$(grep -i '^x-app-version:' "$hdr" | head -1 | cut -d' ' -f2- | tr -d '\\r')
  rm -f "$hdr"
  echo "sample at=$(date +%s) resolved=\${resolved:-?} status=\${out:-000} apim=\${apim:-?} backend=\${backend:-?} version=\${version:-?}"
  [[ $i -lt 4 ]] && sleep 5
done
echo "VERIFY DONE"
`;

export interface ClientSample {
  at: number;
  resolved: string;
  status: number;
  apim: string;
  backend: string;
  version: string;
}

export function parseVerify(stdout: string): { samples: ClientSample[]; complete: boolean } {
  const samples: ClientSample[] = [];
  let complete = false;
  for (const raw of stdout.split(/\r?\n/)) {
    const line = raw.trim();
    if (line === 'VERIFY DONE') complete = true;
    const m = /^sample at=(\d+) resolved=(\S+) status=(\d{3}) apim=(.*?) backend=(\S*) version=(\S*)$/.exec(line);
    if (m) samples.push({ at: Number(m[1]) * 1000, resolved: m[2]!, status: Number(m[3]), apim: m[4]!, backend: m[5]!, version: m[6]! });
  }
  return { samples, complete };
}

/** Why a client sample does not prove recovery, or undefined when it does. */
export function sampleProblem(s: ClientSample, expected: { drIp: string; version: string; notBefore: number }): string | undefined {
  if (s.at < expected.notBefore) return 'sample predates the cutover';
  if (s.resolved !== expected.drIp) return `client resolved ${s.resolved}, not ${expected.drIp} (DNS cache / TTL)`;
  if (s.status !== 200) return `authenticated request returned HTTP ${s.status === 0 ? '000' : s.status}`;
  if (regionOf(s.apim) !== 'dr') return `APIM region ${s.apim} is not Central US`;
  if (s.backend.toLowerCase().replace(/\s/g, '') !== 'centralus') return `backend region ${s.backend} is not centralus`;
  if (s.version !== expected.version) return `application version ${s.version} is not ${expected.version}`;
  return undefined;
}
