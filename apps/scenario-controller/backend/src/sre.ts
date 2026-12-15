/**
 * Azure SRE Agent data plane (DR agent, sre-dr-cus). The controller identity
 * holds "SRE Agent Standard User" on that one agent only, which lets it list
 * threads (incident investigations) and fire the S03 HTTP trigger.
 */

import { call, resources } from './azure.js';
import { config } from './config.js';
import type { SreThread } from './types.js';

interface ThreadResource {
  id: string;
  title?: string;
  createdTimestamp?: string;
  status?: string;
  waitReason?: string;
  lastMessage?: { timeStamp?: string; text?: string; author?: { displayName?: string }; approval?: unknown; userQuestion?: unknown };
  incidentDetails?: { incidentPriority?: string; investigationStatus?: string; incidentStatus?: string } | null;
}

const sre = <T>(method: 'GET' | 'POST', path: string, body?: unknown) =>
  call<T>(method, `${config.sreDrEndpoint}${path}`, resources.sre(), body, 20_000);

function summarize(text: string | undefined): string | undefined {
  if (!text) return undefined;
  const clean = text
    .replace(/```[\s\S]*?```/g, ' ')
    .replace(/[#*_>`|]/g, '')
    .replace(/\s+/g, ' ')
    .trim();
  return clean.length > 220 ? `${clean.slice(0, 217)}…` : clean || undefined;
}

export async function readThreads(): Promise<SreThread[]> {
  if (!config.sreDrEndpoint) return [];
  const r = await sre<{ value?: ThreadResource[] }>('GET', '/api/v1/threads');
  return (r.body?.value ?? [])
    .map((t) => {
      const investigation = t.incidentDetails?.investigationStatus;
      return {
        id: t.id,
        title: t.title ?? '(untitled)',
        createdAt: t.createdTimestamp,
        lastAt: t.lastMessage?.timeStamp,
        lastAuthor: t.lastMessage?.author?.displayName,
        lastText: summarize(t.lastMessage?.text),
        priority: t.incidentDetails?.incidentPriority,
        investigationStatus: investigation,
        incidentStatus: t.incidentDetails?.incidentStatus,
        awaitingApproval:
          /pendinguserinput|awaiting/i.test(investigation ?? '') ||
          Boolean(t.lastMessage?.approval) ||
          Boolean(t.lastMessage?.userQuestion) ||
          /approval|input/i.test(t.waitReason ?? ''),
      };
    })
    .sort((a, b) => (b.lastAt ?? b.createdAt ?? '').localeCompare(a.lastAt ?? a.createdAt ?? ''))
    .slice(0, 8);
}

export async function fireMajorIncident(): Promise<{ incidentNumber: string; threadId?: string }> {
  const list = await sre<{ value?: { id?: string; triggerId?: string; name?: string }[] } | { id?: string; name?: string }[]>(
    'GET',
    '/api/v1/httptriggers',
  );
  const items = Array.isArray(list.body) ? list.body : (list.body?.value ?? []);
  const trigger = items.find((t) => t.name === config.sreTriggerName) as { id?: string; triggerId?: string } | undefined;
  const triggerId = trigger?.id ?? trigger?.triggerId;
  if (!triggerId) throw new Error(`HTTP trigger '${config.sreTriggerName}' not found on ${config.sreDrAgentName} (run ./scripts/configure-sre-agent.ps1)`);
  const incidentNumber = `INC${Math.floor(1_000_000 + Math.random() * 9_000_000)}`;
  const r = await sre<{ threadId?: string }>('POST', `/api/v1/httptriggers/trigger/${triggerId}`, {
    incidentNumber,
    priority: 'P1',
    shortDescription: 'Orders API unavailable for on-premises clients - suspected East US 2 regional outage',
    affectedService: 'Orders API',
    region: 'eastus2',
    openedAt: new Date().toISOString(),
    source: 'scenario-controller',
  });
  return { incidentNumber, threadId: r.body?.threadId };
}
