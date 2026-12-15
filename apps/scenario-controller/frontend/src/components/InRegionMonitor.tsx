/**
 * Live monitoring for the in-region scenarios (S06-S10), read-only:
 *   - InRegionMonitor: app-lab-* alert matrix, orders-api gateway health over the alert window,
 *     revision / FAULT_* env per region and the getOrder operation policy (GET /api/inregion, 30 s).
 *     plus Replicas / RestartCount metrics and their metric alerts.
 *   - IdentitySignal: S10 global identity - client-app probe (fresh Entra token every run), the
 *     app-lab-client-* alerts and the Key Vault versions of the orders-client secret (metadata only).
 *   - ScenarioSignals: the 2-4 signals that matter for one scenario card (S09: replicas and restarts).
 *   - ZonePosture: the S09 zone table (GET /api/zones, on demand).
 */
import { useCallback, useEffect, useState, type ReactNode } from 'react';
import { api } from '../api';
import type { AlertKind, GatewayHealth, IdentityAlertKind, IdentityStatus, InRegionRegion, InRegionStatus, RuleStatus, ZoneRow } from '../types';
import { ago, cx } from '../util';

export const INREGION_POLL_MS = 30_000;

type Health = 'ok' | 'warn' | 'bad' | 'idle';
const REGIONS: { key: InRegionRegion; label: string }[] = [
  { key: 'primary', label: 'East US 2' },
  { key: 'dr', label: 'Central US' },
];
const KIND_LABEL: Record<AlertKind, string> = {
  '5xx': '5xx errors',
  latency: 'Latency p95',
  throttled: 'Throttled (429)',
  restarts: 'Container restarts',
  replicas: 'No running replica',
};
const ALL_KINDS: AlertKind[] = ['5xx', 'latency', 'throttled', 'restarts', 'replicas'];
const fmtNum = (v: number | null | undefined) => (v === null || v === undefined ? '–' : String(v));

/** Polls /api/inregion while mounted. */
export function useInRegionStatus(enabled: boolean): { status?: InRegionStatus; error?: string; refresh: () => void } {
  const [status, setStatus] = useState<InRegionStatus>();
  const [error, setError] = useState<string>();
  const refresh = useCallback(() => {
    api
      .inregion()
      .then((s) => {
        setStatus(s);
        setError(undefined);
      })
      .catch((e: Error) => setError(e.message));
  }, []);
  useEffect(() => {
    if (!enabled) return;
    refresh();
    const t = window.setInterval(refresh, INREGION_POLL_MS);
    return () => window.clearInterval(t);
  }, [enabled, refresh]);
  return { status, error, refresh };
}

type RuleLike = Pick<RuleStatus, 'name' | 'severity' | 'enabled' | 'status' | 'alertState' | 'firedAt' | 'resolvedAt'>;

const ruleHealth = (r?: RuleLike): Health => (!r ? 'idle' : r.status === 'fired' ? 'bad' : r.status === 'resolved' ? 'ok' : r.status === 'missing' ? 'warn' : 'idle');

function RulePill({ rule, notTracked }: { rule?: RuleLike; notTracked?: string }) {
  if (!rule) return <span className="sig-pill health-idle" title={notTracked}>{notTracked ? 'not tracked' : 'n/a'}</span>;
  const text =
    rule.status === 'fired'
      ? `Fired ${ago(rule.firedAt)}`
      : rule.status === 'resolved'
        ? `Resolved ${ago(rule.resolvedAt ?? rule.firedAt)}`
        : rule.status === 'missing'
          ? 'Rule missing'
          : 'Quiet (24 h)';
  return (
    <span className={cx('sig-pill', `health-${ruleHealth(rule)}`)} title={`${rule.name} · ${rule.severity ?? ''}${rule.alertState ? ` · ${rule.alertState}` : ''}${rule.enabled === false ? ' · DISABLED' : ''}`}>
      {text}
    </span>
  );
}

