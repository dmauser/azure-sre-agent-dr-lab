/**
 * Live architecture diagram - the centrepiece of the console.
 *
 * Everything here is derived from the snapshot: node colours come from real
 * health (faults, probes, replicas, alerts), the internal path follows the
 * private DNS A record and the internet path follows the Front Door origin
 * states plus the region that actually answered the controller's probe.
 * Nodes named in runbook.focus pulse so the audience can see which part of
 * the architecture the current runbook step is touching.
 */
import type { ReactNode } from 'react';
import type { Region, Snapshot } from '../types';
import { cx, isOk } from '../util';

type Health = 'ok' | 'warn' | 'bad' | 'idle' | 'info';
type EdgeState = 'active' | 'standby' | 'off' | 'broken';
type Flow = 'internal' | 'internet' | 'control' | 'telemetry';

interface NodeDef {
  id: string;
  x: number;
  y: number;
  w?: number;
  icon: string;
  label: string;
  sub: string;
  health: Health;
  badge?: string;
}

interface EdgeDef {
  id: string;
  d: string;
  flow: Flow;
  state: EdgeState;
  label?: string;
  labelAt?: [number, number];
}

const W = 178;
const H = 62;
const REGION_Y: Record<Region, number> = { primary: 20, dr: 340 };
const REGION_X = 452;
const REGION_W = 776;
const GUTTER_INET = 410;
const GUTTER_INT = 432;
const AGENT_X = 1152;

function nodeBox(n: { x: number; y: number; w?: number }) {
  const w = n.w ?? W;
  return { left: n.x - w / 2, right: n.x + w / 2, top: n.y - H / 2, bottom: n.y + H / 2 };
}

/** Horizontal-ish S curve from the right edge of a to the left edge of b. */
function link(a: { x: number; y: number; w?: number }, b: { x: number; y: number; w?: number }): string {
  const x1 = nodeBox(a).right;
  const x2 = nodeBox(b).left;
  const dx = Math.max(40, (x2 - x1) / 2);
  return `M${x1},${a.y} C${x1 + dx},${a.y} ${x2 - dx},${b.y} ${x2},${b.y}`;
}

function shortHost(host: string): string {
  return host.length > 26 ? `${host.slice(0, 24)}…` : host;
}

