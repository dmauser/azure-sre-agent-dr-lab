/**
 * Scenario cards (S01-S05) plus the manual failover / failback fallback.
 *
 * Each action goes through a confirm dialog and runs server-side under a single
 * mutex; progress shows up in the action log and on the timeline.
 */
import { useState } from 'react';
import { api, type ManualKind, type ScenarioVerb } from '../api';
import type { ScenarioInfo } from '../types';
import { cx } from '../util';
import { ConfirmDialog } from './ConfirmDialog';

const WHAT: Record<string, Partial<Record<ScenarioVerb, string[]>>> = {
  s01: {
    inject: ['Starts Chaos Studio experiment chaos-drlab-apim-eus2-outage (NSG deny on the primary APIM subnet).', 'Internal and internet clients start failing within ~1 minute.'],
    reset: ['Cancels the Chaos experiment and removes any leftover chaos NSG rule.', 'Does NOT fail back - let the SRE Agent run the failback runbook.'],
  },
  s02: {
    inject: ['Sends a simulated Azure Service Health incident (Active) for East US 2 through the Logs Ingestion API.', 'No real fault - clients stay healthy.'],
    reset: ['Marks the simulated Service Health incident Resolved.'],
  },
  s03: {
    inject: ['Calls the SRE Agent HTTP trigger with a ServiceNow-style P1 payload.', 'A new investigation thread starts on sre-dr-cus.'],
    reset: ['Nothing to undo - close the thread in the SRE Agent portal.'],
  },
  s04: {
    inject: ['Sets APP_VERSION=0.9.0-stale on the DR orders-api (new revision).', 'Primary stays on the current version - configuration drift.'],
    reset: ['Restores the DR APP_VERSION to match primary.'],
  },
  s05: {
    inject: [
      'Disables on-prem ↔ East US 2 peering traffic, blocks Front Door at the primary App Gateway,',
      'starts the APIM Chaos experiment and sends a Service Health incident.',
    ],
    reset: ['Restores peering, removes the App Gateway deny rule, cancels Chaos and resolves Service Health.', 'Does NOT fail back.'],
  },
};

interface Pending {
  title: string;
  body: string;
  details?: string[];
  label: string;
  destructive: boolean;
  run: () => Promise<unknown>;
}

export function Scenarios({
  scenarios,
  busy,
  onStarted,
}: {
  scenarios: ScenarioInfo[];
  busy: boolean;
  onStarted: (message: string, error?: boolean) => void;
}) {
  const [pending, setPending] = useState<Pending | null>(null);
  const [running, setRunning] = useState(false);

  const confirm = async () => {
    if (!pending) return;
    setRunning(true);
    try {
      await pending.run();
      onStarted(`${pending.label} started - follow it in the action log`);
    } catch (err) {
      onStarted((err as Error).message, true);
    } finally {
      setRunning(false);
      setPending(null);
    }
  };

  const ask = (s: ScenarioInfo, verb: ScenarioVerb) =>
    setPending({
      title: `${verb === 'inject' ? 'Inject' : verb === 'verify' ? 'Verify' : 'Reset'} ${s.title}?`,
      body: verb === 'inject' ? s.summary : verb === 'verify' ? `Checks the expected outcome: ${s.expected}` : 'Removes what this scenario injected.',
      details: WHAT[s.id]?.[verb],
      label: `${s.id.toUpperCase()} ${verb}`,
      destructive: verb === 'inject',
      run: () => api.scenario(s.id, verb),
    });

  const askManual = (kind: ManualKind) =>
    setPending({
      title: kind === 'failover' ? 'Manual failover to Central US?' : 'Manual failback to East US 2?',
      body:
        'MANUAL FALLBACK. In this lab the Azure SRE Agents are the primary actors and run this runbook with human approval. Use this only if the agents are unavailable.',
      details:
        kind === 'failover'
          ? ['DR orders-api minReplicas 0 → 1 and wait for a ready replica', 'api.contoso.internal → DR APIM IP', 'Disable Front Door origin agw-eus2', 'APIM SKU is NOT changed (read-only here)']
          : ['Refuses while faults are still active', 'api.contoso.internal → primary APIM IP', 'Enable Front Door origin agw-eus2', 'DR orders-api minReplicas → 0'],
      label: `Manual ${kind}`,
      destructive: true,
      run: () => api.manual(kind),
    });

  return (
    <>
      <div className="scenarios">
        {scenarios.map((s) => (
          <article key={s.id} className={cx('scenario', `sev-${s.severity}`)}>
            <header>
              <span className="scenario-id">{s.id.toUpperCase()}</span>
              <span className={cx('sev', `sev-${s.severity}`)}>{s.severity}</span>
            </header>
            <h3>{s.title.replace(/^S0\d · /, '')}</h3>
            <p className="scenario-summary">{s.summary}</p>
            <p className="muted small">{s.story}</p>
            <p className="expected small">
              <strong>Expect:</strong> {s.expected}
            </p>
            <div className="scenario-actions">
              <button className="btn danger" disabled={busy} onClick={() => ask(s, 'inject')}>
                Inject
              </button>
              <button className="btn" disabled={busy} onClick={() => ask(s, 'verify')}>
                Verify
              </button>
              <button className="btn ghost" disabled={busy} onClick={() => ask(s, 'reset')}>
                Reset
              </button>
            </div>
          </article>
        ))}
        <article className="scenario manual">
          <header>
            <span className="scenario-id">MANUAL</span>
            <span className="sev sev-fallback">fallback only</span>
          </header>
          <h3>Manual failover / failback</h3>
          <p className="scenario-summary">
            The SRE Agents (<span className="mono">sre-dr-cus</span>) own the runbook and ask for approval. These buttons are the break-glass path when they cannot.
          </p>
          <p className="muted small">DNS swap, Front Door origin pin and DR replicas. APIM SKU promotion is never done from this console.</p>
          <div className="scenario-actions">
            <button className="btn warn" disabled={busy} onClick={() => askManual('failover')}>
              Fail over
            </button>
            <button className="btn warn" disabled={busy} onClick={() => askManual('failback')}>
              Fail back
            </button>
          </div>
        </article>
      </div>
      <ConfirmDialog
        open={Boolean(pending)}
        title={pending?.title ?? ''}
        body={pending?.body ?? ''}
        details={pending?.details}
        confirmLabel={pending?.destructive ? 'Yes, run it' : 'Run'}
        destructive={pending?.destructive}
        busy={running}
        onConfirm={confirm}
        onCancel={() => setPending(null)}
      />
    </>
  );
}
