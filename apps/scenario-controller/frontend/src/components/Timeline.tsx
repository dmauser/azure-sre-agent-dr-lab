/** Failover story: activity-log changes, alerts, Chaos runs, agent threads and controller actions. */
import type { TimelineEvent } from '../types';
import { cx, fmtDateTime } from '../util';

const KIND_ICON: Record<TimelineEvent['kind'], string> = {
  change: '⇄',
  alert: '⚑',
  chaos: '✶',
  controller: '■',
  probe: '◉',
  agent: '◆',
};

export function Timeline({ events }: { events: TimelineEvent[] }) {
  if (!events.length) return <p className="empty">No events in the last few hours.</p>;
  return (
    <ol className="timeline">
      {events.map((e, i) => (
        <li key={`${e.at}-${i}`} className={cx('tl', `sev-${e.severity}`, `kind-${e.kind}`)}>
          <span className="tl-icon">{KIND_ICON[e.kind]}</span>
          <div className="tl-body">
            <div className="tl-head">
              <span className="tl-title">{e.title}</span>
              <span className="tl-time mono">{fmtDateTime(e.at)}</span>
            </div>
            {e.detail ? <div className="tl-detail">{e.detail}</div> : null}
            {e.actor ? <span className={cx('actor', `actor-${e.actorKind ?? 'unknown'}`)}>{e.actor}</span> : null}
          </div>
        </li>
      ))}
    </ol>
  );
}
