/**
 * Scenario actions (S01-S10 inject / verify / reset) and the manual
 * failover / failback fallback. Each one reimplements the matching PowerShell
 * script under scenarios/ and scripts/ through Azure Resource Manager, the
 * Logs Ingestion API and (S10) the Key Vault data plane, using the controller's
 * managed identity.
 *
 * Guardrails: one action at a time, every action is logged with the signed-in
 * user, and APIM SKU promotion is intentionally NOT available from the UI.
 */

import { randomUUID } from 'node:crypto';
import { noteControllerUser } from './activity.js';
import { config, regionOf } from './config.js';
import { log } from './logger.js';
import {
  addDenyRule,
  cancelChaos,
  closeAlert,
  readApp,
  readAlerts,
  readChaos,
  readDns,
  readOrigins,
  removeRule,
  setDns,
  setOriginState,
  setPeeringAccess,
  startChaos,
  updateAppTemplate,
} from './state.js';
import { activeServiceHealth, newTrackingId, sendServiceHealth } from './telemetry.js';
import { fireMajorIncident } from './sre.js';
import {
  THROTTLE_POLICY,
  deleteOperationPolicy,
  faultNames,
  isThrottlePolicy,
  lastGoodVersion,
  putOperationPolicy,
  readAppEnv,
  readOperationPolicy,
  setAppEnv,
  startVmLoad,
  stopVmLoad,
  vmLoadStatus,
  zonePosture,
  zoneTable,
} from './inregion.js';
import { type AlertKind, IDENTITY_KINDS, identityRuleName, readGatewayHealth, ruleName } from './monitor.js';
import {
  EXPIRING_DAYS,
  type S10Mode,
  S10_TAG,
  S10_TAG_VALUE,
  injectSecret,
  listSecretVersions,
  readClientProbeRows,
  resetSecret,
  secretLabel,
} from './identity.js';
import type { ActionRecord, Snapshot } from './types.js';

type Logger = (level: ActionRecord['log'][number]['level'], message: string) => void;
type Step = (say: Logger, snapshot: () => Snapshot | undefined, options: ActionOptions) => Promise<boolean>;

export interface ActionOptions {
  /** Inject mode, for scenarios that declare `modes` (S10). */
  mode?: string;
}

export interface ScenarioMode {
  id: string;
  label: string;
  description: string;
}

export interface ScenarioDef {
  id: string;
  title: string;
  summary: string;
  story: string;
  expected: string;
  severity: 'major' | 'medium' | 'minor';
  /** 'failover' = regional DR drills (S01-S05, DR agent); 'in-region' = fixed in place by the ops agent (S06-S10). */
  group?: 'failover' | 'in-region';
  owner?: string;
  alert?: string;
  agentAction?: string;
  drStance?: string;
  /** Prompt to paste into the owning agent (scenarios without an alert). */
  prompt?: string;
  /** Inject changes nothing in Azure. */
  noFault?: boolean;
  /** Inject modes the controller supports; the first one is the default. */
  modes?: ScenarioMode[];
  /** Variants that exist only as CLI scripts (shown on the card, never run from the UI). */
  cliOnly?: string;
  inject: Step;
  verify: Step;
  reset: Step;
}

const STALE_VERSION = '0.9.0-stale';

// ------------------------------------------------------------------ building blocks

async function s01Inject(say: Logger): Promise<boolean> {
  await checkRearmed(say, `${config.drAlertPrefix}api-unreachable-`);
  if (config.chaosExperimentId) {
    const chaos = await readChaos();
    if (chaos?.active) say('warn', `Chaos experiment already ${chaos.status}`);
    else {
      await startChaos();
      say('ok', 'Chaos Studio experiment started (NSG fault on the primary APIM subnet)');
    }
    return true;
  }
  const added = await addDenyRule(
    config.rgPrimary,
    config.apimPrimaryNsg,
    config.chaosRuleName,
    [config.onpremCidr, config.primaryAgwSubnet],
    'DR lab S01: simulated East US 2 APIM outage',
  );
  say(added ? 'ok' : 'warn', added ? `Deny rule added on ${config.apimPrimaryNsg}` : 'Deny rule already present');
  return true;
}

async function s01Reset(say: Logger): Promise<boolean> {
  if (config.chaosExperimentId) {
    const chaos = await readChaos();
    if (chaos?.active) {
      await cancelChaos();
      say('ok', 'Chaos experiment cancelled');
    } else say('info', `Chaos experiment not running (${chaos?.status ?? 'unknown'})`);
  }
  const removed = await removeRule(config.rgPrimary, config.apimPrimaryNsg, config.chaosRuleName);
  say(removed ? 'ok' : 'info', removed ? `Removed NSG rule ${removed}` : 'No chaos NSG rule present');
  return true;
}

async function s02Inject(say: Logger): Promise<boolean> {
  await checkRearmed(say, `${config.drAlertPrefix}service-health-`);
  const trackingId = newTrackingId();
  await sendServiceHealth(trackingId, 'Active');
  say('ok', `Simulated Service Health incident ${trackingId} (Active) sent to SimulatedServiceHealth_CL`);
  say('info', 'Rows land in Log Analytics after ~1-3 minutes; the service-health alert follows.');
  return true;
}

async function s02Reset(say: Logger): Promise<boolean> {
  const active = await activeServiceHealth();
  if (!active.length) say('info', 'No active simulated Service Health incident');
  for (const a of active) {
    await sendServiceHealth(a.trackingId, 'Resolved');
    say('ok', `Service Health incident ${a.trackingId} marked Resolved`);
  }
  return true;
}

async function s04Inject(say: Logger): Promise<boolean> {
  await updateAppTemplate(config.rgDr, (t) => {
    const env = t.containers[0]!.env ?? (t.containers[0]!.env = []);
    const entry = env.find((e) => e.name === 'APP_VERSION');
    if (entry) entry.value = STALE_VERSION;
    else env.push({ name: 'APP_VERSION', value: STALE_VERSION });
  });
  say('ok', `DR orders-api APP_VERSION set to ${STALE_VERSION} (new revision rolling out)`);
  return true;
}

