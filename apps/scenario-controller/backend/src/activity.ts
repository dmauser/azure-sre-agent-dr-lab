/**
 * Activity log reader: who changed DNS, Front Door origins, the Container Apps,
 * NSG rules, peerings, Chaos Studio, and who ran a command on the on-prem VM.
 * Callers are mapped to friendly actors (SRE agent identities, the controller,
 * a signed-in user) so the console can show the agent doing the work.
 */

import { ARM, call } from './azure.js';
import { config, sub } from './config.js';
import type { Change } from './types.js';

const INTERESTING = [
  'microsoft.network/privatednszones/a/write',
  'microsoft.cdn/profiles/origingroups/origins/write',
  'microsoft.app/containerapps/write',
  'microsoft.compute/virtualmachines/runcommand/action',
  'microsoft.network/networksecuritygroups/securityrules/write',
  'microsoft.network/networksecuritygroups/securityrules/delete',
  'microsoft.network/virtualnetworks/virtualnetworkpeerings/write',
  'microsoft.chaos/experiments/start/action',
  'microsoft.chaos/experiments/cancel/action',
  'microsoft.apimanagement/service/write',
  'microsoft.alertsmanagement/alerts/changestate/action',
];

const STATUS_RANK: Record<string, number> = { failed: 4, succeeded: 3, accepted: 2, started: 1 };

interface EventData {
  caller?: string;
  correlationId: string;
  eventTimestamp: string;
  operationName: { value: string };
  status: { value: string };
  resourceId: string;
  resourceGroupName: string;
}

/** Recent clicks in this controller, so its own changes can be attributed to the signed-in user. */
const controllerClicks: { at: number; user: string }[] = [];
export function noteControllerUser(user: string): void {
  controllerClicks.push({ at: Date.now(), user });
  while (controllerClicks.length > 50) controllerClicks.shift();
}

export function actorFor(caller: string | undefined, at: string): Pick<Change, 'actor' | 'actorKind'> {
  if (!caller) return { actor: 'Azure platform', actorKind: 'platform' };
  const id = caller.toLowerCase();
  if (config.controllerPrincipalId && id === config.controllerPrincipalId) {
    const t = Date.parse(at);
    const click = [...controllerClicks].reverse().find((c) => Math.abs(c.at - t) < 10 * 60_000);
    return { actor: `Scenario Controller${click ? ` (${click.user})` : ''}`, actorKind: 'controller' };
  }
  const known = config.actors[id];
  if (known) return { actor: known, actorKind: /sre agent/i.test(known) ? 'agent' : 'platform' };
  if (caller.includes('@')) return { actor: caller, actorKind: 'user' };
  return { actor: `principal ${caller.slice(0, 8)}…`, actorKind: 'unknown' };
}

async function readGroup(rg: string, since: string): Promise<EventData[]> {
  const filter = `eventTimestamp ge '${since}' and resourceGroupName eq '${rg}'`;
  const select = 'caller,correlationId,eventTimestamp,operationName,status,resourceId,resourceGroupName';
  let url: string | undefined =
    `${ARM}${sub()}/providers/Microsoft.Insights/eventtypes/management/values?api-version=${config.apiVersions.activity}` +
    `&$filter=${encodeURIComponent(filter)}&$select=${select}`;
  const events: EventData[] = [];
  for (let page = 0; url && page < 6; page++) {
    const r: { body?: { value?: EventData[]; nextLink?: string } } = await call('GET', url, `${ARM}/`);
    events.push(...(r.body?.value ?? []));
    url = r.body?.nextLink;
  }
  return events;
}

/** Interesting changes since `hours` ago, one entry per operation (correlation id + resource), oldest first. */
export async function readChanges(hours: number): Promise<Change[]> {
  const since = new Date(Date.now() - hours * 3_600_000).toISOString();
  const groups = [...new Set([config.rgGlobal, config.rgPrimary, config.rgDr, config.rgOnprem].filter(Boolean))];
  const all = (await Promise.all(groups.map((rg) => readGroup(rg, since)))).flat();

  const merged = new Map<string, EventData & { firstAt: string }>();
  for (const e of all) {
    const op = e.operationName?.value?.toLowerCase() ?? '';
    if (!INTERESTING.includes(op)) continue;
    const key = `${e.correlationId}|${e.resourceId.toLowerCase()}|${op}`;
    const prev = merged.get(key);
    if (!prev) {
      merged.set(key, { ...e, firstAt: e.eventTimestamp });
      continue;
    }
    const rank = STATUS_RANK[e.status?.value?.toLowerCase() ?? ''] ?? 0;
    const prevRank = STATUS_RANK[prev.status?.value?.toLowerCase() ?? ''] ?? 0;
    const firstAt = e.eventTimestamp < prev.firstAt ? e.eventTimestamp : prev.firstAt;
    if (rank > prevRank) merged.set(key, { ...e, firstAt, caller: e.caller || prev.caller });
    else prev.firstAt = firstAt;
  }

  return [...merged.values()]
    .map((e) => ({
      at: e.firstAt,
      operation: e.operationName.value,
      status: e.status.value,
      resource: e.resourceId.split('/').pop() ?? e.resourceId,
      resourceGroup: e.resourceGroupName,
      correlationId: e.correlationId,
      ...actorFor(e.caller, e.firstAt),
    }))
    .sort((a, b) => a.at.localeCompare(b.at));
}

export const is = {
  dns: (c: Change) => /privatednszones\/a\/write/i.test(c.operation) && c.resource.toLowerCase() === config.dnsRecord.toLowerCase(),
  origin: (c: Change) => /origins\/write/i.test(c.operation) && c.resource === config.afdPrimaryOrigin,
  drApp: (c: Change) =>
    /containerapps\/write/i.test(c.operation) && c.resourceGroup.toLowerCase() === config.rgDr.toLowerCase(),
  // The controller's own run commands start/stop the S06-S08 load generator; they are not a smoke test.
  runCommand: (c: Change) =>
    /runcommand\/action/i.test(c.operation) && c.resource.toLowerCase() === config.onpremVm.toLowerCase() && c.actorKind !== 'controller',
  faultRemoval: (c: Change) =>
    /securityrules\/delete|virtualnetworkpeerings\/write|experiments\/cancel/i.test(c.operation),
  ok: (c: Change) => /succeeded|accepted/i.test(c.status),
};
