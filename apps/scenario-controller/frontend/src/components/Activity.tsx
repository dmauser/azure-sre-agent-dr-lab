/** Recent Azure SRE Agent threads on sre-dr-cus and the controller's own action log. */
import type { ActionCheck, ActionRecord, RecoveryOutcome, SreThread } from '../types';
import { ago, cx, fmtTime } from '../util';

export function SreThreads({ threads, reachable, error, link }: { threads: SreThread[]; reachable: boolean; error?: string; link: string }) {
  if (!reachable) {
    return (
      <p className="empty">
        Agent threads unavailable{error ? ` (${error.slice(0, 120)})` : ''}. Open the{' '}
        <a href={link} target="_blank" rel="noreferrer">
          SRE Agent portal
        </a>
        .
      </p>
    );
  }
  if (!threads.length) return <p className="empty">No recent threads on the DR agent.</p>;
  return (
    <ul className="threads">
      {threads.map((t) => (
        <li key={t.id} className={cx('thread', t.awaitingApproval && 'awaiting')}>
          <div className="thread-head">
            <span className="thread-title">{t.title}</span>
            {t.awaitingApproval ? <span className="pill warn">Awaiting approval</span> : t.investigationStatus ? <span className="pill">{t.investigationStatus}</span> : null}
          </div>
          <div className="muted small">
            {t.priority ? `${t.priority} · ` : ''}
            {t.incidentStatus ? `${t.incidentStatus} · ` : ''}
            updated {ago(t.lastAt ?? t.createdAt)}
            {t.lastAuthor ? ` by ${t.lastAuthor}` : ''}
          </div>
          {t.lastText ? <div className="thread-text">{t.lastText}</div> : null}
        </li>
      ))}
    </ul>
  );
}

export function ActionLog({ actions }: { actions: ActionRecord[] }) {
  if (!actions.length) return <p className="empty">No controller actions yet. Scenario and manual actions appear here with their full log.</p>;
  return (
    <div className="actions">
      {actions.slice(0, 6).map((a) => (
        <details key={a.id} className={cx('action', a.finishedAt ? (a.ok ? 'ok' : 'bad') : 'running')} open={!a.finishedAt || a === actions[0]}>
          <summary>
            <span className="action-state">{a.finishedAt ? (a.ok ? '✓' : '✕') : <span className="spinner" />}</span>
            <span className="mono">{a.action}</span>
            {a.outcome ? <span className={cx('pill', OUTCOME[a.outcome].tone)}>{a.outcome}</span> : null}
            <span className="muted small">
              {a.user} · {fmtTime(a.startedAt)}
            </span>
          </summary>
          {a.checks?.length ? <RecoveryChecks a={a} /> : null}
          <ol className="action-log mono">
            {a.log.map((l, i) => (
              <li key={i} className={`lvl-${l.level}`}>
                <span className="muted">{fmtTime(l.at)}</span> {l.message}
              </li>
            ))}
          </ol>
        </details>
      ))}
    </div>
  );
}

const OUTCOME: Record<RecoveryOutcome, { tone: string; text: string }> = {
  IN_PROGRESS: { tone: '', text: 'Recovery in progress' },
  BLOCKED: { tone: 'warn', text: 'Blocked before cutover - DNS was not changed' },
  CUTOVER_PENDING_VERIFICATION: { tone: 'warn', text: 'DNS changed - verifying client recovery' },
  RECOVERED: { tone: 'ok', text: 'Internal recovery verified' },
  DEGRADED: { tone: 'bad', text: 'DNS changed but client recovery NOT verified' },
  FAILED: { tone: 'bad', text: 'Execution error' },
};

const ICON: Record<ActionCheck['status'], string> = {
  pending: '○',
  running: '◐',
  passed: '✓',
  failed: '✕',
  blocked: '⛔',
  unknown: '?',
  timed_out: '⧗',
};

/** Live readiness checklist for manual failover; an incomplete step is never shown as passed. */
function RecoveryChecks({ a }: { a: ActionRecord }) {
  const f = a.facts;
  const o = a.outcome ? OUTCOME[a.outcome] : undefined;
  return (
    <div className="recovery">
      {o ? <div className={cx('recovery-result', `tone-${o.tone || 'info'}`)}>Result: {o.text}</div> : null}
      <ul className="recovery-checks">
        {a.checks!.map((c) => (
          <li key={c.id} className={`chk-${c.status}`} title={c.status.replace('_', ' ')}>
            <span className="chk-icon">{c.status === 'running' ? <span className="spinner" /> : ICON[c.status]}</span>
            <span className="chk-label">{c.label}</span>
            {c.detail ? <span className="chk-detail muted small">{c.detail}</span> : null}
          </li>
        ))}
      </ul>
      {f ? (
        <dl className="recovery-facts small">
          <dt>DNS changed</dt>
          <dd>{f.dnsChanged ? `yes${f.cutoverAt ? ` at ${fmtTime(f.cutoverAt)}` : ''}` : 'no'}</dd>
          <dt>DR warmed</dt>
          <dd>{f.drWarmed ? 'yes (minReplicas 1, left warm)' : 'not changed by this run'}</dd>
          {f.driftAcceptance ? (
            <>
              <dt>Drift accepted</dt>
              <dd>
                by {f.driftAcceptance.by} at {fmtTime(f.driftAcceptance.at)}: DR {f.driftAcceptance.values.drVersion} vs primary {f.driftAcceptance.values.primaryVersion}
              </dd>
            </>
          ) : null}
          {f.internet ? (
            <>
              <dt>Internet (Front Door)</dt>
              <dd>{f.internet} - independent, not modified</dd>
            </>
          ) : null}
        </dl>
      ) : null}
      {f?.nextSteps?.length ? (
        <ul className="recovery-next small">
          {f.nextSteps.map((s) => (
            <li key={s}>{s}</li>
          ))}
        </ul>
      ) : null}
    </div>
  );
}