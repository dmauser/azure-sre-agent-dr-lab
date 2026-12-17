/**
 * Runbook progress - which step of the failover / failback the lab is in.
 *
 * Purely derived from live state by the backend (activity log, DNS, Front
 * Door, container app, probes, alerts, Chaos). The UI only ticks the RTO
 * timer and the stability countdown between snapshots.
 */
import { useEffect, useState } from 'react';
import type { Runbook, RunbookStep, SreThread } from '../types';
import { cx, fmtDuration, fmtTime, secondsSince } from '../util';
import { ConfirmDialog } from './ConfirmDialog';

const PHASE_LABEL: Record<Runbook['phase'], string> = {
  normal: 'Normal operations',
  incident: 'Incident - failover',
  mitigated: 'Mitigated on DR',
  failback: 'Failback in progress',
  restored: 'Restored to primary',
};

export function RunbookTracker({
  runbook,
  generatedAt,
  threads,
  sreLink,
  onResetClocks,
}: {
  runbook: Runbook;
  generatedAt: string;
  threads: SreThread[];
  sreLink: string;
  onResetClocks?: () => Promise<void>;
}) {
  const [now, setNow] = useState(Date.now());
  const [confirmReset, setConfirmReset] = useState(false);
  const [resetting, setResetting] = useState(false);
  const canReset = runbook.phase === 'normal' || runbook.phase === 'restored';
  useEffect(() => {
    const t = setInterval(() => setNow(Date.now()), 1000);
    return () => clearInterval(t);
  }, []);

  const target = runbook.rtoTargetMinutes * 60;
  const rto = runbook.rtoRunning ? secondsSince(runbook.impactStart, now) : runbook.rtoSeconds;
  const rtoPct = rto === undefined ? 0 : Math.min(100, (rto / target) * 100);
  const rtoTone = rto === undefined ? 'idle' : rto <= target * 0.66 ? 'ok' : rto <= target ? 'warn' : 'bad';
  const drift = secondsSince(generatedAt, now) ?? 0;
  const stability =
    runbook.stabilityRemainingSeconds !== undefined ? Math.max(0, runbook.stabilityRemainingSeconds - drift) : undefined;
  const total =
    runbook.phase === 'restored' || runbook.phase === 'normal' ? runbook.totalSeconds : secondsSince(runbook.impactStart, now);
  const approval = threads.find((t) => t.awaitingApproval);
  const failbackActive = runbook.phase === 'failback' || runbook.phase === 'restored' || runbook.phase === 'mitigated';

  return (
    <section className={cx('card runbook', `phase-${runbook.phase}`)}>
      <header className="card-head">
        <div>
          <h2>Runbook progress</h2>
          <p className="muted small">Derived live from activity log, DNS, Front Door, replicas and probes</p>
        </div>
        <div className="runbook-head-right">
          <span className={cx('phase-pill', `phase-${runbook.phase}`)}>
            <span className="dot" />
            {PHASE_LABEL[runbook.phase]}
          </span>
          {onResetClocks ? (
            <button
              className="btn ghost small"
              disabled={!canReset || resetting}
              title={canReset ? 'Ignore earlier drills: clear RTO and duration clocks' : 'Available when the lab is Normal or Restored'}
              onClick={() => setConfirmReset(true)}
            >
              ↺ Reset clocks
            </button>
          ) : null}
        </div>
      </header>

      <p className="runbook-headline">{runbook.headline}</p>
      {runbook.clocksResetAt ? (
        <p className="muted small">
          Clocks reset {fmtTime(runbook.clocksResetAt)}
          {runbook.clocksResetBy ? ` by ${runbook.clocksResetBy}` : ''} - earlier events ignored
        </p>
      ) : null}

      <ConfirmDialog
        open={confirmReset}
        title="Reset runbook clocks"
        body="Clears the RTO and failover duration clocks and the step history so the next drill starts from zero. Nothing in Azure is changed; the activity log, probes and alerts are untouched."
        details={['Only the runbook panel ignores events before now', 'A controller restart falls back to the normal lookback window']}
        confirmLabel="Reset clocks"
        busy={resetting}
        onCancel={() => setConfirmReset(false)}
        onConfirm={async () => {
          setResetting(true);
          try {
            await onResetClocks?.();
          } finally {
            setResetting(false);
            setConfirmReset(false);
          }
        }}
      />

      <div className="rto-grid">
        <div className={cx('rto', `tone-${rtoTone}`)}>
          <div className="rto-label">{runbook.rtoRunning ? 'RTO clock (running)' : 'RTO'}</div>
          <div className="rto-value mono">{fmtDuration(rto)}</div>
          <div className="rto-bar">
            <span style={{ width: `${rtoPct}%` }} />
            <i style={{ left: '100%' }} />
          </div>
          <div className="rto-foot">
            target {runbook.rtoTargetMinutes} min
            {runbook.impactStart ? ` · impact ${fmtTime(runbook.impactStart)}` : ''}
            {runbook.mitigatedAt ? ` · mitigated ${fmtTime(runbook.mitigatedAt)}` : ''}
          </div>
        </div>
        <div className="rto side">
          {stability !== undefined && stability > 0 ? (
            <>
              <div className="rto-label">Primary stability window</div>
              <div className="rto-value mono">{fmtDuration(stability)}</div>
              <div className="rto-foot">failback allowed when this reaches 0</div>
            </>
          ) : (
            <>
              <div className="rto-label">{runbook.phase === 'restored' ? 'Total failover duration' : 'Incident duration'}</div>
              <div className="rto-value mono">{runbook.impactStart ? fmtDuration(total) : '-'}</div>
              <div className="rto-foot">
                {runbook.restoredAt ? `restored ${fmtTime(runbook.restoredAt)}` : runbook.impactStart ? 'impact → now' : 'no incident in window'}
              </div>
            </>
          )}
        </div>
      </div>

      {approval ? (
        <a className="approval-banner" href={sreLink} target="_blank" rel="noreferrer">
          <span className="dot pulse" />
          <span>
            <strong>SRE Agent is waiting for a human (approval / input)</strong>
            <span className="muted small"> · {approval.title}</span>
          </span>
          <span className="arrow">Open ↗</span>
        </a>
      ) : null}

      <StepList title="Failover" steps={runbook.failover} current={runbook.currentStep} dim={failbackActive && runbook.phase !== 'mitigated'} />
      <StepList title="Failback" steps={runbook.failback} current={runbook.currentStep} dim={!failbackActive} />
    </section>
  );
}

