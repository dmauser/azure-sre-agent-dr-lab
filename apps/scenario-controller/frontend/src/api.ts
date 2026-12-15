import type { ActionRecord, InRegionStatus, ScenarioInfo, Snapshot, ZoneRow } from './types';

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
const post = <T,>(path: string) => request<T>(path, { method: 'POST', body: JSON.stringify({ confirm: true }) });

export type ScenarioVerb = 'inject' | 'verify' | 'reset';
export type ManualKind = 'failover' | 'failback';

export const api = {
  snapshot: () => request<Snapshot>('/snapshot'),
  scenarios: () => request<ScenarioInfo[]>('/scenarios'),
  me: () => request<{ user: string }>('/me'),
  action: (id: string) => request<ActionRecord>(`/actions/${encodeURIComponent(id)}`),
  scenario: (id: string, verb: ScenarioVerb) => post<ActionRecord>(`/scenarios/${encodeURIComponent(id)}/${verb}`),
  manual: (kind: ManualKind) => post<ActionRecord>(`/manual/${kind}`),
  inregion: () => request<InRegionStatus>('/inregion'),
  zones: (refresh = false) => request<ZoneRow[]>(`/zones${refresh ? '?refresh=1' : ''}`),
};