async function s04Reset(say: Logger): Promise<boolean> {
  const primary = await readApp(config.rgPrimary);
  const version = primary?.appVersion || '1.0.0';
  await updateAppTemplate(config.rgDr, (t) => {
    const env = t.containers[0]!.env ?? (t.containers[0]!.env = []);
    const entry = env.find((e) => e.name === 'APP_VERSION');
    if (entry) entry.value = version;
    else env.push({ name: 'APP_VERSION', value: version });
  });
  say('ok', `DR orders-api APP_VERSION restored to ${version}`);
  return true;
}

// ------------------------------------------------------------------ verification helpers

function check(say: Logger, ok: boolean, okText: string, badText: string): boolean {
  say(ok ? 'ok' : 'warn', ok ? okText : badText);
  return ok;
}

function verifyServing(say: Logger, snap: Snapshot | undefined, region: 'primary' | 'dr'): boolean {
  if (!snap) {
    say('warn', 'No snapshot yet');
    return false;
  }
  const label = region === 'dr' ? 'Central US' : 'East US 2';
  const internal = snap.clients.internal.last;
  const internet = snap.clients.internet.last;
  const a = check(
    say,
    internal?.status === 200 && regionOf(internal.apimRegion) === region,
    `Internal clients served by ${label} (as of ${internal?.at})`,
    `Internal clients: ${internal ? `${internal.status} from ${internal.apimRegion || 'n/a'}` : 'no probe data'}`,
  );
  const b = check(
    say,
    internet?.status === 200 && regionOf(internet.apimRegion) === region,
    `Internet clients served by ${label}`,
    `Internet clients: ${internet ? `${internet.status} from ${internet.apimRegion || 'n/a'}` : 'no probe data'}`,
  );
  return a && b;
}

function verifyFailoverState(say: Logger, snap: Snapshot | undefined): boolean {
  if (!snap) return false;
  const primary = snap.afd.origins.find((o) => o.name === config.afdPrimaryOrigin);
  const r = [
    check(say, snap.dns.target === 'dr', `DNS ${config.apiHostname} → ${snap.dns.ip} (DR)`, `DNS still → ${snap.dns.ip}`),
    check(say, (snap.apps.dr?.minReplicas ?? 0) >= 1, 'DR orders-api warm (minReplicas ≥ 1)', 'DR orders-api still warm standby (minReplicas 0)'),
  ];
  // Front Door is left to its health probes (no origin toggle); verifyServing checks the internet path itself.
  say('info', `Front Door origin ${config.afdPrimaryOrigin} ${primary?.enabledState ?? 'n/a'} - internet failover is automatic`);
  return r.every(Boolean) && verifyServing(say, snap, 'dr');
}

// ------------------------------------------------------------------ in-region building blocks (S06-S09)

const BAD_VERSION = '1.4.0';
const BASELINE_VERSION = '1.0.0';
const appAlert = (kind: AlertKind) => ruleName(kind, 'primary');
const LOAD_MINUTES = 30;

/**
 * Stateful alert rules raise ONE alert and stay Fired until three clean evaluations (~20-30 min after the fault
 * is gone). A re-inject inside that window raises no new alert, so the agent gets no new incident. The controller
 * remembers when each rule's scenario was injected (in memory: lost on restart) to tell this inject's alert from a stale one.
 */
const injectedAt = new Map<string, number>();
const sameRule = (a: { name: string; rule?: string }, rule: string) =>
  a.name.toLowerCase() === rule.toLowerCase() || (a.rule ?? '').toLowerCase() === rule.toLowerCase();

/** Records the inject time and warns when the rule is still Fired from an earlier run (no new incident until it resolves).
 *  `rule` is an exact rule name, or a prefix ending in '-' (e.g. 'dr-lab-api-unreachable-' covers every probe target). */
async function checkRearmed(say: Logger, rule: string): Promise<void> {
  injectedAt.set(rule.toLowerCase(), Date.now());
  const prefix = rule.toLowerCase().startsWith(config.drAlertPrefix.toLowerCase()) ? config.drAlertPrefix : config.appAlertPrefix;
  const matches = (a: { name: string; rule?: string }) => (rule.endsWith('-') ? a.name.toLowerCase().startsWith(rule.toLowerCase()) : sameRule(a, rule));
  try {
    const stale = (await readAlerts(prefix)).find((a) => a.condition === 'Fired' && matches(a));
    if (stale)
      say(
        'warn',
        `${stale.name} is still Fired from ${stale.firedAt} (${stale.state}): the rule raises NO new alert, so the agent gets no new incident, until it auto-resolves (~20-30 min after the previous fault ended). Reset, wait for Resolved, then inject again.`,
      );
    else say('ok', `${rule} is armed (no Fired alert): this inject raises a new alert and incident`);
  } catch (error) {
    say('warn', `Could not read alerts: ${error instanceof Error ? error.message : String(error)}`);
  }
}

/** Splits Fired alerts of `rule` into the one raised by the current inject and stale ones (fired more than 1 min before it). */
function classifyFired<T extends { name: string; rule?: string; condition: string; firedAt: string }>(alerts: T[], rule: string): { current?: T; stale?: T; since?: number } {
  const since = injectedAt.get(rule.toLowerCase());
  const fired = alerts.filter((a) => a.condition === 'Fired' && sameRule(a, rule));
  if (since === undefined) return { current: fired[0] };
  return { current: fired.find((a) => Date.parse(a.firedAt) >= since - 60_000), stale: fired.find((a) => Date.parse(a.firedAt) < since - 60_000), since };
}

/** Closes the scenario's open alerts so the agent's incident does not linger as Acknowledged after the fix. */
async function closeScenarioAlerts(say: Logger, rules: string[]): Promise<void> {
  for (const r of rules) injectedAt.delete(r.toLowerCase());
  try {
    const open = (await readAlerts(config.appAlertPrefix)).filter((a) => a.state !== 'Closed' && rules.some((r) => sameRule(a, r)));
    if (!open.length) say('ok', `No open ${rules.join(' / ')} alert to close`);
    for (const a of open) {
      try {
        await closeAlert(a.id);
        say('ok', `Closed alert ${a.name} (was ${a.state}; condition ${a.condition})`);
      } catch (error) {
        say('warn', `Could not close ${a.name}: ${error instanceof Error ? error.message : String(error)} (close it in Monitor > Alerts)`);
      }
    }
    if (open.some((a) => a.condition === 'Fired'))
      say('info', 'Closed is a workflow state: the rule re-arms only when the condition auto-resolves (~20-30 min). Wait for that before the next inject.');
  } catch (error) {
    say('warn', `Could not read alerts: ${error instanceof Error ? error.message : String(error)}`);
  }
}