function StepList({ title, steps, current, dim }: { title: string; steps: RunbookStep[]; current?: string; dim: boolean }) {
  const done = steps.filter((s) => s.status === 'done' || s.status === 'skipped').length;
  return (
    <div className={cx('steps', dim && 'dim')}>
      <div className="steps-head">
        <span>{title}</span>
        <span className="muted small">
          {done}/{steps.length}
        </span>
      </div>
      <ol>
        {steps.map((s, i) => (
          <li key={s.key} className={cx('step', `st-${s.status}`, s.key === current && 'current')}>
            <span className="step-icon">{s.status === 'done' ? '✓' : s.status === 'failed' ? '!' : s.status === 'skipped' ? '–' : i}</span>
            <div className="step-body">
              <div className="step-title">
                <span>{s.title}</span>
                {s.at ? <span className="step-time mono">{fmtTime(s.at)}</span> : null}
              </div>
              <div className="step-detail">{s.detail}</div>
              {s.actor ? <span className={cx('actor', `actor-${s.actorKind ?? 'unknown'}`)}>{actorIcon(s.actorKind)} {s.actor}</span> : null}
            </div>
          </li>
        ))}
      </ol>
    </div>
  );
}

function actorIcon(kind?: string): string {
  switch (kind) {
    case 'agent':
      return '◆';
    case 'user':
      return '●';
    case 'controller':
      return '■';
    default:
      return '○';
  }
}
