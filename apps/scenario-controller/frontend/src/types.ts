/** Shapes returned by GET /api/snapshot. Copy of backend/src/types.ts - keep the two in sync. */

export type Region = 'primary' | 'dr';
export type StepStatus = 'pending' | 'in_progress' | 'done' | 'failed' | 'skipped';
export type Phase = 'normal' | 'incident' | 'mitigated' | 'failback' | 'restored';

export interface Change {
  at: string;
  operation: string;
  status: string;
  actor: string;
  actorKind: 'agent' | 'user' | 'controller' | 'platform' | 'unknown';
  resource: string;
  resourceGroup: string;
  correlationId: string;
}

export interface OriginState {
  name: string;
  region: Region;
  enabledState: string;
  priority: number;
  host: string;
  health?: number | null;
}

export interface AppState {
  minReplicas: number;
  maxReplicas: number;
  runningReplicas: number;
  latestReadyRevision: string;
  provisioningState: string;
  runningStatus: string;
  appVersion: string;
}

export interface ApimState {
  name: string;
  sku: string;
  capacity: number;
  provisioningState: string;
}

export interface ChaosExecution {
  status: string;
  active: boolean;
  startedAt?: string;
  stoppedAt?: string;
}

export interface AlertItem {
  id: string;
  name: string;
  severity: string;
  condition: string;
  state: string;
  firedAt: string;
  resolvedAt?: string;
}

export interface Faults {
  chaosRule: boolean;
  frontDoorDeny: boolean;
  peeringsBlocked: boolean;
  serviceHealthActive: boolean;
}

export interface ProbeSample {
  at: string;
  status: number;
  apimRegion: string;
  backendRegion: string;
  latencyMs: number;
  appVersion?: string;
  resolved?: string;
  error?: string;
}

export interface SeriesPoint {
  t: string;
  total: number;
  ok: number;
  okPrimary: number;
  okDr: number;
  latency: number | null;
}

export interface ClientView {
  key: 'internet' | 'internal';
  title: string;
  source: string;
  last?: ProbeSample;
  asOf?: string;
  lagSeconds?: number;
  path: Region | 'down' | 'unknown';
  series: SeriesPoint[];
  note: string;
  extra?: ProbeSample;
}

export interface RunbookStep {
  key: string;
  title: string;
  status: StepStatus;
  at?: string;
  actor?: string;
  actorKind?: Change['actorKind'];
  detail: string;
  focus: string[];
}

export interface Runbook {
  phase: Phase;
  headline: string;
  impactStart?: string;
  mitigatedAt?: string;
  restoredAt?: string;
  rtoSeconds?: number;
  rtoRunning: boolean;
  rtoTargetMinutes: number;
  totalSeconds?: number;
  stabilityRemainingSeconds?: number;
  clocksResetAt?: string;
  clocksResetBy?: string;
  failover: RunbookStep[];
  failback: RunbookStep[];
  currentStep?: string;
  focus: string[];
}

export interface TimelineEvent {
  at: string;
  kind: 'change' | 'alert' | 'chaos' | 'controller' | 'probe' | 'agent';
  title: string;
  detail?: string;
  actor?: string;
  actorKind?: Change['actorKind'];
  severity: 'info' | 'ok' | 'warn' | 'error';
}

export interface SreThread {
  id: string;
  title: string;
  createdAt?: string;
  lastAt?: string;
  lastAuthor?: string;
  lastText?: string;
  priority?: string;
  investigationStatus?: string;
  incidentStatus?: string;
  awaitingApproval: boolean;
}

export interface Snapshot {
  generatedAt: string;
  lab: {
    prefix: string;
    primaryIp: string;
    drIp: string;
    apiHostname: string;
    afdHostname: string;
    links: { sre: string; workbook?: string; logs?: string; appInsights?: string; frontDoor?: string };
  };
  dns: { ip: string; target: Region | 'unknown'; ttl?: number; lastChange?: Change };
  afd: { origins: OriginState[]; lastChange?: Change };
  apps: { primary?: AppState; dr?: AppState; drLastChange?: Change };
  apim: { primary?: ApimState; dr?: ApimState };
  chaos?: ChaosExecution;
  faults: Faults;
  alerts: AlertItem[];
  clients: { internet: ClientView; internal: ClientView };
  runbook: Runbook;
  timeline: TimelineEvent[];
  sre: { threads: SreThread[]; reachable: boolean; error?: string };
  actions: ActionRecord[];
  errors: { source: string; message: string }[];
}

export type CheckStatus = 'pending' | 'running' | 'passed' | 'failed' | 'blocked' | 'unknown' | 'timed_out';
export type RecoveryOutcome = 'IN_PROGRESS' | 'BLOCKED' | 'CUTOVER_PENDING_VERIFICATION' | 'RECOVERED' | 'DEGRADED' | 'FAILED';