export const ZONE_REVIEW_PROMPT =
  'Review the zone resilience of the primary region (East US 2) for the orders API path: Application Gateway, its public IP, the Container Apps environment, API Management and the on-prem probe VM. For each, tell me whether it survives the loss of one availability zone, what it would cost to fix, and whether any fix needs recreation.';

/*
 * No in-memory "previous state": reset derives the baseline from Azure so it works after a controller
 * restart, a CLI inject or an agent's partial fix:
 *   - orders-api: remove every FAULT_* variable; APP_VERSION back to the newest revision that ran clean
 *     (no FAULT_*, not the bad version), else the DR app's version, else 1.0.0.
 *   - APIM: the getOrder operation is baselined WITHOUT an operation-level policy (Terraform manages none),
 *     so reset deletes whatever operation policy is there.
 */

async function startLoad(say: Logger): Promise<void> {
  say('info', `Starting consumer load on ${config.onpremVm} (systemd unit lab-load, ${LOAD_MINUTES} min) - run-command takes ~30-60 s`);
  const out = await startVmLoad(LOAD_MINUTES);
  say('ok', `Load generator running on ${config.onpremVm} (lab-load: ${out.split('\n').pop()})`);
}

async function stopLoad(say: Logger): Promise<void> {
  try {
    const out = await stopVmLoad();
    say('ok', `Load generator stopped on ${config.onpremVm} (lab-load: ${out.split('\n').pop() || 'inactive'})`);
  } catch (error) {
    say('warn', `Could not stop lab-load: ${error instanceof Error ? error.message : String(error)} (it stops by itself after ${LOAD_MINUTES} min)`);
  }
}

async function showEnv(say: Logger): Promise<Record<string, string>> {
  const { env, latestRevision, latestReady } = await readAppEnv(config.rgPrimary);
  const names = [...new Set(['APP_VERSION', 'FAULT_ERROR_RATE', 'FAULT_LATENCY_MS', ...faultNames(env)])];
  const shown = names.map((k) => `${k}=${env[k] ?? '(unset)'}`).join(', ');
  say('info', `Primary ${config.appName}: ${shown}`);
  say(latestRevision === latestReady ? 'info' : 'warn', `Latest revision ${latestRevision} (ready: ${latestReady || 'none'})`);
  return env;
}

async function showLoad(say: Logger): Promise<void> {
  try {
    const out = await vmLoadStatus();
    say(/^active/.test(out) ? 'ok' : 'warn', `lab-load on ${config.onpremVm}: ${out.replace(/\n/g, ' | ')}`);
  } catch (error) {
    say('warn', `lab-load status unavailable: ${error instanceof Error ? error.message : String(error)}`);
  }
}

/** Expected app-lab-* alert fired, no dr-lab-* alert fired and no failover (DNS still on primary). */
async function verifyInRegion(say: Logger, snap: Snapshot | undefined, expectedAlert: string): Promise<boolean> {
  try {
    const g = (await readGatewayHealth()).primary;
    if (!g?.calls) say('warn', 'Gateway logs (apim-eus2, last 10 min): no orders-api calls yet (ingestion lag 2-5 min; is lab-load running?)');
    else
      say(
        'info',
        `Gateway logs (apim-eus2, last 10 min): ${g.calls} calls · getOrder 5xx ${g.getOrder5xx}/${g.getOrderCalls} (${g.getOrder5xxPct ?? 0}%) · p95 ${g.p95Ms} ms (backend ${g.p95BackendMs} ms) · 429s ${g.throttled429}`,
      );
  } catch (error) {
    say('warn', `Gateway logs unavailable: ${error instanceof Error ? error.message : String(error)}`);
  }
  const [appAlerts, drAlerts] = await Promise.all([readAlerts(config.appAlertPrefix), readAlerts(config.drAlertPrefix)]);
  const firedApp = appAlerts.filter((a) => a.condition === 'Fired');
  for (const a of firedApp) say('info', `Fired: ${a.name} (${a.severity}, ${a.state}) at ${a.firedAt}`);
  const { current: expected, stale, since } = classifyFired(appAlerts, expectedAlert);
  if (since === undefined && expected) say('info', 'Inject time unknown (not injected from this controller instance): accepting any Fired alert.');
  const firedDr = drAlerts.filter((a) => a.condition === 'Fired');
  const r = [
    check(
      say,
      Boolean(expected),
      `${expectedAlert} fired at ${expected?.firedAt}`,
      stale
        ? `${expectedAlert} is still Fired from ${stale.firedAt}, BEFORE this inject: no new alert/incident until it auto-resolves (~20-30 min). Reset, wait, inject again.`
        : `${expectedAlert} not fired yet (log alerts evaluate every 5 min; allow ~5-12 min of load)`,
    ),
    check(say, firedDr.length === 0, 'No dr-lab-* alert fired (not a regional incident)', `dr-lab-* alerts fired: ${firedDr.map((a) => a.name).join(', ')}`),
    check(say, snap?.dns.target === 'primary', 'DNS still on East US 2 (no failover)', `DNS target ${snap?.dns.target ?? 'unknown'}`),
  ];
  return r.every(Boolean);
}

function sayRollout(say: Logger, what: string, r: { state: string; latestRevision: string; latestReady: string }): void {
  const ready = r.latestRevision && r.latestRevision === r.latestReady;
  say(ready ? 'ok' : 'warn', `${what}: revision ${r.latestRevision || '?'} ${ready ? 'ready' : `not ready yet (provisioning ${r.state}, latest ready ${r.latestReady || 'none'})`}`);
}