const fmtPct = (v: number | null | undefined) => (v === null || v === undefined ? '–' : `${v}%`);
const fmtMs = (v: number | null | undefined) => (v === null || v === undefined ? '–' : v >= 1000 ? `${(v / 1000).toFixed(1)} s` : `${v} ms`);

function level(value: number | null | undefined, limit: number, enoughCalls: boolean): Health {
  if (value === null || value === undefined || !enoughCalls) return 'idle';
  if (value > limit) return 'bad';
  return value > limit * 0.6 ? 'warn' : 'ok';
}

function gatewayLevels(g: GatewayHealth | undefined, t: InRegionStatus['thresholds']) {
  const enough = (g?.calls ?? 0) >= t.minCalls;
  return {
    err: level(g?.getOrder5xxPct, t.errorPct, enough),
    lat: level(g?.p95Ms, t.p95Ms, enough),
    thr: g ? (g.throttled429 >= t.throttled ? 'bad' : g.throttled429 > 0 ? 'warn' : 'ok') : ('idle' as Health),
  };
}

function Metric({ label, value, sub, health }: { label: string; value: string; sub?: string; health: Health }) {
  return (
    <div className={cx('mon-metric', `health-${health}`)}>
      <span className="mon-metric-label">{label}</span>
      <span className="mon-metric-value">{value}</span>
      {sub ? <span className="mon-metric-sub">{sub}</span> : null}
    </div>
  );
}

function RegionHealth({ label, g, t, minutes }: { label: string; g?: GatewayHealth; t: InRegionStatus['thresholds']; minutes: number }) {
  const lv = gatewayLevels(g, t);
  return (
    <div className="mon-region">
      <div className="mon-region-head">
        <strong>{label}</strong>
        <span className="muted small">
          {g?.calls ? `${g.calls} calls / ${minutes} min · last ${ago(g.lastCallAt)}` : `no orders-api calls in ${minutes} min`}
        </span>
      </div>
      <div className="mon-metrics">
        <Metric
          label="getOrder 5xx"
          value={fmtPct(g?.getOrder5xxPct)}
          sub={g ? `${g.getOrder5xx}/${g.getOrderCalls} · all ops ${fmtPct(g.all5xxPct)} (alert > ${t.errorPct}%)` : undefined}
          health={lv.err}
        />
        <Metric label="p95 TotalTime" value={fmtMs(g?.p95Ms)} sub={g ? `backend ${fmtMs(g.p95BackendMs)} (alert > ${fmtMs(t.p95Ms)})` : undefined} health={lv.lat} />
        <Metric label="HTTP 429" value={g ? String(g.throttled429) : '–'} sub={`alert ≥ ${t.throttled}`} health={lv.thr} />
      </div>
    </div>
  );
}

