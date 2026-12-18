/**
 * Scenario cards: regional failover drills (S01-S05, DR agent), in-region incidents
 * (S06-S10, ops agent, no failover) and the manual failover / failback fallback.
 *
 * Each action goes through a confirm dialog and runs server-side under a single
 * mutex; progress shows up in the action log and on the timeline.
 */
import { useState } from 'react';
import { api, type ManualKind, type ScenarioVerb } from '../api';
import type { ActionRecord, InRegionStatus, ScenarioInfo } from '../types';
import { cx } from '../util';
import { ConfirmDialog } from './ConfirmDialog';
import { InRegionMonitor, ScenarioSignals, SecretVersions, useInRegionStatus, ZonePosture } from './InRegionMonitor';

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
  s06: {
    inject: [
      'Sets APP_VERSION=1.4.0 and FAULT_ERROR_RATE=0.4 on the primary orders-api (one update, new revision) and waits for the rollout.',
      'Starts consumer load on the on-prem VM (systemd unit lab-load, 30 min) through VM run-command.',
      '/healthz is unaffected: Front Door and the probes stay green, nothing fails over.',
    ],
    verify: ['Shows the env and latest revision, the lab-load status, gateway health (10 min), the app-lab-orders-5xx-eus2 alert and confirms no dr-lab-* alert / no failover.'],
    reset: [
      'Removes every FAULT_* variable and rolls APP_VERSION back in the same update (new revision), then stops lab-load.',
      'The rollback version is read from Azure, not from controller memory: newest clean revision of the primary app, else the DR app version, else 1.0.0.',
    ],
  },
  s07: {
    inject: ['Sets FAULT_LATENCY_MS=2000 on the primary orders-api (new revision) and waits for the rollout.', 'Starts consumer load on the on-prem VM (lab-load, 30 min).'],
    verify: ['Shows the env, the lab-load status, gateway p95 (10 min), the app-lab-orders-latency-eus2 alert and confirms no dr-lab-* alert / no failover.'],
    reset: ['Removes every FAULT_* variable (new revision; APP_VERSION untouched) and stops lab-load.'],
  },
  s08: {
    inject: [
      'PUTs an operation policy on orders-api/getOrder in the primary APIM: rate-limit-by-key 5 calls / 60 s per client IP.',
      'If an operation policy already exists it is replaced (the lab baseline has none) - the action log warns when that happens.',
      'Starts consumer load on the on-prem VM (lab-load, 30 min).',
    ],
    verify: ['Checks the rate-limit policy, the lab-load status, gateway 429 count (10 min), the app-lab-orders-throttled-eus2 alert and confirms no dr-lab-* alert / no failover.'],
    reset: ['Deletes any getOrder operation policy (baseline = none, so nothing is saved or restored), re-reads to confirm it is gone and stops lab-load.'],
  },
  s09: {
    inject: ['Changes nothing. Writes the review prompt to the action log - paste it into sre-ops-eus2.'],
    verify: ['Read-only: zone table for App Gateway, its public IP, the Container Apps environment, APIM (SKU + zones) and the probe VM in both regions.'],
    reset: ['Nothing to reset.'],
  },
  s10: {
    inject: [
      'Writes a NEW version of the orders-client secret in Key Vault through the data-plane REST API (managed identity, Key Vault Secrets Officer on that one secret), tagged lab-scenario=s10.',
      'BadRotation: a random wrong value, same expiry as the good version - the client-app probe gets AADSTS7000215 at the token stage.',
      'Expiring: the same (valid) value with exp = now + 5 days - auth keeps working, app-lab-client-secret-expiring fires.',
      'No Terraform, no Microsoft Graph: the app registration itself is not touched. CredentialRevoked is CLI-only.',
    ],
    verify: ['Shows the Key Vault versions (newest first, injected flag), the latest client-app probe rows, the app-lab-client-* alerts and confirms the managed-identity probes are green, no dr-lab-* alert fired and DNS is still primary.'],
    reset: [
      'If the newest version is tagged lab-scenario=s10: reads the newest enabled untagged version and writes it back as a new version (same value, contentType and expiry, no tags).',
      'Nothing to roll back otherwise. After a CLI CredentialRevoked run use scenarios\\s10-app-identity-failure\\reset.ps1 (needs Terraform).',
    ],
  },
};