async function s06Inject(say: Logger): Promise<boolean> {
  const { env, latestRevision } = await readAppEnv(config.rgPrimary);
  say('info', `Before: APP_VERSION=${env.APP_VERSION ?? '(unset)'}, revision ${latestRevision} (reset rolls back to the last clean revision's version)`);
  await checkRearmed(say, appAlert('5xx'));
  // The revision rollout (~30-90 s) and the VM run-command (~30-60 s) are independent: run them together.
  const [r] = await Promise.all([setAppEnv(config.rgPrimary, { APP_VERSION: BAD_VERSION, FAULT_ERROR_RATE: '0.4' }), startLoad(say)]);
  sayRollout(say, `Primary ${config.appName}: APP_VERSION=${BAD_VERSION}, FAULT_ERROR_RATE=0.4 (~40% of GET /orders/{id} → 500)`, r);
  say('info', `Expect ${appAlert('5xx')} in ~5-12 min (gateway-log ingestion + 5 min evaluation).`);
  return true;
}

/** Last good release, derived from Azure (see the note above). */
async function rollbackVersion(say: Logger): Promise<string> {
  const good = await lastGoodVersion(config.rgPrimary, BAD_VERSION);
  if (good) {
    say('info', `Last clean revision: ${good.revision} (APP_VERSION=${good.version})`);
    return good.version;
  }
  const dr = (await readApp(config.rgDr))?.appVersion;
  const version = dr && dr !== STALE_VERSION && dr !== BAD_VERSION ? dr : BASELINE_VERSION;
  say('info', `No clean revision in the history - using APP_VERSION=${version} (${version === dr ? 'DR orders-api' : 'lab baseline'})`);
  return version;
}

/** Removes every FAULT_* variable (like Reset-AcaFaults) and, when asked, restores APP_VERSION - in ONE update. */
async function resetPrimaryApp(say: Logger, restoreVersion: boolean): Promise<void> {
  const { env } = await readAppEnv(config.rgPrimary);
  const faults = faultNames(env);
  const needsVersion = restoreVersion && (env.APP_VERSION === BAD_VERSION || !env.APP_VERSION);
  const version = needsVersion ? await rollbackVersion(say) : undefined;
  if (!faults.length && !version) {
    say('ok', `Primary ${config.appName} already at baseline (no FAULT_* vars, APP_VERSION=${env.APP_VERSION ?? '(unset)'})`);
    return;
  }
  const r = await setAppEnv(config.rgPrimary, version ? { APP_VERSION: version } : {}, faults);
  sayRollout(say, `Primary ${config.appName} reset: removed [${faults.join(', ') || 'none'}]${version ? `; APP_VERSION → ${version}` : ''}`, r);
}

async function s06Reset(say: Logger): Promise<boolean> {
  await Promise.all([resetPrimaryApp(say, true), stopLoad(say)]);
  await closeScenarioAlerts(say, [appAlert('5xx')]);
  return true;
}

async function s07Inject(say: Logger): Promise<boolean> {
  await checkRearmed(say, appAlert('latency'));
  const [r] = await Promise.all([setAppEnv(config.rgPrimary, { FAULT_LATENCY_MS: '2000' }), startLoad(say)]);
  sayRollout(say, `Primary ${config.appName}: FAULT_LATENCY_MS=2000 (/orders and /orders/{id} slow, /healthz unaffected)`, r);
  say('info', `Expect ${appAlert('latency')} in ~5-12 min.`);
  return true;
}

async function s07Reset(say: Logger): Promise<boolean> {
  await Promise.all([resetPrimaryApp(say, false), stopLoad(say)]);
  await closeScenarioAlerts(say, [appAlert('latency')]);
  return true;
}

const opLabel = () => `${config.apimPrimary}/${config.apimApiId}/${config.apimThrottledOperation}`;

async function s08Inject(say: Logger): Promise<boolean> {
  const existing = await readOperationPolicy();
  if (existing && !isThrottlePolicy(existing)) say('warn', `${opLabel()} already had an operation policy - it is replaced now and reset deletes it (baseline = no operation policy)`);
  await checkRearmed(say, appAlert('throttled'));
  await Promise.all([
    putOperationPolicy(THROTTLE_POLICY).then(() => say('ok', `Operation policy on ${opLabel()}: rate-limit-by-key calls=5 / 60 s per client IP (callers get 429)`)),
    startLoad(say),
  ]);
  say('info', `Expect ${appAlert('throttled')} in ~5-12 min.`);
  return true;
}

async function s08Reset(say: Logger): Promise<boolean> {
  const removePolicy = async () => {
    const current = await readOperationPolicy();
    if (current !== undefined) {
      if (!isThrottlePolicy(current)) say('info', `Operation policy on ${opLabel()} is not the injected one (edited by an agent or a human?) - removing it anyway`);
      await deleteOperationPolicy();
      say('ok', `Operation policy removed from ${opLabel()} (API-level policy applies again)`);
    } else say('ok', `No operation policy on ${opLabel()} (already clean)`);
  };
  await Promise.all([removePolicy(), stopLoad(say)]);
  await closeScenarioAlerts(say, [appAlert('throttled')]);
  return true;
}

// ------------------------------------------------------------------ S10 app registration failure (global identity)

const S10_MODE_INFO: ScenarioMode[] = [
  {
    id: 'BadRotation',
    label: 'Bad rotation',
    description: 'A "rotation" writes a WRONG value as the newest Key Vault version. Entra rejects it (AADSTS7000215) and the client app stops working.',
  },
  {
    id: 'Expiring',
    label: `Expiring (${EXPIRING_DAYS} days)`,
    description: `Same value, but the newest version now expires in ${EXPIRING_DAYS} days. Calls keep working; the expiry alert asks for a rotation.`,
  },
];
const S10_CLI_ONLY =
  'CredentialRevoked (delete the secret from the app registration in Entra ID) needs Microsoft Graph and Terraform: CLI only - scenarios\\s10-app-identity-failure\\inject.ps1 -Mode CredentialRevoked (reset.ps1 re-issues it).';
const clientAlert = (kind: (typeof IDENTITY_KINDS)[number]) => identityRuleName(kind);

async function showSecretVersions(say: Logger, take = 5): Promise<void> {
  const versions = await listSecretVersions();
  say('info', `Key Vault ${secretLabel()} - ${versions.length} version(s), newest first (metadata only):`);
  for (const v of versions.slice(0, take))
    say(
      v.injected ? 'warn' : 'info',
      `  ${v.version.slice(0, 12)}  created ${v.created}  expires ${v.expires ?? 'never'}  ${v.enabled ? 'enabled' : 'disabled'}${v.injected ? `  INJECTED (${S10_TAG}=${S10_TAG_VALUE})` : ''}`,
    );
}