export function InRegionMonitor({ status, error, refresh }: { status?: InRegionStatus; error?: string; refresh: () => void }) {
  const t = status?.thresholds ?? { minCalls: 20, errorPct: 5, p95Ms: 1000, throttled: 10, restarts: 2, minReplicas: 1 };
  const rule = (kind: AlertKind, region: InRegionRegion) => status?.rules.find((r) => r.kind === kind && r.region === region);
  const policy = status?.operationPolicy;
  return (
    <section className="card mon">
      <div className="card-head">
        <div>
          <h3 className="mon-title">
            In-region monitor <span className="live-dot" aria-hidden /> <span className="muted small">live · every {INREGION_POLL_MS / 1000} s</span>
          </h3>
          <p className="muted small">
            APIM gateway logs (orders-api, last {status?.windowMinutes ?? 10} min - the same window the app-lab-* rules evaluate), alert state from Azure Monitor and the orders-api
            revision per region. Read-only.
          </p>
        </div>
        <div className="mon-head-right small muted">
          {status ? `updated ${ago(status.generatedAt)}` : error ? '' : 'loading…'}
          <button className="btn ghost" onClick={refresh}>
            Refresh
          </button>
        </div>
      </div>
      {error ? <p className="lvl-error small">Monitor unavailable: {error}</p> : null}
      {status?.errors.length ? (
        <p className="lvl-warn small">Partial data - failing sources: {status.errors.map((e) => e.source).join(', ')}</p>
      ) : null}

      <div className="mon-grid">
        <div className="mon-col">
          {REGIONS.map((r) => (
            <RegionHealth key={r.key} label={r.label} g={status?.gateway[r.key]} t={t} minutes={status?.windowMinutes ?? 10} />
          ))}
        </div>

        <div className="mon-col">
          <table className="mon-table">
            <thead>
              <tr>
                <th>app-lab-* alert</th>
                {REGIONS.map((r) => (
                  <th key={r.key}>{r.label}</th>
                ))}
              </tr>
            </thead>
            <tbody>
              {ALL_KINDS.map((k) => (
                <tr key={k}>
                  <td>
                    {KIND_LABEL[k]}{' '}
                    <span className="muted mono small" title={k === 'restarts' || k === 'replicas' ? 'metric alert on the container app' : 'log alert on the APIM gateway logs'}>
                      orders-{k}
                    </span>
                  </td>
                  {REGIONS.map((r) => (
                    <td key={r.key}>
                      <RulePill rule={rule(k, r.key)} notTracked={k === 'replicas' && r.key === 'dr' ? 'Not tracked: the DR orders-api idles at 0 replicas by design (warm standby)' : undefined} />
                    </td>
                  ))}
                </tr>
              ))}
            </tbody>
          </table>

          <table className="mon-table">
            <thead>
              <tr>
                <th>orders-api</th>
                {REGIONS.map((r) => (
                  <th key={r.key}>{r.label}</th>
                ))}
              </tr>
            </thead>
            <tbody>
              <tr>
                <td>Revision</td>
                {REGIONS.map((r) => {
                  const a = status?.apps[r.key];
                  const ready = a && a.latestRevision === a.latestReady;
                  return (
                    <td key={r.key} className="mono small">
                      {a ? (
                        <span className={ready ? '' : 'lvl-warn'} title={ready ? 'latest revision is ready' : `latest ready: ${a.latestReady || 'none'}`}>
                          {a.latestRevision.replace(/^.*--/, '--')}
                          {ready ? '' : ' (rolling out)'}
                        </span>
                      ) : (
                        '–'
                      )}
                    </td>
                  );
                })}
              </tr>
              <tr>
                <td>APP_VERSION</td>
                {REGIONS.map((r) => (
                  <td key={r.key} className="mono small">
                    {status?.apps[r.key]?.appVersion || '–'}
                  </td>
                ))}
              </tr>
              <tr>
                <td>FAULT_* env</td>
                {REGIONS.map((r) => {
                  const f = Object.entries(status?.apps[r.key]?.faults ?? {});
                  return (
                    <td key={r.key} className="mono small">
                      {f.length ? <span className="lvl-error">{f.map(([k, v]) => `${k}=${v}`).join(' ')}</span> : status?.apps[r.key] ? <span className="lvl-ok">none</span> : '–'}
                    </td>
                  );
                })}
              </tr>
              <tr>
                <td>
                  Replicas <span className="muted small">now / min {status?.metricWindowMinutes ?? 15} min</span>
                </td>
                {REGIONS.map((r) => {
                  const m = status?.containers?.[r.key];
                  const low = r.key === 'primary' && m?.minReplicas !== null && m?.minReplicas !== undefined && m.minReplicas < t.minReplicas;
                  return (
                    <td key={r.key} className={cx('mono small', low && 'lvl-error')}>
                      {m ? `${fmtNum(m.replicas)} / ${fmtNum(m.minReplicas)}` : '–'}
                    </td>
                  );
                })}
              </tr>
              <tr>
                <td>
                  Restarts <span className="muted small">max {status?.metricWindowMinutes ?? 15} min</span>
                </td>
                {REGIONS.map((r) => {
                  const m = status?.containers?.[r.key];
                  const hot = m?.restarts !== null && m?.restarts !== undefined && m.restarts > t.restarts;
                  return (
                    <td key={r.key} className={cx('mono small', hot ? 'lvl-error' : m?.restarts ? 'lvl-warn' : undefined)}>
                      {m ? fmtNum(m.restarts) : '–'}
                    </td>
                  );
                })}
              </tr>
              <tr>
                <td>getOrder policy</td>
                <td className="small" colSpan={2}>
                  {!policy ? (
                    '–'
                  ) : !policy.present ? (
                    <span className="lvl-ok">none (API-level policy only)</span>
                  ) : policy.injectedThrottle ? (
                    <span className="lvl-error">rate-limit-by-key 5 / 60 s (S08 injected)</span>
                  ) : (
                    <span className="lvl-warn">custom operation policy present</span>
                  )}
                  <span className="muted"> · East US 2 APIM</span>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </div>
      <IdentitySignal identity={status?.identity} />
    </section>
  );
}