function ScenarioCard({
  s,
  busy,
  ask,
  monitor,
}: {
  s: ScenarioInfo;
  busy: boolean;
  ask: (s: ScenarioInfo, verb: ScenarioVerb, mode?: string) => void;
  monitor?: InRegionStatus;
}) {
  const [copied, setCopied] = useState(false);
  const [mode, setMode] = useState(s.modes?.[0]?.id);
  const modeInfo = s.modes?.find((m) => m.id === mode);
  const copy = () => {
    if (!s.prompt) return;
    void navigator.clipboard?.writeText(s.prompt).then(() => {
      setCopied(true);
      setTimeout(() => setCopied(false), 1500);
    });
  };
  return (
    <article className={cx('scenario', `sev-${s.severity}`, s.group === 'in-region' && 'in-region')}>
      <header>
        <span className="scenario-id">{s.id.toUpperCase()}</span>
        <span className={cx('sev', `sev-${s.severity}`)}>{s.severity}</span>
      </header>
      <h3>{s.title.replace(/^S\d+ · /, '')}</h3>
      <p className="scenario-summary">{s.summary}</p>
      <p className="muted small">{s.story}</p>
      {s.group === 'in-region' ? (
        <dl className="scenario-facts small">
          <dt>Owner</dt>
          <dd className="mono">{s.owner}</dd>
          {s.alert ? (
            <>
              <dt>Alert</dt>
              <dd className="mono">{s.alert}</dd>
            </>
          ) : null}
          <dt>Agent</dt>
          <dd>{s.agentAction}</dd>
          <dt>DR agent</dt>
          <dd>{s.drStance}</dd>
        </dl>
      ) : null}
      {s.group === 'in-region' ? <ScenarioSignals id={s.id} status={monitor} /> : null}
      {s.id === 's09' ? <ZonePosture /> : null}
      {s.id === 's10' ? <SecretVersions status={monitor} /> : null}
      <p className="expected small">
        <strong>Expect:</strong> {s.expected}
      </p>
      {s.prompt ? (
        <div className="scenario-prompt small">
          <p>{s.prompt}</p>
          <button className="btn ghost" onClick={copy}>
            {copied ? 'Copied' : 'Copy prompt'}
          </button>
        </div>
      ) : null}
      {s.modes?.length ? (
        <div className="scenario-mode small">
          <label>
            Inject mode{' '}
            <select value={mode} disabled={busy} onChange={(e) => setMode(e.target.value)}>
              {s.modes.map((m) => (
                <option key={m.id} value={m.id}>
                  {m.label}
                </option>
              ))}
            </select>
          </label>
          {modeInfo ? <span className="muted">{modeInfo.description}</span> : null}
          {s.cliOnly ? <span className="muted">{s.cliOnly}</span> : null}
        </div>
      ) : null}
      <div className="scenario-actions">
        <button className={cx('btn', !s.noFault && 'danger')} disabled={busy} onClick={() => ask(s, 'inject', mode)}>
          {s.noFault ? 'Show prompt' : 'Inject'}
        </button>
        <button className="btn" disabled={busy} onClick={() => ask(s, 'verify')}>
          Verify
        </button>
        <button className="btn ghost" disabled={busy} onClick={() => ask(s, 'reset')}>
          Reset
        </button>
      </div>
    </article>
  );
}

interface Pending {
  title: string;
  body: string;
  details?: string[];
  label: string;
  destructive: boolean;
  requirePhrase?: string;
  run: () => Promise<unknown>;
}