export function ArchitectureDiagram({ snapshot }: { snapshot: Snapshot }) {
  const { dns, afd, apps, apim, faults, clients, runbook, alerts, sre, lab } = snapshot;
  const focus = new Set(runbook.focus);
  const internet = clients.internet;
  const internal = clients.internal;
  const internetOk = isOk(internet.last?.status);
  const internalOk = isOk(internal.last?.status);
  const chaosActive = Boolean(snapshot.chaos?.active);
  const activeAlerts = alerts.filter((a) => !a.resolvedAt && a.state !== 'Resolved');
  const awaiting = sre.threads.filter((t) => t.awaitingApproval).length;

  const origin = (r: Region) => afd.origins.find((o) => o.region === r);
  const originEnabled = (r: Region) => origin(r)?.enabledState === 'Enabled';

  // ---------------------------------------------------------------- node health
  const primaryApimBroken = faults.chaosRule || chaosActive;
  const drApp = apps.dr;
  const drWarm = (drApp?.minReplicas ?? 0) > 0;

  const regionNodes = (r: Region): NodeDef[] => {
    const oy = REGION_Y[r];
    const primary = r === 'primary';
    const app = primary ? apps.primary : apps.dr;
    const gw = primary ? faults.frontDoorDeny : false;
    const im = primary ? apim.primary : apim.dr;
    const enabled = originEnabled(r);
    const apimServing = dns.target === r || (enabled && internet.path === r);
    let apimHealth: Health = primary && primaryApimBroken ? 'bad' : apimServing ? 'ok' : 'idle';
    if (!primary && dns.target === 'dr' && !internalOk) apimHealth = 'bad';
    const appHealth: Health = !app
      ? 'warn'
      : app.runningStatus && app.runningStatus !== 'Running'
        ? 'bad'
        : !primary && app.minReplicas === 0
          ? 'idle'
          : app.runningReplicas > 0
            ? 'ok'
            : 'warn';
    const threads = sre.threads.length;
    return [
      {
        id: `agw-${r}`,
        x: 580,
        y: oy + 80,
        icon: 'GW',
        label: 'Application Gateway',
        sub: `${origin(r)?.name ?? (primary ? 'agw-eus2' : 'agw-cus')} · ${enabled ? 'enabled' : 'disabled'}`,
        health: gw ? 'bad' : !enabled ? 'idle' : internet.path === r ? 'ok' : 'info',
        badge: gw ? 'AFD blocked' : undefined,
      },
      {
        id: `apim-${r}`,
        x: 790,
        y: oy + 170,
        icon: 'APIM',
        label: primary ? 'APIM (internal)' : 'APIM DR (internal)',
        sub: `${im ? `${im.sku} ×${im.capacity} · ` : ''}${primary ? lab.primaryIp : lab.drIp}`,
        health: apimHealth,
        badge: primary && primaryApimBroken ? (chaosActive ? 'Chaos fault' : 'NSG deny') : undefined,
      },
      {
        id: `app-${r}`,
        x: 992,
        y: oy + 170,
        icon: 'API',
        label: 'orders-api',
        sub: app ? `min ${app.minReplicas} · ${app.runningReplicas} up · v${app.appVersion || '?'}` : 'unknown',
        health: appHealth,
        badge: !primary ? (drWarm ? 'Active' : 'Warm standby') : undefined,
      },
      {
        id: primary ? 'agent-ops' : 'agent-dr',
        x: AGENT_X,
        y: oy + 80,
        w: 132,
        icon: 'SRE',
        label: primary ? 'sre-ops-eus2' : 'sre-dr-cus',
        sub: primary ? 'Ops agent' : awaiting ? `${awaiting} awaiting you` : `${threads} thread${threads === 1 ? '' : 's'}`,
        health: !primary && awaiting ? 'warn' : 'info',
        badge: !primary && awaiting ? 'Approval' : undefined,
      },
    ];
  };

  const nodes: NodeDef[] = [
    {
      id: 'internet',
      x: 95,
      y: 150,
      icon: 'WWW',
      label: 'Internet client',
      sub: internet.last ? `${internet.last.status || 'ERR'} · ${internet.last.latencyMs} ms` : 'no data',
      health: !internet.last ? 'idle' : internetOk ? 'ok' : 'bad',
    },
    {
      id: 'onprem',
      x: 95,
      y: 480,
      icon: 'VM',
      label: 'On-prem client',
      sub: internal.last ? `${internal.last.status || 'ERR'} · ${internal.last.latencyMs} ms` : 'vm-drlab-onprem',
      health: faults.peeringsBlocked ? 'bad' : !internal.last ? 'idle' : internalOk ? 'ok' : 'bad',
      badge: faults.peeringsBlocked ? 'Peering cut' : undefined,
    },
    {
      id: 'afd',
      x: 300,
      y: 150,
      icon: 'AFD',
      label: 'Azure Front Door',
      sub: shortHost(lab.afdHostname || 'og-apim'),
      health: internetOk ? 'ok' : internet.last ? 'bad' : 'idle',
    },
    {
      id: 'dns',
      x: 300,
      y: 480,
      icon: 'DNS',
      label: 'Private DNS',
      sub: `api → ${dns.ip || '?'}`,
      health: dns.target === 'unknown' ? 'warn' : dns.target === 'dr' ? 'info' : 'ok',
      badge: dns.target === 'dr' ? 'DR' : dns.target === 'primary' ? 'PRIMARY' : undefined,
    },
    {
      id: 'monitor',
      x: 300,
      y: 315,
      icon: 'MON',
      label: 'Azure Monitor',
      sub: activeAlerts.length ? `${activeAlerts.length} alert${activeAlerts.length === 1 ? '' : 's'} firing` : 'alerts · ApiProbe_CL',
      health: activeAlerts.length ? 'warn' : 'ok',
    },
    ...regionNodes('primary'),
    ...regionNodes('dr'),
  ];
  const byId = Object.fromEntries(nodes.map((n) => [n.id, n]));

  // ---------------------------------------------------------------- edges
  const edges: EdgeDef[] = [];
  const internetState = (r: Region): EdgeState => {
    if (!originEnabled(r)) return 'off';
    if (internet.path === 'down' || (r === 'primary' && faults.frontDoorDeny)) return 'broken';
    return internet.path === r ? 'active' : 'standby';
  };
  edges.push({
    id: 'inet-afd',
    d: link(byId.internet, byId.afd),
    flow: 'internet',
    state: !internet.last ? 'standby' : internetOk ? 'active' : 'broken',
  });
  // The two paths run down separate gutters between the global column and the regions
  // (internet at x=GUTTER_INET, internal at x=GUTTER_INT) so they never cross a node.
  const afdRight = nodeBox(byId.afd).right;
  const agwDrLeft = nodeBox(byId['agw-dr']).left;
  for (const r of ['primary', 'dr'] as Region[]) {
    const s = internetState(r);
    edges.push({
      id: `afd-agw-${r}`,
      d:
        r === 'primary'
          ? link(byId.afd, byId['agw-primary'])
          : `M${afdRight},${byId.afd.y} C${GUTTER_INET},${byId.afd.y} ${GUTTER_INET},${byId.afd.y} ${GUTTER_INET},${byId.afd.y + 35} L${GUTTER_INET},${byId['agw-dr'].y - 35} C${GUTTER_INET},${byId['agw-dr'].y} ${GUTTER_INET},${byId['agw-dr'].y} ${agwDrLeft},${byId['agw-dr'].y}`,
      flow: 'internet',
      state: s,
    });
    edges.push({ id: `agw-apim-${r}`, d: link(byId[`agw-${r}`], byId[`apim-${r}`]), flow: 'internet', state: s });
  }

  const internalState = (r: Region): EdgeState => {
    if (dns.target !== r) return 'off';
    if (!internal.last) return 'standby';
    return internalOk ? 'active' : 'broken';
  };
  edges.push({
    id: 'onprem-dns',
    d: link(byId.onprem, byId.dns),
    flow: 'internal',
    state: faults.peeringsBlocked ? 'broken' : !internal.last ? 'standby' : internalOk ? 'active' : 'broken',
  });
  const dnsRight = nodeBox(byId.dns).right;
  const apimPrimaryLeft = nodeBox(byId['apim-primary']).left;
  for (const r of ['primary', 'dr'] as Region[]) {
    edges.push({
      id: `dns-apim-${r}`,
      d:
        r === 'dr'
          ? link(byId.dns, byId['apim-dr'])
          : `M${dnsRight},${byId.dns.y} C${GUTTER_INT},${byId.dns.y} ${GUTTER_INT},${byId.dns.y} ${GUTTER_INT},${byId.dns.y - 40} L${GUTTER_INT},${byId['apim-primary'].y + 60} C${GUTTER_INT},${byId['apim-primary'].y} ${GUTTER_INT + 60},${byId['apim-primary'].y} ${apimPrimaryLeft},${byId['apim-primary'].y}`,
      flow: 'internal',
      state: internalState(r),
      label: r === 'primary' ? lab.primaryIp : lab.drIp,
      labelAt: r === 'primary' ? [GUTTER_INT, 372] : [610, 503],
    });
  }
  for (const r of ['primary', 'dr'] as Region[]) {
    const viaInternal = internalState(r);
    const viaInternet = internetState(r);
    const state: EdgeState =
      viaInternal === 'active' || viaInternet === 'active'
        ? 'active'
        : viaInternal === 'broken' || viaInternet === 'broken'
          ? 'broken'
          : viaInternal === 'standby' || viaInternet === 'standby'
            ? 'standby'
            : 'off';
    edges.push({
      id: `apim-app-${r}`,
      d: link(byId[`apim-${r}`], byId[`app-${r}`]),
      flow: viaInternal === 'active' ? 'internal' : 'internet',
      state,
    });
  }
  // Telemetry: the on-prem probe writes ApiProbe_CL; Azure Monitor alerts wake the agents.
  edges.push({
    id: 'probe-monitor',
    d: `M${byId.onprem.x},${nodeBox(byId.onprem).top} C${byId.onprem.x},380 160,${byId.monitor.y} ${nodeBox(byId.monitor).left},${byId.monitor.y}`,
    flow: 'telemetry',
    state: internal.last ? 'active' : 'standby',
  });
  const bus = 320;
  edges.push({
    id: 'monitor-agents',
    d: `M${nodeBox(byId.monitor).right},${byId.monitor.y} C${GUTTER_INET},${byId.monitor.y} ${GUTTER_INET},${bus} ${GUTTER_INT + 40},${bus} L${AGENT_X},${bus}`,
    flow: 'control',
    state: activeAlerts.length ? 'active' : 'standby',
  });
  edges.push({ id: 'bus-ops', d: `M${AGENT_X},${bus} L${AGENT_X},${nodeBox(byId['agent-ops']).bottom}`, flow: 'control', state: activeAlerts.length ? 'active' : 'standby' });
  edges.push({ id: 'bus-dr', d: `M${AGENT_X},${bus} L${AGENT_X},${nodeBox(byId['agent-dr']).top}`, flow: 'control', state: activeAlerts.length ? 'active' : 'standby' });

  const regionStatus = (r: Region): { text: string; tone: Health } => {
    const servesInternal = dns.target === r;
    const servesInternet = internet.path === r || (originEnabled(r) && !originEnabled(r === 'primary' ? 'dr' : 'primary'));
    if (r === 'primary' && (primaryApimBroken || faults.frontDoorDeny || faults.serviceHealthActive)) {
      return { text: faults.serviceHealthActive && !primaryApimBroken ? 'Service Health advisory' : 'Impaired', tone: 'bad' };
    }
    if (servesInternal && servesInternet) return { text: 'Serving internal + internet', tone: 'ok' };
    if (servesInternal) return { text: 'Serving internal', tone: 'ok' };
    if (servesInternet) return { text: 'Serving internet', tone: 'ok' };
    return r === 'dr' ? { text: drWarm ? 'Warm - ready' : 'Warm standby', tone: 'idle' } : { text: 'Not serving', tone: 'warn' };
  };

  const regionFoot = (r: Region): string => {
    const o = origin(r);
    const im = r === 'primary' ? apim.primary : apim.dr;
    const role = r === 'primary' ? 'Production' : 'Warm standby: orders-api min 0, scaled to 1 on failover';
    return `${role} · ${im?.name ?? 'APIM'} · Front Door origin ${o?.name ?? '?'} (priority ${o?.priority ?? '?'})`;
  };

  return (
    <div className="diagram-wrap">
      <svg className="diagram" viewBox="0 0 1240 640" role="img" aria-label="Live architecture of the regional failover lab">
        <defs>
          <filter id="glow" x="-50%" y="-50%" width="200%" height="200%">
            <feGaussianBlur stdDeviation="4" result="b" />
            <feMerge>
              <feMergeNode in="b" />
              <feMergeNode in="SourceGraphic" />
            </feMerge>
          </filter>
          <linearGradient id="region-primary" x1="0" y1="0" x2="1" y2="1">
            <stop offset="0" stopColor="var(--region-primary)" stopOpacity="0.16" />
            <stop offset="1" stopColor="var(--region-primary)" stopOpacity="0.03" />
          </linearGradient>
          <linearGradient id="region-dr" x1="0" y1="0" x2="1" y2="1">
            <stop offset="0" stopColor="var(--region-dr)" stopOpacity="0.16" />
            <stop offset="1" stopColor="var(--region-dr)" stopOpacity="0.03" />
          </linearGradient>
        </defs>

        {(['primary', 'dr'] as Region[]).map((r) => {
          const st = regionStatus(r);
          const y = REGION_Y[r];
          return (
            <g key={r} className={cx('region', `region-${r}`)}>
              <rect x={REGION_X} y={y} width={REGION_W} height={280} rx={18} fill={`url(#region-${r})`} />
              <text x={REGION_X + 20} y={y + 26} className="region-title">
                {r === 'primary' ? 'EAST US 2 · PRODUCTION' : 'CENTRAL US · DISASTER RECOVERY'}
              </text>
              <text x={REGION_X + 20} y={y + 266} className="region-foot">
                {regionFoot(r)}
              </text>
              <g transform={`translate(${REGION_X + REGION_W - 14}, ${y + 12})`}>
                <RegionPill text={st.text} tone={st.tone} />
              </g>
            </g>
          );
        })}

        <text x={30} y={40} className="zone-title">CLIENTS</text>
        <text x={226} y={40} className="zone-title">GLOBAL</text>

        {edges.map((e) => (
          <Edge key={e.id} edge={e} />
        ))}
        {edges
          .filter((e) => e.label && e.labelAt)
          .map((e) => (
            <EdgeLabel key={`${e.id}-l`} x={e.labelAt![0]} y={e.labelAt![1]} text={e.label!} state={e.state} />
          ))}

        {nodes.map((n) => (
          <Node key={n.id} node={n} focused={focus.has(n.id) || (n.id.startsWith('agent') && focus.has('agent'))} />
        ))}
      </svg>
      <div className="diagram-legend">
        <LegendItem cls="flow-internal">Internal path (DNS)</LegendItem>
        <LegendItem cls="flow-internet">Internet path (Front Door)</LegendItem>
        <LegendItem cls="flow-control">Alerts → SRE Agents</LegendItem>
        <LegendItem cls="state-broken">Failing</LegendItem>
        <LegendItem cls="state-standby">Standby / not carrying traffic</LegendItem>
        {focus.size ? <span className="legend-focus">Pulsing node = current runbook step</span> : null}
      </div>
    </div>
  );
}