const IDENTITY_LABEL: Record<IdentityAlertKind, string> = {
  'client-auth-failures': 'Client auth failures',
  'client-secret-expiring': 'Client secret expiring',
};
const identityRule = (i: IdentityStatus | undefined, k: IdentityAlertKind) => i?.rules.find((r) => r.kind === k);

function identityLevels(i: IdentityStatus | undefined) {
  const p = i?.probe;
  const t = i?.thresholds ?? { failurePct: 50, expiringDays: 14 };
  const failPct = p?.okPct === null || p?.okPct === undefined ? null : 100 - p.okPct;
  return {
    rate: (failPct === null ? 'idle' : failPct >= t.failurePct ? 'bad' : failPct > 0 ? 'warn' : 'ok') as Health,
    stage: (!p?.lastStage ? 'idle' : p.lastStage === 'ok' ? 'ok' : 'bad') as Health,
    days: (p?.secretExpiresInDays === null || p?.secretExpiresInDays === undefined || p.secretExpiresInDays < 0
      ? 'idle'
      : p.secretExpiresInDays <= t.expiringDays
        ? 'bad'
        : p.secretExpiresInDays <= t.expiringDays * 2
          ? 'warn'
          : 'ok') as Health,
  };
}

/** S10: global identity. Deliberately NOT per region - both APIM regions validate the same Entra tokens. */
function IdentitySignal({ identity }: { identity?: IdentityStatus }) {
  const p = identity?.probe;
  const lv = identityLevels(identity);
  const newest = identity?.secret?.versions[0];
  return (
    <div className="mon-identity">
      <div className="mon-region-head">
        <strong>Global identity · client-app probe</strong>
        <span className="muted small">
          orders-client app registration, fresh Entra token every run (Target=client-app) · not regional: a failure here is never a failover trigger
        </span>
      </div>
      <div className="mon-metrics">
        <Metric
          label="Success"
          value={fmtPct(p?.okPct)}
          sub={p?.total ? `${p.ok}/${p.total} runs / ${p.windowMinutes} min · last ${ago(p.lastAt)}` : `no client-app runs in ${p?.windowMinutes ?? 10} min`}
          health={lv.rate}
        />
        <Metric label="Last AuthStage" value={p?.lastStage || '–'} sub={p?.lastStatus ? `HTTP ${p.lastStatus}${p.apimRegion ? ` · ${p.apimRegion}` : ''}` : undefined} health={lv.stage} />
        <Metric
          label="Secret expires in"
          value={p?.secretExpiresInDays === null || p?.secretExpiresInDays === undefined || p.secretExpiresInDays < 0 ? '–' : `${p.secretExpiresInDays} d`}
          sub={`alert ≤ ${identity?.thresholds.expiringDays ?? 14} d`}
          health={lv.days}
        />
        <div className="mon-metric health-idle mon-identity-alerts">
          <span className="mon-metric-label">app-lab-client-* alerts</span>
          {(Object.keys(IDENTITY_LABEL) as IdentityAlertKind[]).map((k) => (
            <span key={k} className="small">
              {IDENTITY_LABEL[k]} <RulePill rule={identityRule(identity, k)} />
            </span>
          ))}
        </div>
      </div>
      {p?.lastError ? (
        <p className="lvl-error small mono mon-identity-error" title={p.lastError}>
          Last error: {p.lastError}
        </p>
      ) : null}
      {newest ? (
        <p className={cx('small', newest.injected ? 'lvl-error' : 'muted')}>
          Key Vault {identity?.secret?.vault}/{identity?.secret?.name}: newest version <span className="mono">{newest.version.slice(0, 12)}</span> created {ago(newest.created)}
          {newest.injected ? ' - INJECTED by S10 (lab-scenario=s10)' : ''}
        </p>
      ) : null}
    </div>
  );
}