async function showClientProbe(say: Logger, minutes = 15): Promise<void> {
  const rows = await readClientProbeRows(minutes);
  if (!rows.length) {
    say('warn', `No client-app probe rows in ${minutes} min (probe runs every 30 s; ingestion lag 2-5 min).`);
    return;
  }
  say('info', `Client-app probe (ApiProbe_CL Target=client-app, last ${minutes} min, newest first):`);
  for (const r of rows)
    say(
      r.authStage === 'ok' ? 'info' : 'warn',
      `  ${r.at}  ${r.status}  stage=${r.authStage || '?'}  secretDays=${r.secretExpiresInDays ?? '?'}  ${r.apimRegion || '-'}${r.error ? `  ${r.error}` : ''}`,
    );
  const last = rows[0]!;
  if (last.authStage === 'ok') say('ok', `Latest run OK (secret expires in ${last.secretExpiresInDays ?? '?'} days)`);
  else say('warn', `Latest run failed at stage '${last.authStage}'`);
}

async function s10Inject(say: Logger, mode: S10Mode): Promise<boolean> {
  say('info', `Mode ${mode}. ${S10_MODE_INFO.find((m) => m.id === mode)?.description ?? ''}`);
  await checkRearmed(say, clientAlert(mode === 'Expiring' ? 'client-secret-expiring' : 'client-auth-failures'));
  const r = await injectSecret(mode);
  say('info', `Last good version: ${r.good.version} (expires ${r.good.expires ?? 'never'})`);
  if (mode === 'BadRotation') {
    say('ok', `New version ${r.newVersion} of ${secretLabel()} written with a WRONG value (tagged ${S10_TAG}=${S10_TAG_VALUE}, expiry kept: ${r.expires ?? 'none'})`);
    say('info', `Expect ${clientAlert('client-auth-failures')} (Sev2) in ~3-6 min: AuthStage=token, AADSTS7000215.`);
  } else {
    say('ok', `${secretLabel()} now expires ${r.expires} (same value, new version ${r.newVersion} tagged ${S10_TAG}=${S10_TAG_VALUE})`);
    say('info', `Expect ${clientAlert('client-secret-expiring')} (Sev3) in ~5-15 min; calls keep working.`);
  }
  say('info', 'Managed-identity probes (internal/internet) are unaffected: they use the VM identity, not this app registration.');
  return true;
}

async function s10Reset(say: Logger): Promise<boolean> {
  const r = await resetSecret();
  if (r.action === 'rolled-back')
    say('ok', `Rolled back: last good version ${r.good.version} re-written as the newest (untagged) version ${r.newVersion} (expires ${r.expires ?? 'never'})`);
  else say('ok', `Newest version ${r.newest.version} of ${secretLabel()} is not an injected one (expires ${r.newest.expires ?? 'never'}) - nothing to roll back`);
  try {
    const last = (await readClientProbeRows(10, 1))[0];
    if (last && last.authStage !== 'ok' && r.action === 'clean')
      say('warn', `Client-app probe still failing at stage '${last.authStage}' (${last.error}). If CredentialRevoked was injected from the CLI, run scenarios\\s10-app-identity-failure\\reset.ps1 (Graph + targeted terraform apply).`);
  } catch (error) {
    say('warn', `Client-app probe unavailable: ${error instanceof Error ? error.message : String(error)}`);
  }
  say('info', 'The client-app probe reads the newest version on every run; expect AuthStage=ok within ~2 minutes and the app-lab-client-* alerts to resolve.');
  await closeScenarioAlerts(say, IDENTITY_KINDS.map((k) => clientAlert(k)));
  return true;
}

async function s10Verify(say: Logger, snap: Snapshot | undefined): Promise<boolean> {
  await showClientProbe(say);
  await showSecretVersions(say);
  const internal = snap?.clients.internal.last;
  const internet = snap?.clients.internet.last;
  const mi = check(
    say,
    internal?.status === 200 && internet?.status === 200,
    `Managed-identity probes green (internal ${internal?.status} from ${internal?.apimRegion || 'n/a'}, internet ${internet?.status} from ${internet?.apimRegion || 'n/a'}) - identity is global, NOT a regional outage`,
    `Managed-identity probes: internal ${internal?.status ?? 'n/a'}, internet ${internet?.status ?? 'n/a'} (should stay green during S10)`,
  );
  const [appAlerts, drAlerts] = await Promise.all([readAlerts(config.appAlertPrefix), readAlerts(config.drAlertPrefix)]);
  const firedClient = appAlerts.filter((a) => a.condition === 'Fired' && IDENTITY_KINDS.some((k) => sameRule(a, clientAlert(k))));
  for (const a of firedClient) say('info', `Fired: ${a.name} (${a.severity}, ${a.state}) at ${a.firedAt}`);
  // Judge only the rule this inject trips (Expiring -> secret-expiring, else auth-failures); if the inject time is unknown, any.
  const injectedKinds = IDENTITY_KINDS.filter((k) => injectedAt.has(clientAlert(k).toLowerCase()));
  const split = (injectedKinds.length ? injectedKinds : IDENTITY_KINDS).map((k) => classifyFired(appAlerts, clientAlert(k)));
  const current = split.filter((s) => s.current).map((s) => s.current!);
  const stale = split.find((s) => !s.current && s.stale)?.stale;
  const firedDr = drAlerts.filter((a) => a.condition === 'Fired');
  const r = [
    check(
      say,
      current.length > 0,
      `${current.map((a) => a.name).join(', ')} fired for this inject`,
      stale
        ? `${stale.name} is still Fired from ${stale.firedAt}, BEFORE this inject: no new alert/incident until it auto-resolves (~20-30 min)`
        : 'No app-lab-client-* alert yet (evaluation window + ingestion lag: ~3-6 min for auth failures, ~5-15 min for expiry)',
    ),
    check(say, firedDr.length === 0, 'No dr-lab-* alert fired (expected: failing over would not fix identity)', `dr-lab-* alerts fired: ${firedDr.map((a) => a.name).join(', ')} - an identity failure must NOT trip DR alerts`),
    check(say, snap?.dns.target === 'primary', 'DNS still on East US 2 (no failover)', `DNS target ${snap?.dns.target ?? 'unknown'}`),
  ];
  return r.every(Boolean) && mi;
}

