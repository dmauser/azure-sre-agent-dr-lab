/**
 * Scenario Controller - operations console for the APIM regional failover lab.
 *
 * Polls GET /api/snapshot every 5 s. Layout, top to bottom:
 * live architecture + runbook progress, client views, status gauges,
 * scenarios, then the failover story (timeline, agent threads, action log).
 */
import { useCallback, useEffect, useRef, useState } from 'react';
import { api } from './api';
import { ArchitectureDiagram } from './components/ArchitectureDiagram';
import { ClientViews } from './components/ClientViews';
import { Gauges } from './components/Gauges';
import { RunbookTracker } from './components/RunbookTracker';
import { Scenarios } from './components/Scenarios';
import { Timeline } from './components/Timeline';
import { ActionLog, SreThreads } from './components/Activity';
import type { ScenarioInfo, Snapshot } from './types';
import { ago, cx } from './util';

const POLL_MS = 5000;

type Theme = 'dark' | 'light';

function useTheme(): [Theme, () => void] {
  const [theme, setTheme] = useState<Theme>(() => (document.documentElement.dataset.theme === 'light' ? 'light' : 'dark'));
  useEffect(() => {
    document.documentElement.dataset.theme = theme;
    try {
      localStorage.setItem('dr-lab-theme', theme);
    } catch {
      /* private mode */
    }
  }, [theme]);
  return [theme, () => setTheme((t) => (t === 'dark' ? 'light' : 'dark'))];
}

