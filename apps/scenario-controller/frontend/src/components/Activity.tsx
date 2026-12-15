/** Recent Azure SRE Agent threads on sre-dr-cus and the controller's own action log. */
import type { ActionRecord, SreThread } from '../types';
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
            <span className="muted small">
              {a.user} · {fmtTime(a.startedAt)}
            </span>
          </summary>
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