// ------------------------------------------------------------------ scenarios

export const scenarios: ScenarioDef[] = [
  {
    id: 's01',
    title: 'S01 · East US 2 APIM outage',
    summary: 'Chaos Studio blocks clients from the primary APIM. Internal and internet traffic fail.',
    story: 'The flagship drill: the SRE Agent detects the outage, asks for approval and fails over to Central US.',
    expected: 'DR agent warms DR, smoke-tests and swaps DNS; Front Door moves internet traffic by itself. RTO under 15 min.',
    severity: 'major',
    inject: (say) => s01Inject(say),
    verify: async (say, snap) => verifyFailoverState(say, snap()),
    reset: (say) => s01Reset(say),
  },
  {
    id: 's02',
    title: 'S02 · Service Health advisory',
    summary: 'A simulated Azure Service Health incident for East US 2 (no real fault).',
    story: 'Tests judgement: the agent should correlate the advisory with probes and NOT fail over while clients are healthy.',
    expected: 'Agent investigates, sees probes 200 from East US 2, recommends no failover.',
    severity: 'minor',
    inject: (say) => s02Inject(say),
    verify: async (say, snap) => {
      const s = snap();
      const a = check(say, Boolean(s?.faults.serviceHealthActive), 'Simulated Service Health incident active', 'No active simulated Service Health incident');
      const b = check(say, s?.dns.target === 'primary', 'DNS still on primary (no unnecessary failover)', 'DNS points at DR');
      return a && b && verifyServing(say, s, 'primary');
    },
    reset: (say) => s02Reset(say),
  },
  {
    id: 's03',
    title: 'S03 · ITSM major incident (P1)',
    summary: 'Fires the SRE Agent HTTP trigger like a ServiceNow P1 would.',
    story: 'Shows the agent picking up work from an ITSM process, not only from Azure Monitor.',
    expected: 'A new thread appears on sre-dr-cus; the agent investigates the reported outage.',
    severity: 'medium',
    inject: async (say) => {
      const r = await fireMajorIncident();
      say('ok', `Major incident ${r.incidentNumber} sent to ${config.sreDrAgentName}${r.threadId ? ` (thread ${r.threadId})` : ''}`);
      return true;
    },
    verify: async (say, snap) => {
      const threads = snap()?.sre.threads ?? [];
      const recent = threads.find((t) => Date.now() - Date.parse(t.createdAt ?? '') < 3_600_000);
      return check(say, Boolean(recent), `Agent thread: ${recent?.title} (${recent?.investigationStatus ?? 'active'})`, 'No agent thread created in the last hour');
    },
    reset: async (say) => {
      say('info', 'Nothing to reset - close the thread in the SRE Agent portal when done.');
      return true;
    },
  },
  {
    id: 's04',
    title: 'S04 · Stale DR deployment',
    summary: `DR orders-api runs ${STALE_VERSION} while primary runs the current version.`,
    story: 'Configuration drift: the agent should spot the version mismatch before (or after) failing over.',
    expected: 'Agent reports the drift and proposes redeploying DR before relying on it.',
    severity: 'medium',
    inject: (say) => s04Inject(say),
    verify: async (say, snap) => {
      const s = snap();
      return check(
        say,
        s?.apps.dr?.appVersion === STALE_VERSION,
        `DR APP_VERSION ${STALE_VERSION} vs primary ${s?.apps.primary?.appVersion}`,
        `DR APP_VERSION ${s?.apps.dr?.appVersion ?? 'unknown'} (not stale)`,
      );
    },
    reset: (say) => s04Reset(say),
  },
  {
    id: 's05',
    title: 'S05 · Full regional outage',
    summary: 'Cuts on-prem peering, blocks Front Door at the primary gateway, APIM outage and a Service Health incident.',
    story: 'The worst case: everything in East US 2 is gone at once. Only the DR region can serve.',
    expected: 'Front Door shifts internet traffic automatically; the agent fails internal clients over.',
    severity: 'major',
    inject: async (say) => {
      await checkRearmed(say, `${config.drAlertPrefix}internet-origin-degraded`);
      const peerings = await setPeeringAccess(false);
      say('ok', `Peering access disabled: ${peerings.join(', ') || 'none found'}`);
      const added = await addDenyRule(
        config.rgPrimary,
        config.agwPrimaryNsg,
        config.frontDoorDenyRuleName,
        ['AzureFrontDoor.Backend'],
        'DR lab S05: block Front Door to the primary App Gateway',
      );
      say(added ? 'ok' : 'warn', added ? `Front Door blocked on ${config.agwPrimaryNsg}` : 'Front Door deny already present');
      await s01Inject(say);
      await s02Inject(say);
      return true;
    },
    verify: async (say, snap) => {
      const s = snap();
      const f = s?.faults;
      const r = [
        check(say, Boolean(f?.peeringsBlocked), 'On-prem ↔ East US 2 peering blocked', 'Peering is open'),
        check(say, Boolean(f?.frontDoorDeny), 'Front Door blocked at primary gateway', 'Front Door deny rule missing'),
        check(say, Boolean(s?.chaos?.active || f?.chaosRule), 'APIM outage active', 'APIM outage not active'),
      ];
      return r.every(Boolean) && verifyFailoverState(say, s);
    },
    reset: async (say) => {
      const peerings = await setPeeringAccess(true);
      say('ok', `Peering access restored: ${peerings.join(', ') || 'none found'}`);
      const removed = await removeRule(config.rgPrimary, config.agwPrimaryNsg, config.frontDoorDenyRuleName);
      say(removed ? 'ok' : 'info', removed ? `Removed ${removed}` : 'No Front Door deny rule present');
      await s01Reset(say);
      await s02Reset(say);
      return true;
    },
  },
  {
    id: 's06',
    title: 'S06 · Bad release',
    summary: `Release ${BAD_VERSION} of the primary orders-api fails ~40% of GET /orders/{id} with HTTP 500. /healthz stays green.`,
    story: 'A bad deployment, not a regional outage: health probes and Front Door stay green, so nothing fails over.',
    expected: 'Ops agent correlates the 5xx spike with the new revision and proposes a rollback in East US 2.',
    severity: 'medium',
    group: 'in-region',
    owner: 'sre-ops-eus2',
    alert: `${appAlert('5xx')} (Sev2)`,
    agentAction: 'Investigate the revision history, propose rolling back to the previous revision / APP_VERSION (with approval).',
    drStance: 'Stays out - not regional, no failover.',
    inject: (say) => s06Inject(say),
    verify: async (say, snap) => {
      const env = await showEnv(say);
      await showLoad(say);
      const a = check(say, env.FAULT_ERROR_RATE !== undefined, `Fault active: FAULT_ERROR_RATE=${env.FAULT_ERROR_RATE}`, 'FAULT_ERROR_RATE not set (rolled back or not injected)');
      return (await verifyInRegion(say, snap(), appAlert('5xx'))) && a;
    },
    reset: (say) => s06Reset(say),
  },
  {
    id: 's07',
    title: 'S07 · Latency degradation',
    summary: 'The primary orders-api answers /orders and /orders/{id} ~2 s slower. /healthz stays fast.',
    story: 'Slow but up: users feel it, health probes do not. A performance incident to fix in place.',
    expected: 'Ops agent finds the slow backend (not APIM, not the network) and proposes fixing the app config in East US 2.',
    severity: 'minor',
    group: 'in-region',
    owner: 'sre-ops-eus2',
    alert: `${appAlert('latency')} (Sev3)`,
    agentAction: 'Break latency down by hop (APIM vs backend), spot FAULT_LATENCY_MS on the new revision and propose removing it.',
    drStance: 'Stays out - latency in one region is not a failover trigger.',
    inject: (say) => s07Inject(say),
    verify: async (say, snap) => {
      const env = await showEnv(say);
      await showLoad(say);
      const a = check(say, env.FAULT_LATENCY_MS !== undefined, `Fault active: FAULT_LATENCY_MS=${env.FAULT_LATENCY_MS}`, 'FAULT_LATENCY_MS not set');
      return (await verifyInRegion(say, snap(), appAlert('latency'))) && a;
    },
    reset: (say) => s07Reset(say),
  },
  {
    id: 's08',
    title: 'S08 · APIM throttling misconfiguration',
    summary: 'An operation policy on getOrder limits each client IP to 5 calls / 60 s, so consumers get HTTP 429.',
    story: 'A gateway config change, not an outage: the backend is healthy, APIM rejects the calls.',
    expected: 'Ops agent traces the 429s to the getOrder operation policy and proposes removing / fixing it.',
    severity: 'minor',
    group: 'in-region',
    owner: 'sre-ops-eus2',
    alert: `${appAlert('throttled')} (Sev3)`,
    agentAction: 'Find the 429s in the APIM gateway logs, read the operation-level policy and propose reverting the rate-limit.',
    drStance: 'Stays out - a config error would follow the traffic to Central US.',
    inject: (say) => s08Inject(say),
    verify: async (say, snap) => {
      const policy = await readOperationPolicy();
      const a = check(say, isThrottlePolicy(policy), `rate-limit-by-key (5 / 60 s) present on ${opLabel()}`, `No injected rate limit on ${opLabel()}`);
      await showLoad(say);
      return (await verifyInRegion(say, snap(), appAlert('throttled'))) && a;
    },
    reset: (say) => s08Reset(say),
  },
  {
    id: 's09',
    title: 'S09 · Zone resilience review',
    summary: 'No fault. Ask the ops agent to review whether the East US 2 orders API path survives the loss of one availability zone.',
    story: 'A proactive review: the agent reads the zone posture, explains the gaps, cost and which fixes need recreation.',
    expected: 'Ops agent reports per-component zone resilience, cost to fix and recreation impact. Verify shows the actual posture.',
    severity: 'minor',
    group: 'in-region',
    owner: 'sre-ops-eus2',
    alert: 'None - paste the prompt into the ops agent',
    agentAction: 'Review App Gateway, public IP, Container Apps environment, APIM and the probe VM for zone resilience (read-only).',
    drStance: 'Not involved - zone resilience is an in-region design question.',
    prompt: ZONE_REVIEW_PROMPT,
    noFault: true,
    inject: async (say) => {
      say('info', 'Nothing is injected. Paste this prompt into the ops agent (sre-ops-eus2):');
      say('ok', ZONE_REVIEW_PROMPT);
      return true;
    },
    verify: async (say) => {
      const rows = await zonePosture();
      for (const line of zoneTable(rows)) say('info', line);
      const gaps = rows.filter((r) => r.survivesZoneLoss !== 'yes' && r.region !== 'dr');
      say(gaps.length ? 'warn' : 'ok', gaps.length ? `Not zone-resilient in East US 2: ${gaps.map((g) => g.component).join(', ')}` : 'All East US 2 components are zone-resilient');
      return true;
    },
    reset: async (say) => {
      say('info', 'Nothing to reset - S09 changes nothing.');
      return true;
    },
  },
  {
    id: 's10',
    title: 'S10 · App registration failure (global identity)',
    summary: 'The orders-client app registration stops working (bad secret rotation) or its secret is about to expire. Identity is tenant-global.',
    story: 'Not regional: both APIM regions validate the same Entra tokens, so failing over would fail identically. Fix the credential.',
    expected:
      'Ops agent sees AuthStage=token + the AADSTS code in ApiProbe_CL, the managed-identity probes green in both regions and the recent Key Vault version, and recommends rolling back or rotating properly. No failover.',
    severity: 'medium',
    group: 'in-region',
    owner: 'sre-ops-eus2',
    alert: `${clientAlert('client-auth-failures')} (Sev2) · ${clientAlert('client-secret-expiring')} (Sev3)`,
    agentAction: 'Query the client-app probe (AuthStage, AADSTS code), list the Key Vault versions and tags (metadata), conclude identity is global and propose a rollback or a proper rotation.',
    drStance: 'Stays out - Entra ID is global; the DR region validates the same tokens.',
    modes: S10_MODE_INFO,
    cliOnly: S10_CLI_ONLY,
    inject: (say, _snap, options) => s10Inject(say, (options.mode as S10Mode | undefined) ?? 'BadRotation'),
    verify: async (say, snap) => s10Verify(say, snap()),
    reset: (say) => s10Reset(say),
  },
];