export default function App() {
  const [snapshot, setSnapshot] = useState<Snapshot | null>(null);
  const [scenarios, setScenarios] = useState<ScenarioInfo[]>([]);
  const [user, setUser] = useState<string>('');
  const [error, setError] = useState<string | null>(null);
  const [toast, setToast] = useState<{ text: string; error?: boolean } | null>(null);
  const [, setTick] = useState(0);
  const [theme, toggleTheme] = useTheme();
  const timer = useRef<number | undefined>(undefined);

  const load = useCallback(async () => {
    try {
      const s = await api.snapshot();
      setSnapshot(s);
      setError(null);
    } catch (err) {
      setError((err as Error).message);
    }
  }, []);

  useEffect(() => {
    void load();
    api.scenarios().then(setScenarios).catch(() => undefined);
    api.me().then((m) => setUser(m.user)).catch(() => undefined);
    timer.current = window.setInterval(() => void load(), POLL_MS);
    const tick = window.setInterval(() => setTick((t) => t + 1), 1000);
    return () => {
      window.clearInterval(timer.current);
      window.clearInterval(tick);
    };
  }, [load]);

  useEffect(() => {
    if (!toast) return;
    const t = window.setTimeout(() => setToast(null), 6000);
    return () => window.clearTimeout(t);
  }, [toast]);

  const busy = Boolean(snapshot?.actions.some((a) => !a.finishedAt));
  const links = snapshot?.lab.links;

  return (
    <div className="app">
      <header className="topbar">
        <div className="brand">
          <span className="logo" aria-hidden>
            <svg viewBox="0 0 32 32" width="28" height="28">
              <circle cx="16" cy="16" r="14" fill="var(--accent)" />
              <path d="M9 17h5l2-6 3 11 2-5h3" stroke="white" strokeWidth="2.4" fill="none" strokeLinecap="round" strokeLinejoin="round" />
            </svg>
          </span>
          <div>
            <div className="brand-title">Regional Failover Lab</div>
            <div className="brand-sub">Scenario Controller · APIM East US 2 ⇄ Central US</div>
          </div>
        </div>
        {snapshot ? (
          <span className={cx('phase-pill', 'big', `phase-${snapshot.runbook.phase}`)}>
            <span className="dot" />
            {snapshot.runbook.headline}
          </span>
        ) : null}
        <nav className="links">
          {links?.sre ? <a href={links.sre} target="_blank" rel="noreferrer">SRE Agent ↗</a> : null}
          {links?.workbook ? <a href={links.workbook} target="_blank" rel="noreferrer">Workbook ↗</a> : null}
          {links?.logs ? <a href={links.logs} target="_blank" rel="noreferrer">Logs ↗</a> : null}
          {links?.frontDoor ? <a href={links.frontDoor} target="_blank" rel="noreferrer">Front Door ↗</a> : null}
          {links?.appInsights ? <a href={links.appInsights} target="_blank" rel="noreferrer">App Insights ↗</a> : null}
        </nav>
        <div className="topbar-right">
          <span className={cx('live', error ? 'stale' : 'ok')} title={error ?? undefined}>
            <span className="dot" />
            {error ? 'reconnecting' : snapshot ? `updated ${ago(snapshot.generatedAt)}` : 'connecting'}
          </span>
          {user ? <span className="user">{user}</span> : null}
          <button className="btn ghost theme-toggle" onClick={toggleTheme} aria-label="Toggle theme">
            {theme === 'dark' ? '☀' : '☾'}
          </button>
        </div>
      </header>

      {!snapshot ? (
        <main className="loading">
          <span className="spinner big" />
          <p>{error ?? 'Collecting the first snapshot from Azure…'}</p>
        </main>
      ) : (
        <main className="content">
          {snapshot.errors.length ? (
            <details className="errors">
              <summary>
                {snapshot.errors.length} data source{snapshot.errors.length === 1 ? '' : 's'} degraded - the console shows what it could read
              </summary>
              <ul>
                {snapshot.errors.map((e) => (
                  <li key={e.source}>
                    <strong>{e.source}</strong>: <span className="mono small">{e.message}</span>
                  </li>
                ))}
              </ul>
            </details>
          ) : null}

          <div className="hero">
            <div className="hero-main">
            <section className="card diagram-card">
              <header className="card-head">
                <div>
                  <h2>Live architecture</h2>
                  <p className="muted small">
                    Internal path follows <span className="mono">{snapshot.lab.apiHostname}</span>; internet path follows Front Door origins and real responses
                  </p>
                </div>
              </header>
              <ArchitectureDiagram snapshot={snapshot} />
            </section>
            <Gauges snapshot={snapshot} />
            </div>
            <RunbookTracker
              runbook={snapshot.runbook}
              generatedAt={snapshot.generatedAt}
              threads={snapshot.sre.threads}
              sreLink={snapshot.lab.links.sre}
              onResetClocks={async () => {
                try {
                  await api.resetClocks();
                  await load();
                  setToast({ text: 'Runbook clocks reset - earlier drills are ignored' });
                } catch (err) {
                  setToast({ text: (err as Error).message, error: true });
                }
              }}
            />
          </div>

          <h2 className="section-title">Client views</h2>
          <ClientViews internet={snapshot.clients.internet} internal={snapshot.clients.internal} />

          <h2 className="section-title">
            Scenarios <span className="muted small">inject · verify · reset - the SRE Agents do the failover</span>
          </h2>
          <Scenarios
            scenarios={scenarios}
            busy={busy}
            actions={snapshot?.actions}
            onStarted={(text, isError) => {
              setToast({ text, error: isError });
              void load();
            }}
          />

          <div className="story">
            <section className="card">
              <header className="card-head">
                <h2>Failover timeline</h2>
                <span className="muted small">activity log · alerts · Chaos · agent</span>
              </header>
              <Timeline events={snapshot.timeline} />
            </section>
            <div className="story-side">
              <section className="card">
                <header className="card-head">
                  <h2>SRE Agent threads</h2>
                  <a className="small" href={snapshot.lab.links.sre} target="_blank" rel="noreferrer">
                    sre.azure.com ↗
                  </a>
                </header>
                <SreThreads threads={snapshot.sre.threads} reachable={snapshot.sre.reachable} error={snapshot.sre.error} link={snapshot.lab.links.sre} />
              </section>
              <section className="card">
                <header className="card-head">
                  <h2>Controller actions</h2>
                  {busy ? <span className="pill warn">running</span> : null}
                </header>
                <ActionLog actions={snapshot.actions} />
              </section>
            </div>
          </div>
          <footer className="foot muted small">
            {snapshot.lab.prefix} · snapshot {new Date(snapshot.generatedAt).toLocaleTimeString()} · read-only APIM SKU · access restricted by Microsoft Entra ID
          </footer>
        </main>
      )}

      {toast ? <div className={cx('toast', toast.error && 'error')}>{toast.text}</div> : null}
    </div>
  );
}
