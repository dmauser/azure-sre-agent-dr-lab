/** Status gauges: one tile per control point the runbook flips. */
import type { Snapshot } from '../types';
import { ago, cx } from '../util';

interface Tile {
  label: string;
  value: string;
  sub: string;
  tone: 'ok' | 'warn' | 'bad' | 'info' | 'idle';
}

export function Gauges({ snapshot }: { snapshot: Snapshot }) {
  const { dns, afd, apps, apim, chaos, alerts, faults } = snapshot;
  const active = alerts.filter((a) => !a.resolvedAt && a.state !== 'Resolved');
  const faultList = [
    faults.chaosRule && 'APIM NSG deny (Chaos)',
    faults.frontDoorDeny && 'AGW blocks Front Door',
    faults.peeringsBlocked && 'On-prem peering cut',
    faults.serviceHealthActive && 'Service Health event',
  ].filter(Boolean) as string[];

  const tiles: Tile[] = [
    {
      label: 'Private DNS target',
      value: dns.target === 'dr' ? 'DR' : dns.target === 'primary' ? 'PRIMARY' : 'UNKNOWN',
      sub: `api → ${dns.ip || '?'}${dns.ttl ? ` · TTL ${dns.ttl}s` : ''}${dns.lastChange ? ` · ${ago(dns.lastChange.at)}` : ''}`,
      tone: dns.target === 'primary' ? 'ok' : dns.target === 'dr' ? 'info' : 'warn',
    },
    {
      label: 'Front Door origins',
      value: afd.origins.map((o) => `${o.region === 'primary' ? 'EUS2' : 'CUS'} ${o.enabledState === 'Enabled' ? 'on' : 'off'}`).join(' · ') || '-',
      sub: afd.origins.map((o) => `${o.name} p${o.priority}`).join(', ') + (afd.lastChange ? ` · ${ago(afd.lastChange.at)}` : ''),
      tone: afd.origins.some((o) => o.enabledState !== 'Enabled') ? 'info' : 'ok',
    },
    {
      label: 'DR orders-api',
      value: apps.dr ? `min ${apps.dr.minReplicas} · ${apps.dr.runningReplicas} up` : '-',
      sub: apps.dr ? `${apps.dr.minReplicas > 0 ? 'failed over / warm' : 'warm standby'} · v${apps.dr.appVersion}` : 'unknown',
      tone: !apps.dr ? 'warn' : apps.primary && apps.dr.appVersion !== apps.primary.appVersion ? 'warn' : apps.dr.minReplicas > 0 ? 'info' : 'ok',
    },
    {
      label: 'Chaos Studio',
      value: chaos ? chaos.status : 'No runs',
      sub: chaos?.startedAt ? `started ${ago(chaos.startedAt)}${chaos.stoppedAt ? ` · stopped ${ago(chaos.stoppedAt)}` : ''}` : 'chaos-drlab-apim-eus2-outage',
      tone: chaos?.active ? 'bad' : 'ok',
    },
    {
      label: 'Azure Monitor alerts',
      value: active.length ? `${active.length} firing` : 'Quiet',
      sub: active.length ? active.map((a) => a.name.replace('dr-lab-', '')).join(', ') : `${alerts.length} dr-lab-* in window`,
      tone: active.length ? 'bad' : 'ok',
    },
    {
      label: 'DR APIM SKU (read-only)',
      value: apim.dr ? `${apim.dr.sku} ×${apim.dr.capacity}` : '-',
      sub: apim.dr ? `${apim.dr.name} · ${apim.dr.provisioningState}` : 'unknown',
      tone: apim.dr?.provisioningState && apim.dr.provisioningState !== 'Succeeded' ? 'warn' : 'idle',
    },
    {
      label: 'Injected faults',
      value: faultList.length ? `${faultList.length} active` : 'None',
      sub: faultList.length ? faultList.join(', ') : 'lab is clean',
      tone: faultList.length ? 'bad' : 'ok',
    },
  ];

  return (
    <div className="gauges">
      {tiles.map((t) => (
        <div key={t.label} className={cx('gauge', `tone-${t.tone}`)}>
          <div className="gauge-label">{t.label}</div>
          <div className="gauge-value">{t.value}</div>
          <div className="gauge-sub" title={t.sub}>
            {t.sub}
          </div>
        </div>
      ))}
    </div>
  );
}
