/**
 * Client views - what an internet client and an internal (on-prem) client
 * experience right now, side by side.
 *
 * Internet: the controller's own probes through Front Door every 10 s.
 * Internal: the on-prem VM probe rows in ApiProbe_CL (Log Analytics ingestion
 * lags 1-3 minutes, so the card shows its "as of" time honestly).
 */
import type { ClientView, SeriesPoint } from '../types';
import { ago, cx, isOk, regionLabel } from '../util';

export function ClientViews({ internet, internal }: { internet: ClientView; internal: ClientView }) {
  return (
    <div className="clients">
      <ClientCard view={internet} />
      <ClientCard view={internal} />
    </div>
  );
}

function ClientCard({ view }: { view: ClientView }) {
  const last = view.last;
  const ok = isOk(last?.status);
  const stale = (view.lagSeconds ?? 0) > 300;
  return (
    <section className={cx('card client', `client-${view.key}`, !last ? 'no-data' : ok ? 'is-ok' : 'is-bad')}>
      <header className="card-head">
        <div>
          <h2>
            <span className={cx('client-glyph', `flow-${view.key}`)} />
            {view.title}
          </h2>
          <p className="muted small">{view.source}</p>
        </div>
        <span className={cx('path-pill', `path-${view.path}`)}>
          {view.path === 'down' ? 'No healthy path' : `via ${regionLabel(view.path)}`}
        </span>
      </header>

      <div className="client-metrics">
        <Metric label="Status" value={last ? String(last.status || 'ERR') : '-'} tone={!last ? 'idle' : ok ? 'ok' : 'bad'} big />
        <Metric label="x-apim-region" value={last?.apimRegion || '-'} />
        <Metric label="x-backend-region" value={last?.backendRegion || '-'} />
        <Metric label="Latency" value={last ? `${last.latencyMs} ms` : '-'} />
        <Metric label={view.key === 'internal' ? 'Resolved IP' : 'Entry'} value={last?.resolved || '-'} mono />
        <Metric label="As of" value={view.asOf ? ago(view.asOf) : '-'} tone={stale ? 'warn' : undefined} />
      </div>

      <Sparkline series={view.series} />
      {view.extra ? (
        <p className="muted small extra">
          Also: /health/deep {view.extra.status || 'ERR'} from {view.extra.apimRegion || '?'} in {view.extra.latencyMs} ms
        </p>
      ) : null}
      {last?.error ? <p className="client-error mono small">{last.error}</p> : null}
      <p className="muted small note">{view.note}</p>
    </section>
  );
}

function Metric({ label, value, tone, big, mono }: { label: string; value: string; tone?: string; big?: boolean; mono?: boolean }) {
  return (
    <div className={cx('metric', big && 'big', tone && `tone-${tone}`)}>
      <div className="metric-label">{label}</div>
      <div className={cx('metric-value', mono && 'mono')} title={value}>
        {value}
      </div>
    </div>
  );
}

/** Per-minute stacked bars: East US 2 OK, Central US OK, failed. Line = average latency. */
export function Sparkline({ series, minutes = 60 }: { series: SeriesPoint[]; minutes?: number }) {
  const width = 600;
  const height = 74;
  const now = Date.now();
  const start = now - minutes * 60_000;
  const bw = width / minutes;
  const max = Math.max(1, ...series.map((p) => p.total));
  const maxLat = Math.max(50, ...series.map((p) => p.latency ?? 0));
  const pts = series
    .filter((p) => new Date(p.t).getTime() >= start)
    .map((p) => ({ ...p, i: Math.floor((new Date(p.t).getTime() - start) / 60_000) }))
    .filter((p) => p.i >= 0 && p.i < minutes);
  const latency = pts
    .filter((p) => p.latency !== null)
    .map((p) => `${(p.i + 0.5) * bw},${height - 4 - ((p.latency ?? 0) / maxLat) * (height - 12)}`)
    .join(' ');
  return (
    <div className="spark">
      <svg viewBox={`0 0 ${width} ${height}`} preserveAspectRatio="none" role="img" aria-label="Probe results per minute">
        {pts.map((p) => {
          const scale = (height - 6) / max;
          const failed = p.total - p.ok;
          const other = Math.max(0, p.ok - p.okPrimary - p.okDr);
          let y = height;
          const bars: { cls: string; h: number }[] = [
            { cls: 'b-primary', h: p.okPrimary * scale },
            { cls: 'b-dr', h: p.okDr * scale },
            { cls: 'b-other', h: other * scale },
            { cls: 'b-fail', h: failed * scale },
          ];
          return (
            <g key={p.t}>
              {bars
                .filter((b) => b.h > 0)
                .map((b) => {
                  y -= b.h;
                  return <rect key={b.cls} className={b.cls} x={p.i * bw + 1} y={y} width={Math.max(1, bw - 2)} height={b.h} rx={1.5} />;
                })}
              <title>
                {`${new Date(p.t).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' })}: ${p.ok}/${p.total} OK (EUS2 ${p.okPrimary}, CUS ${p.okDr})${p.latency !== null ? `, ${p.latency} ms` : ''}`}
              </title>
            </g>
          );
        })}
        {latency ? <polyline className="lat" points={latency} /> : null}
      </svg>
      <div className="spark-axis">
        <span>-{minutes} min</span>
        <span className="spark-key">
          <i className="b-primary" /> East US 2 <i className="b-dr" /> Central US <i className="b-fail" /> failed <i className="lat-key" /> latency
        </span>
        <span>now</span>
      </div>
    </div>
  );
}