function Node({ node, focused }: { node: NodeDef; focused: boolean }) {
  const w = node.w ?? W;
  const x = node.x - w / 2;
  const y = node.y - H / 2;
  const maxSub = Math.floor((w - 54) / 5.9);
  return (
    <g className={cx('node', `health-${node.health}`, focused && 'focused')}>
      {focused ? <rect className="focus-ring" x={x - 6} y={y - 6} width={w + 12} height={H + 12} rx={16} /> : null}
      <rect className="node-box" x={x} y={y} width={w} height={H} rx={12} />
      <rect className="node-accent" x={x} y={y + 10} width={4} height={H - 20} rx={2} />
      <g transform={`translate(${x + 26}, ${node.y})`}>
        <circle className="node-icon-bg" r={15} />
        <text className="node-icon" textAnchor="middle" dy="0.35em">
          {node.icon}
        </text>
      </g>
      <text x={x + 48} y={node.y - 5} className="node-label">
        {node.label}
      </text>
      <text x={x + 48} y={node.y + 13} className="node-sub">
        {node.sub.length > maxSub ? `${node.sub.slice(0, maxSub - 1)}…` : node.sub}
        <title>{node.sub}</title>
      </text>
      <circle className="node-dot" cx={x + w - 10} cy={y + 10} r={4} />
      {node.badge ? (
        <g transform={`translate(${x + w / 2}, ${y - 2})`}>
          <rect className="node-badge" x={-node.badge.length * 3.4 - 8} y={-9} width={node.badge.length * 6.8 + 16} height={18} rx={9} />
          <text className="node-badge-text" textAnchor="middle" dy="0.35em">
            {node.badge}
          </text>
        </g>
      ) : null}
    </g>
  );
}

