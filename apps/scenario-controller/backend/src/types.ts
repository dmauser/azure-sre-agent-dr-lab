/** Shapes returned by GET /api/snapshot. Copied to frontend/src/types.ts - keep the two in sync. */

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
  /** Alert rule name (last segment of essentials.alertRule). */
  rule?: string;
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

/** Structured result of a manual failover (ok stays for compatibility: ok === (outcome === 'RECOVERED')). */
export type RecoveryOutcome = 'IN_PROGRESS' | 'BLOCKED' | 'CUTOVER_PENDING_VERIFICATION' | 'RECOVERED' | 'DEGRADED' | 'FAILED';

export interface ActionCheck {
  id: string;
  label: string;
  status: CheckStatus;
  detail?: string;
  at?: string;
}

export interface DriftObservation {
  status: 'match' | 'drift' | 'unknown';
  drVersion: string;
  drImage: string;
  primaryVersion: string;
  primaryImage: string;
  primarySource: string;
  details: string[];
  /** The exact phrase an operator must type to accept this observation. */
  phrase: string;
}

export interface ActionFacts {
  dnsChanged: boolean;
  drWarmed: boolean;
  cutoverAt?: string;
  drift?: DriftObservation;
  driftAcceptance?: { by: string; at: string; values: { drVersion: string; drImage: string; primaryVersion: string; primaryImage: string } };
  /** Internet routing is independent (Front Door probes); reported, never gated on. */
  internet?: string;
  nextSteps?: string[];
}

export interface ActionRecord {
  id: string;
  action: string;
  /** Inject mode (S10: BadRotation | Expiring). */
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