/** S10 card: Key Vault versions of the orders-client secret, newest first (metadata only, never values). */
export function SecretVersions({ status }: { status?: InRegionStatus }) {
  const secret = status?.identity?.secret;
  if (!secret) return null;
  return (
    <table className="mon-table small">
      <thead>
        <tr>
          <th>Version</th>
          <th>Created</th>
          <th>Expires</th>
          <th>Injected</th>
        </tr>
      </thead>
      <tbody>
        {secret.versions.map((v) => (
          <tr key={v.version} className={v.enabled ? undefined : 'muted'}>
            <td className="mono" title={v.id}>
              {v.version.slice(0, 8)}
            </td>
            <td>{ago(v.created)}</td>
            <td className="mono">{v.expires ? v.expires.slice(0, 10) : 'never'}</td>
            <td className={v.injected ? 'lvl-error' : 'lvl-ok'}>{v.injected ? 'yes (s10)' : 'no'}</td>
          </tr>
        ))}
      </tbody>
    </table>
  );
}

/** Per-card live signals for S06-S10. */
export function ScenarioSignals({ id, status }: { id: string; status?: InRegionStatus }) {
  if (!status || !['s06', 's07', 's08', 's09', 's10'].includes(id)) return null;
  const t = status.thresholds;
  const g = status.gateway.primary;
  const lv = gatewayLevels(g, t);
  const app = status.apps.primary;
  const rule = (k: AlertKind) => status.rules.find((r) => r.kind === k && r.region === 'primary');
  const row = (label: string, value: ReactNode, health: Health = 'idle') => (
    <>
      <dt>{label}</dt>
      <dd className={cx(health !== 'idle' && `health-${health}`)}>{value}</dd>
    </>
  );
  const fault = (k: string) => app?.faults[k];
  return (
    <dl className="scenario-signals small">
      {id === 's06' ? (
        <>
          {row('Alert', <RulePill rule={rule('5xx')} />)}
          {row('getOrder 5xx', `${fmtPct(g?.getOrder5xxPct)} (${g?.getOrder5xx ?? 0}/${g?.getOrderCalls ?? 0})`, lv.err)}
          {row('Release', <span className="mono">{`${app?.appVersion || '?'}${fault('FAULT_ERROR_RATE') ? ` · FAULT_ERROR_RATE=${fault('FAULT_ERROR_RATE')}` : ''}`}</span>, fault('FAULT_ERROR_RATE') ? 'bad' : 'ok')}
        </>
      ) : null}
      {id === 's07' ? (
        <>
          {row('Alert', <RulePill rule={rule('latency')} />)}
          {row('p95', `${fmtMs(g?.p95Ms)} (backend ${fmtMs(g?.p95BackendMs)})`, lv.lat)}
          {row('Env', <span className="mono">{fault('FAULT_LATENCY_MS') ? `FAULT_LATENCY_MS=${fault('FAULT_LATENCY_MS')}` : 'no latency fault'}</span>, fault('FAULT_LATENCY_MS') ? 'bad' : 'ok')}
        </>
      ) : null}
      {id === 's08' ? (
        <>
          {row('Alert', <RulePill rule={rule('throttled')} />)}
          {row('HTTP 429', `${g?.throttled429 ?? 0} in ${status.windowMinutes} min`, lv.thr)}
          {row(
            'Policy',
            status.operationPolicy?.present ? (status.operationPolicy.injectedThrottle ? 'rate-limit 5 / 60 s on getOrder' : 'custom getOrder policy') : 'none on getOrder',
            status.operationPolicy?.present ? 'bad' : 'ok',
          )}
        </>
      ) : null}
      {id === 's10' ? (
        <>
          {row('Auth alert', <RulePill rule={identityRule(status.identity, 'client-auth-failures')} />)}
          {row('Expiry alert', <RulePill rule={identityRule(status.identity, 'client-secret-expiring')} />)}
          {row(
            'Client app',
            status.identity?.probe?.total
              ? `${fmtPct(status.identity.probe.okPct)} ok · stage ${status.identity.probe.lastStage || '?'} · secret ${status.identity.probe.secretExpiresInDays ?? '?'} d`
              : 'no client-app runs yet',
            identityLevels(status.identity).stage,
          )}
        </>
      ) : null}
      {id === 's09' ? (
        <>
          {row('Replicas', <RulePill rule={rule('replicas')} />)}
          {row(
            'Running',
            `${fmtNum(status.containers?.primary?.replicas)} now · min ${fmtNum(status.containers?.primary?.minReplicas)} in ${status.metricWindowMinutes} min`,
            status.containers?.primary?.minReplicas === null || status.containers?.primary?.minReplicas === undefined
              ? 'idle'
              : status.containers.primary.minReplicas < t.minReplicas
                ? 'bad'
                : 'ok',
          )}
          {row('Restarts', <RulePill rule={rule('restarts')} />)}
          {row(
            'Count',
            `${fmtNum(status.containers?.primary?.restarts)} in ${status.metricWindowMinutes} min (alert > ${t.restarts})`,
            status.containers?.primary?.restarts === null || status.containers?.primary?.restarts === undefined
              ? 'idle'
              : status.containers.primary.restarts > t.restarts
                ? 'bad'
                : status.containers.primary.restarts > 0
                  ? 'warn'
                  : 'ok',
          )}
        </>
      ) : null}
    </dl>
  );
}