export interface ActionCheck {
  id: string;
  label: string;
  status: CheckStatus;
  detail?: string;
  at?: string;
}

export interface DriftValues {
  drVersion: string;
  drImage: string;
  primaryVersion: string;
  primaryImage: string;
}

export interface DriftObservation extends DriftValues {
  status: 'match' | 'drift' | 'unknown';
  primarySource: string;
  details: string[];
  phrase: string;
}

export interface ActionFacts {
  dnsChanged: boolean;
  drWarmed: boolean;
  cutoverAt?: string;
  drift?: DriftObservation;
  driftAcceptance?: { by: string; at: string; values: DriftValues };
  internet?: string;
  nextSteps?: string[];
}

export interface ActionRecord {
  id: string;
  action: string;
  mode?: string;
  user: string;
  startedAt: string;
  finishedAt?: string;
  ok?: boolean;
  outcome?: RecoveryOutcome;
  checks?: ActionCheck[];
  facts?: ActionFacts;
  log: { at: string; level: 'info' | 'ok' | 'warn' | 'error'; message: string }[];
}

export interface ScenarioInfo {
  id: string;
  title: string;
  summary: string;
  story: string;
  expected: string;
  severity: 'major' | 'medium' | 'minor';
  group: 'failover' | 'in-region';
  owner: string;
  alert?: string;
  agentAction?: string;
  drStance?: string;
  prompt?: string;
  noFault: boolean;
  /** Inject modes (S10); the first one is the default. */
  modes?: { id: string; label: string; description: string }[];
  /** Variants that only exist as CLI scripts. */
  cliOnly?: string;
}
/** GET /api/inregion - live monitor for the in-region scenarios (S06-S10). */
export type InRegionRegion = 'primary' | 'dr';
export type AlertKind = '5xx' | 'latency' | 'throttled' | 'restarts' | 'replicas';

export interface RuleStatus {
  name: string;
  kind: AlertKind;
  region: InRegionRegion;
  signal: 'log' | 'metric';
  severity?: string;
  enabled?: boolean;
  status: 'fired' | 'resolved' | 'quiet' | 'missing';
  alertState?: string;
  firedAt?: string;
  resolvedAt?: string;
}

export interface GatewayHealth {
  calls: number;
  getOrderCalls: number;
  getOrder5xx: number;
  getOrder5xxPct: number | null;
  all5xxPct: number | null;
  p95Ms: number | null;
  p95BackendMs: number | null;
  throttled429: number;
  lastCallAt?: string;
}

export interface AppPosture {
  latestRevision: string;
  latestReady: string;
  appVersion: string;
  faults: Record<string, string>;
}

export interface ContainerMetrics {
  replicas: number | null;
  minReplicas: number | null;
  restarts: number | null;
}

export interface InRegionStatus {
  generatedAt: string;
  windowMinutes: number;
  metricWindowMinutes: number;
  thresholds: { minCalls: number; errorPct: number; p95Ms: number; throttled: number; restarts: number; minReplicas: number };
  rules: RuleStatus[];
  gateway: Partial<Record<InRegionRegion, GatewayHealth>>;
  apps: Partial<Record<InRegionRegion, AppPosture>>;
  containers: Partial<Record<InRegionRegion, ContainerMetrics>>;
  operationPolicy?: { operation: string; present: boolean; injectedThrottle: boolean };
  identity?: IdentityStatus;
  errors: { source: string; message: string }[];
}

/** S10: global identity signal - client-app probe, app-lab-client-* alerts, Key Vault versions (metadata). */
export type IdentityAlertKind = 'client-auth-failures' | 'client-secret-expiring';

export interface IdentityRuleStatus extends Omit<RuleStatus, 'kind' | 'region' | 'signal'> {
  kind: IdentityAlertKind;
}

export interface ClientProbeSummary {
  windowMinutes: number;
  total: number;
  ok: number;
  okPct: number | null;
  lastAt?: string;
  lastStatus?: number;
  lastStage?: string;
  lastError?: string;
  secretExpiresInDays: number | null;
  apimRegion?: string;
}

export interface SecretVersion {
  version: string;
  id: string;
  created: string;
  expires?: string;
  enabled: boolean;
  injected: boolean;
  contentType?: string;
}

export interface IdentityStatus {
  thresholds: { failurePct: number; expiringDays: number };
  probe?: ClientProbeSummary;
  rules: IdentityRuleStatus[];
  secret?: { vault: string; name: string; versions: SecretVersion[] };
}

/** GET /api/zones - S09 zone posture. */
export interface ZoneRow {
  region: 'primary' | 'dr' | 'onprem';
  component: string;
  name: string;
  sku: string;
  zones: string;
  survivesZoneLoss: 'yes' | 'no' | 'unknown';
}