// ------------------------------------------------------------------ manual fallback

async function waitFor(say: Logger, what: string, test: () => Promise<boolean>, timeoutMs: number, pollMs = 10_000): Promise<boolean> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (await test()) {
      say('ok', what);
      return true;
    }
    await new Promise((r) => setTimeout(r, pollMs));
  }
  say('warn', `Timed out waiting: ${what}`);
  return false;
}

export interface ManualFailoverDeps {
  scaleDrUp: () => Promise<void>;
  drReplicaRunning: () => Promise<boolean>;
  dnsIp: () => Promise<string | undefined>;
  setDnsIp: (ip: string) => Promise<void>;
  timeoutMs?: number;
  pollMs?: number;
}

const liveFailoverDeps: ManualFailoverDeps = {
  scaleDrUp: () =>
    updateAppTemplate(config.rgDr, (t) => {
      t.scale = { ...(t.scale ?? {}), minReplicas: 1 };
    }).then(() => undefined),
  drReplicaRunning: async () => ((await readApp(config.rgDr))?.runningReplicas ?? 0) >= 1,
  dnsIp: async () => (await readDns()).ip,
  setDnsIp: (ip) => setDns(ip).then(() => undefined),
};

// The DNS swap is the cutover: never point clients at a DR backend that has no running replica.
export async function manualFailover(say: Logger, deps: ManualFailoverDeps = liveFailoverDeps): Promise<boolean> {
  say('info', 'MANUAL FALLBACK - the SRE agents are the primary actors for failover.');
  await deps.scaleDrUp();
  say('ok', 'DR orders-api minReplicas → 1');
  const ready = await waitFor(say, 'DR orders-api replica running', deps.drReplicaRunning, deps.timeoutMs ?? 180_000, deps.pollMs);
  if (!ready) {
    say('error', `DR orders-api has no running replica - DNS NOT changed (${config.apiHostname} stays on its current target). Check the DR Container App, then retry.`);
    return false;
  }
  if ((await deps.dnsIp()) === config.drIp) say('info', 'DNS already on DR');
  else {
    await deps.setDnsIp(config.drIp);
    say('ok', `${config.apiHostname} → ${config.drIp}`);
  }
  say('info', 'Front Door fails over on its own health probes - no origin change (an origin toggle takes 3-20 min to apply).');
  say('info', 'APIM DR stays on its current SKU - promote it with scripts/failover.ps1 -PromoteApim if needed.');
  return true;
}