/** S09 zone table, loaded on demand. */
export function ZonePosture() {
  const [rows, setRows] = useState<ZoneRow[]>();
  const [error, setError] = useState<string>();
  const [loading, setLoading] = useState(false);
  const load = (refresh = false) => {
    setLoading(true);
    api
      .zones(refresh)
      .then((r) => {
        setRows(r);
        setError(undefined);
      })
      .catch((e: Error) => setError(e.message))
      .finally(() => setLoading(false));
  };
  const gaps = rows?.filter((r) => r.region === 'primary' && r.survivesZoneLoss !== 'yes') ?? [];
  return (
    <div className="zone-posture small">
      {!rows ? (
        <button className="btn" disabled={loading} onClick={() => load()}>
          {loading ? 'Reading zone posture…' : 'Show zone posture'}
        </button>
      ) : (
        <>
          <p className={gaps.length ? 'lvl-warn' : 'lvl-ok'}>
            {gaps.length ? `East US 2 gaps: ${gaps.map((g) => g.component).join(', ')}` : 'Every East US 2 component survives a zone loss'}{' '}
            <button className="btn ghost" disabled={loading} onClick={() => load(true)}>
              {loading ? '…' : 'Refresh'}
            </button>
          </p>
          <table className="mon-table">
            <thead>
              <tr>
                <th>Region</th>
                <th>Component</th>
                <th>SKU</th>
                <th>Zones</th>
                <th>Zone loss</th>
              </tr>
            </thead>
            <tbody>
              {rows.map((r) => (
                <tr key={`${r.region}-${r.component}-${r.name}`}>
                  <td>{r.region === 'primary' ? 'East US 2' : r.region === 'dr' ? 'Central US' : 'on-prem'}</td>
                  <td title={r.name}>{r.component}</td>
                  <td className="mono">{r.sku || '–'}</td>
                  <td className="mono">{r.zones}</td>
                  <td className={r.survivesZoneLoss === 'yes' ? 'lvl-ok' : r.survivesZoneLoss === 'no' ? 'lvl-error' : 'muted'}>{r.survivesZoneLoss}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </>
      )}
      {error ? <p className="lvl-error">Zone posture unavailable: {error}</p> : null}
    </div>
  );
}