export function Scenarios({
  scenarios,
  busy,
  actions = [],
  onStarted,
}: {
  scenarios: ScenarioInfo[];
  busy: boolean;
  actions?: ActionRecord[];
  onStarted: (message: string, error?: boolean) => void;
}) {
  const [pending, setPending] = useState<Pending | null>(null);
  const [running, setRunning] = useState(false);
  const inRegionIds = scenarios.some((s) => s.group === 'in-region');
  const mon = useInRegionStatus(inRegionIds);

  const confirm = async () => {
    if (!pending) return;
    setRunning(true);
    try {
      await pending.run();
      onStarted(`${pending.label} started - follow it in the action log`);
      if (inRegionIds) window.setTimeout(mon.refresh, 15_000);
    } catch (err) {
      onStarted((err as Error).message, true);
    } finally {
      setRunning(false);
      setPending(null);
    }
  };

  const ask = (s: ScenarioInfo, verb: ScenarioVerb, mode?: string) => {
    const injectMode = verb === 'inject' && s.modes?.length ? mode ?? s.modes[0]?.id : undefined;
    setPending({
      title: `${verb === 'inject' ? (s.noFault ? 'Show the prompt for' : 'Inject') : verb === 'verify' ? 'Verify' : 'Reset'} ${s.title}${injectMode ? ` (mode ${injectMode})` : ''}?`,
      body: verb === 'inject' ? s.summary : verb === 'verify' ? `Checks the expected outcome: ${s.expected}` : 'Removes what this scenario injected.',
      details: WHAT[s.id]?.[verb],
      label: `${s.id.toUpperCase()} ${verb}${injectMode ? ` ${injectMode}` : ''}`,
      destructive: verb === 'inject' && !s.noFault,
      run: () => api.scenario(s.id, verb, injectMode),
    });
  };

  const askManual = (kind: ManualKind) =>
    setPending({
      title: kind === 'failover' ? 'Manual failover to Central US?' : 'Manual failback to East US 2?',
      body:
        'MANUAL FALLBACK. In this lab the Azure SRE Agents are the primary actors and run this runbook with human approval. Use this only if the agents are unavailable.',
      details:
        kind === 'failover'
          ? [
              'Validates the current DNS record, DR APIM and orders-api state, and APP_VERSION / image parity with primary (S04) - drift blocks here',
              'DR orders-api minReplicas 0 → 1 and waits for a ready replica on the serving revision',
              'Authenticated smoke test pinned to the DR APIM IP from the on-prem VM: /health, /health/deep, /orders-api/orders, regions and version',
              'Only then: api.contoso.internal → DR APIM IP (conditional update, aborts if someone else changed it)',
              'Verifies on-prem clients over normal DNS: resolves to DR, 3 consecutive authenticated 200s from Central US',
              'Front Door moves internet on its own probes (no origin change); APIM SKU is NOT changed',
            ]
          : ['Refuses while faults are still active', 'api.contoso.internal → primary APIM IP', 'Front Door returns internet automatically (re-enables agw-eus2 only if manually pinned)', 'DR orders-api minReplicas → 0'],
      label: `Manual ${kind}`,
      destructive: true,
      run: () => api.manual(kind),
    });

  // Offer drift acceptance only from the latest failover that was blocked on it.
  const lastFailover = actions.find((a) => a.action === 'manual:failover');
  const drift = lastFailover?.outcome === 'BLOCKED' && lastFailover.facts?.drift && lastFailover.facts.drift.status !== 'match' ? lastFailover.facts.drift : undefined;
  const askAcceptDrift = () => {
    if (!drift) return;
    setPending({
      title: drift.status === 'drift' ? 'Fail over with the observed configuration drift?' : 'Fail over without confirmed primary configuration?',
      body:
        drift.status === 'drift'
          ? 'Central US runs a different application version or image than East US 2, so clients would see different behaviour after cutover. Prefer cancelling and aligning DR first (S04 reset). Acceptance covers only these exact values; health and authentication checks still run.'
          : 'The primary configuration could not be confirmed, so parity cannot be proven. Acceptance covers only these exact values; health and authentication checks still run.',
      details: [`DR: ${drift.drVersion} · ${drift.drImage}`, `Primary: ${drift.primaryVersion} · ${drift.primaryImage} (${drift.primarySource})`, ...drift.details],
      label: 'Manual failover (drift accepted)',
      destructive: true,
      requirePhrase: drift.phrase,
      run: () =>
        api.manual('failover', {
          phrase: drift.phrase,
          drVersion: drift.drVersion,
          drImage: drift.drImage,
          primaryVersion: drift.primaryVersion,
          primaryImage: drift.primaryImage,
        }),
    });
  };

  const failover = scenarios.filter((s) => s.group !== 'in-region');
  const inRegion = scenarios.filter((s) => s.group === 'in-region');

  return (
    <>
      <h3 className="scenario-group">
        Regional failover drills <span className="muted small">DR agent sre-dr-cus · East US 2 → Central US</span>
      </h3>
      <div className="scenarios">
        {failover.map((s) => (
          <ScenarioCard key={s.id} s={s} busy={busy} ask={ask} />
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
          <p className="muted small">DNS swap and DR replicas; Front Door follows its health probes. APIM SKU promotion is never done from this console.</p>
          <div className="scenario-actions">
            <button className="btn warn" disabled={busy} onClick={() => askManual('failover')}>
              Fail over
            </button>
            <button className="btn warn" disabled={busy} onClick={() => askManual('failback')}>
              Fail back
            </button>
          </div>
          {drift ? (
            <div className="drift-gate small">
              <strong>Last failover blocked: {drift.status === 'drift' ? 'configuration drift' : 'primary configuration unknown'}</strong>
              <span className="mono">
                DR {drift.drVersion} vs primary {drift.primaryVersion}
              </span>
              <button className="btn ghost" disabled={busy} onClick={askAcceptDrift}>
                Accept drift…
              </button>
            </div>
          ) : null}
        </article>
      </div>
      {inRegion.length ? (
        <>
          <h3 className="scenario-group">
            In-region incidents — ops agent, no failover{' '}
            <span className="muted small">sre-ops-eus2 fixes East US 2 in place · sre-dr-cus stays out</span>
          </h3>
          <InRegionMonitor status={mon.status} error={mon.error} refresh={mon.refresh} />
          <div className="scenarios">
            {inRegion.map((s) => (
              <ScenarioCard key={s.id} s={s} busy={busy} ask={ask} monitor={mon.status} />
            ))}
          </div>
        </>
      ) : null}
      <ConfirmDialog
        open={Boolean(pending)}
        title={pending?.title ?? ''}
        body={pending?.body ?? ''}
        details={pending?.details}
        confirmLabel={pending?.destructive ? 'Yes, run it' : 'Run'}
        destructive={pending?.destructive}
        busy={running}
        requirePhrase={pending?.requirePhrase}
        onConfirm={confirm}
        onCancel={() => setPending(null)}
      />
    </>
  );
}