function Edge({ edge }: { edge: EdgeDef }) {
  const animated = edge.state === 'active';
  const pathId = `edge-${edge.id}`;
  return (
    <g className={cx('edge', `flow-${edge.flow}`, `state-${edge.state}`)}>
      <path id={pathId} d={edge.d} className="edge-base" />
      {edge.state !== 'off' ? <path d={edge.d} className="edge-flow" /> : null}
      {animated && edge.flow !== 'telemetry'
        ? [0, 1, 2].map((i) => (
            <circle key={i} r={3.6} className="packet" filter="url(#glow)">
              <animateMotion dur="2.4s" begin={`${i * 0.8}s`} repeatCount="indefinite" rotate="auto">
                <mpath href={`#${pathId}`} />
              </animateMotion>
            </circle>
          ))
        : null}
    </g>
  );
}

function EdgeLabel({ x, y, text, state }: { x: number; y: number; text: string; state: EdgeState }) {
  const w = text.length * 6.6 + 16;
  return (
    <g className={cx('edge-label', `state-${state}`)} transform={`translate(${x}, ${y})`}>
      <rect x={-w / 2} y={-10} width={w} height={20} rx={10} />
      <text textAnchor="middle" dy="0.35em">
        {text}
      </text>
    </g>
  );
}

function RegionPill({ text, tone }: { text: string; tone: Health }) {
  const w = text.length * 6.6 + 28;
  return (
    <g className={cx('region-pill', `health-${tone}`)} transform={`translate(${-w}, 0)`}>
      <rect width={w} height={22} rx={11} />
      <circle cx={12} cy={11} r={4} />
      <text x={22} y={11} dy="0.35em">
        {text}
      </text>
    </g>
  );
}

function LegendItem({ cls, children }: { cls: string; children: ReactNode }) {
  return (
    <span className="legend-item">
      <svg width="34" height="10" aria-hidden>
        <g className={cx('edge', cls, cls.startsWith('flow') ? 'state-active' : cls)}>
          <path d="M2,5 L32,5" className="edge-flow" />
        </g>
      </svg>
      {children}
    </span>
  );
}
