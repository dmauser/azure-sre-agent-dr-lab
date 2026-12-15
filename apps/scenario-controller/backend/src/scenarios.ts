/**
 * Scenario actions (S01-S05 inject / verify / reset) and the manual
 * failover / failback fallback. Each one reimplements the matching PowerShell
 * script under scenarios/ and scripts/ through Azure Resource Manager and the
 * Logs Ingestion API, using the controller's managed identity.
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
  readApp,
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
import type { ActionRecord, Snapshot } from './types.js';

type Logger = (level: ActionRecord['log'][number]['level'], message: string) => void;
type Step = (say: Logger, snapshot: () => Snapshot | undefined) => Promise<boolean>;

export interface ScenarioDef {
  id: string;
  title: string;
  summary: string;
  story: string;
  expected: string;
  severity: 'major' | 'medium' | 'minor';
  inject: Step;
  verify: Step;
  reset: Step;
}

const STALE_VERSION = '0.9.0-stale';

// ------------------------------------------------------------------ building blocks

async function s01Inject(say: Logger): Promise<boolean> {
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
    check(say, primary?.enabledState === 'Disabled', `${config.afdPrimaryOrigin} disabled`, `${config.afdPrimaryOrigin} still ${primary?.enabledState}`),
  ];
  return r.every(Boolean) && verifyServing(say, snap, 'dr');
}

// ------------------------------------------------------------------ scenarios

export const scenarios: ScenarioDef[] = [
  {
    id: 's01',
    title: 'S01 · East US 2 APIM outage',
    summary: 'Chaos Studio blocks clients from the primary APIM. Internal and internet traffic fail.',
    story: 'The flagship drill: the SRE Agent detects the outage, asks for approval and fails over to Central US.',
    expected: 'DR agent warms DR, smoke-tests, swaps DNS, pins Front Door to DR. RTO under 15 min.',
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
];

// ------------------------------------------------------------------ manual fallback

async function waitFor(say: Logger, what: string, test: () => Promise<boolean>, timeoutMs: number): Promise<boolean> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (await test()) {
      say('ok', what);
      return true;
    }
    await new Promise((r) => setTimeout(r, 10_000));
  }
  say('warn', `Timed out waiting: ${what}`);
  return false;
}

const manual: Record<'failover' | 'failback', Step> = {
  failover: async (say) => {
    say('info', 'MANUAL FALLBACK - the SRE agents are the primary actors for failover.');
    await updateAppTemplate(config.rgDr, (t) => {
      t.scale = { ...(t.scale ?? {}), minReplicas: 1 };
    });
    say('ok', 'DR orders-api minReplicas → 1');
    await waitFor(say, 'DR orders-api replica running', async () => ((await readApp(config.rgDr))?.runningReplicas ?? 0) >= 1, 180_000);
    const dns = await readDns();
    if (dns.ip === config.drIp) say('info', 'DNS already on DR');
    else {
      await setDns(config.drIp);
      say('ok', `${config.apiHostname} → ${config.drIp}`);
    }
    await setOriginState(config.afdPrimaryOrigin, 'Disabled');
    say('ok', `Front Door origin ${config.afdPrimaryOrigin} disabled`);
    say('info', 'APIM DR stays on its current SKU - promote it with scripts/failover.ps1 -PromoteApim if needed.');
    return true;
  },
  failback: async (say, snapshot) => {
    say('info', 'MANUAL FALLBACK - failback normally runs through the SRE Agent with approval.');
    const faults = snapshot()?.faults;
    if (faults && (faults.chaosRule || faults.frontDoorDeny || faults.peeringsBlocked)) {
      say('error', 'East US 2 still has active faults - reset the scenario first.');
      return false;
    }
    await setDns(config.primaryIp);
    say('ok', `${config.apiHostname} → ${config.primaryIp}`);
    await setOriginState(config.afdPrimaryOrigin, 'Enabled');
    say('ok', `Front Door origin ${config.afdPrimaryOrigin} enabled`);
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

export function startAction(name: string, user: string, snapshot: () => Snapshot | undefined): ActionRecord {
  let step: Step | undefined;
  const [kind, id, verb] = name.split(':');
  if (kind === 'scenario') {
    const def = scenarios.find((s) => s.id === id);
    if (def && (verb === 'inject' || verb === 'verify' || verb === 'reset')) step = def[verb];
  } else if (kind === 'manual' && (id === 'failover' || id === 'failback')) step = manual[id];
  if (!step) throw new NotFoundError(`Unknown action ${name}`);
  if (running) throw new BusyError(`${running.action} is still running`);

  const record: ActionRecord = { id: randomUUID(), action: name, user, startedAt: new Date().toISOString(), log: [] };
  const say: Logger = (level, message) => {
    record.log.push({ at: new Date().toISOString(), level, message });
    log.info('action', { action: name, user, level, message });
  };
  history.push(record);
  while (history.length > 50) history.shift();
  if (verb !== 'verify') noteControllerUser(user);
  running = record;

  void step(say, snapshot)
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
