import type { ActionRecord, DriftValues, InRegionStatus, ScenarioInfo, Snapshot, ZoneRow } from './types';

async function request<T>(path: string, init?: RequestInit): Promise<T> {
  const response = await fetch(`/api${path}`, {
    headers: { 'content-type': 'application/json' },
    credentials: 'same-origin',
    ...init,
  });
  const text = await response.text();
  if (!response.ok) {
    let message = `${response.status} ${response.statusText}`;
    try {
      const parsed = JSON.parse(text) as { error?: string };
      if (parsed.error) message = parsed.error;
    } catch {
      if (text) message = text.slice(0, 300);
    }
    throw new Error(message);
  }
  return (text ? JSON.parse(text) : {}) as T;
}

/** Every mutating call carries {"confirm": true}; the backend rejects anything else. */
const post = <T,>(path: string, extra: Record<string, unknown> = {}) =>
  request<T>(path, { method: 'POST', body: JSON.stringify({ ...extra, confirm: true }) });

export type ScenarioVerb = 'inject' | 'verify' | 'reset';
export type ManualKind = 'failover' | 'failback';

export const api = {
  snapshot: () => request<Snapshot>('/snapshot'),
  scenarios: () => request<ScenarioInfo[]>('/scenarios'),
  me: () => request<{ user: string }>('/me'),
  action: (id: string) => request<ActionRecord>(`/actions/${encodeURIComponent(id)}`),
  scenario: (id: string, verb: ScenarioVerb, mode?: string) => post<ActionRecord>(`/scenarios/${encodeURIComponent(id)}/${verb}`, mode ? { mode } : {}),
  manual: (kind: ManualKind, acceptDrift?: DriftValues & { phrase: string }) =>
    post<ActionRecord>(`/manual/${kind}`, acceptDrift ? { acceptDrift } : {}),
  inregion: () => request<InRegionStatus>('/inregion'),
  zones: (refresh = false) => request<ZoneRow[]>(`/zones${refresh ? '?refresh=1' : ''}`),
  resetClocks: () => post<{ clocksResetAt: string }>('/runbook/reset-clocks'),
};