const manual: Record<'failover' | 'failback', Step> = {
  failover: (say) => manualFailover(say),
  failback: async (say, snapshot) => {
    say('info', 'MANUAL FALLBACK - failback normally runs through the SRE Agent with approval.');
    const faults = snapshot()?.faults;
    if (faults && (faults.chaosRule || faults.frontDoorDeny || faults.peeringsBlocked)) {
      say('error', 'East US 2 still has active faults - reset the scenario first.');
      return false;
    }
    await setDns(config.primaryIp);
    say('ok', `${config.apiHostname} → ${config.primaryIp}`);
    const pinned = (await readOrigins()).find((o) => o.name === config.afdPrimaryOrigin && o.enabledState === 'Disabled');
    if (pinned) {
      await setOriginState(config.afdPrimaryOrigin, 'Enabled');
      say('ok', `Front Door origin ${config.afdPrimaryOrigin} re-enabled (removed a manual pin; takes 3-20 min to apply)`);
    }
    await updateAppTemplate(config.rgDr, (t) => {
      t.scale = { ...(t.scale ?? {}), minReplicas: 0 };
    });
    say('ok', 'DR orders-api minReplicas → 0 (warm standby)');
    const origins = await readOrigins();
    say('info', `Origins: ${origins.map((o) => `${o.name}=${o.enabledState}`).join(', ')}`);
    return true;
  },
};

// ------------------------------------------------------------------ runner

const history: ActionRecord[] = [];
let running: ActionRecord | undefined;

export function actionHistory(): ActionRecord[] {
  return history.slice(-20).reverse();
}

export class BusyError extends Error {}
export class NotFoundError extends Error {}

export function startAction(name: string, user: string, snapshot: () => Snapshot | undefined, options: ActionOptions = {}): ActionRecord {
  let step: Step | undefined;
  let mode: string | undefined;
  const [kind, id, verb] = name.split(':');
  if (kind === 'scenario') {
    const def = scenarios.find((s) => s.id === id);
    if (def && (verb === 'inject' || verb === 'verify' || verb === 'reset')) step = def[verb];
    if (def && verb === 'inject' && def.modes?.length) {
      mode = options.mode ?? def.modes[0]!.id;
      if (!def.modes.some((m) => m.id === mode))
        throw Object.assign(new Error(`Unsupported mode ${mode} for ${id} - use ${def.modes.map((m) => m.id).join(' or ')}${def.cliOnly ? `. ${def.cliOnly}` : ''}`), { status: 400 });
    }
  } else if (kind === 'manual' && (id === 'failover' || id === 'failback')) step = manual[id];
  if (!step) throw new NotFoundError(`Unknown action ${name}`);
  if (running) throw new BusyError(`${running.action} is still running`);

  const record: ActionRecord = { id: randomUUID(), action: name, ...(mode ? { mode } : {}), user, startedAt: new Date().toISOString(), log: [] };
  const say: Logger = (level, message) => {
    record.log.push({ at: new Date().toISOString(), level, message });
    log.info('action', { action: name, user, level, message });
  };
  history.push(record);
  while (history.length > 50) history.shift();
  if (verb !== 'verify') noteControllerUser(user);
  running = record;

  void step(say, snapshot, { mode })
    .then((ok) => {
      record.ok = ok;
    })
    .catch((error: unknown) => {
      record.ok = false;
      say('error', error instanceof Error ? error.message : String(error));
    })
    .finally(() => {
      record.finishedAt = new Date().toISOString();
      running = undefined;
    });
  return record;
}

export function getAction(id: string): ActionRecord | undefined {
  return history.find((a) => a.id === id);
}
