/**
 * Building blocks for the in-region scenarios (S06-S09), owned by the ops agent
 * (sre-ops-eus2) and fixed in place without a regional failover:
 *   - orders-api env faults (FAULT_ERROR_RATE / FAULT_LATENCY_MS, APP_VERSION),
 *   - the APIM operation-level throttling policy,
 *   - consumer load from the on-prem VM (systemd unit lab-load running
 *     scenarios/_common/load.sh, copied into dist/ at build time),
 *   - the zone-resilience posture of both regions.
 * PowerShell equivalents: Start-VmLoad / Stop-VmLoad in scenarios/_common/common.ps1.
 */

import { readFileSync } from 'node:fs';
import { arm, armList, call, HttpError, resources, sleep } from './azure.js';
import { config, ids, rgPath } from './config.js';
import { getApp, updateAppTemplate } from './state.js';

const v = config.apiVersions;

// ------------------------------------------------------------------ orders-api env

/**
 * latestReadyRevisionName on the app can lag minutes behind a revision that is already serving, so
 * when it differs from latestRevisionName we read the latest revision itself: provisioned, healthy and
 * running counts as ready (what `az containerapp revision list` shows).
 */
async function effectiveReady(rg: string, latestRevision: string, latestReady: string): Promise<string> {
  if (!latestRevision || latestRevision === latestReady) return latestReady;
  const rev = await arm<{ properties?: { provisioningState?: string; healthState?: string; runningState?: string } }>(
    'GET',
    `${ids.app(rg)}/revisions/${latestRevision}?api-version=${v.app}`,
  );
  const p = rev.body?.properties;
  const ok = /^provisioned$/i.test(p?.provisioningState ?? '') && /^healthy$/i.test(p?.healthState ?? '') && /^running/i.test(p?.runningState ?? '');
  return ok ? latestRevision : latestReady;
}

export async function readAppEnv(rg: string): Promise<{ env: Record<string, string>; latestRevision: string; latestReady: string }> {
  const app = await getApp(rg);
  if (!app) throw new Error(`${config.appName} not found in ${rg}`);
  const env: Record<string, string> = {};
  for (const e of app.properties.template.containers[0]?.env ?? []) env[e.name] = e.value ?? (e.secretRef ? `secretref:${e.secretRef}` : '');
  const latestRevision = app.properties.latestRevisionName ?? '';
  const latestReady = await effectiveReady(rg, latestRevision, app.properties.latestReadyRevisionName ?? '');
  return { env, latestRevision, latestReady };
}

/** Waits until the container app is no longer provisioning (a PATCH while a rollout is in flight returns 409). */
export async function waitForAppProvisioned(rg: string, timeoutMs = 180_000): Promise<{ state: string; latestRevision: string; latestReady: string }> {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    const app = await getApp(rg);
    const state = app?.properties.provisioningState ?? 'NotFound';
    const out = { state, latestRevision: app?.properties.latestRevisionName ?? '', latestReady: app?.properties.latestReadyRevisionName ?? '' };
    if (!/^(InProgress|Updating|Provisioning|Deploying)$/i.test(state) || Date.now() >= deadline) return out;
    await sleep(5_000);
  }
}

/**
 * Sets and removes env vars on the first container (one PATCH = one new revision), like
 * `az containerapp update --set-env-vars/--remove-env-vars`, then waits for the rollout to settle.
 * Returns the new latest revision and whether it is the latest ready one.
 */
export async function setAppEnv(rg: string, set: Record<string, string>, remove: string[] = []): Promise<{ state: string; latestRevision: string; latestReady: string }> {
  await waitForAppProvisioned(rg);
  await updateAppTemplate(rg, (t) => {
    const c = t.containers[0]!;
    let env = (c.env ?? []).filter((e) => !remove.includes(e.name));
    for (const [name, value] of Object.entries(set)) {
      const hit = env.find((e) => e.name === name);
      if (hit) {
        hit.value = value;
        delete hit.secretRef;
      } else env = [...env, { name, value }];
    }
    c.env = env;
  });
  await waitForAppProvisioned(rg);
  return waitForLatestReady(rg);
}

/**
 * provisioningState flips to Succeeded before the new revision is ready; poll (up to 2 min) until
 * the latest revision is ready (see effectiveReady), like `az containerapp update` does.
 */
export async function waitForLatestReady(rg: string, timeoutMs = 120_000): Promise<{ state: string; latestRevision: string; latestReady: string }> {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    const out = await waitForAppProvisioned(rg);
    out.latestReady = await effectiveReady(rg, out.latestRevision, out.latestReady);
    if ((out.latestRevision && out.latestRevision === out.latestReady) || Date.now() >= deadline) return out;
    await sleep(5_000);
  }
}

export const faultNames = (env: Record<string, string>) => Object.keys(env).filter((k) => k.startsWith('FAULT_'));

interface RevisionResource {
  name: string;
  properties?: { createdTime?: string; active?: boolean; template?: { containers?: { env?: { name: string; value?: string }[] }[] } };
}

/**
 * The APP_VERSION of the newest revision that carried no FAULT_* variable and was not `badVersion`:
 * the "last good release", derived from Azure (revision history) so reset works after a controller restart.
 */
export async function lastGoodVersion(rg: string, badVersion: string): Promise<{ version: string; revision: string } | undefined> {
  const revisions = await armList<RevisionResource>(`${ids.app(rg)}/revisions?api-version=${v.app}`, 3);
  const created = (r: RevisionResource) => Date.parse(r.properties?.createdTime ?? '') || 0;
  revisions.sort((a, b) => created(b) - created(a));
  for (const r of revisions) {
    const env = r.properties?.template?.containers?.[0]?.env ?? [];
    const version = env.find((e) => e.name === 'APP_VERSION')?.value;
    if (version && version !== badVersion && !env.some((e) => e.name.startsWith('FAULT_'))) return { version, revision: r.name };
  }
  return undefined;
}

// ------------------------------------------------------------------ APIM operation policy

const opPolicyPath = () =>
  `${ids.apim(config.rgPrimary, config.apimPrimary)}/apis/${config.apimApiId}/operations/${config.apimThrottledOperation}/policies/policy`;

export const THROTTLE_POLICY =
  '<policies><inbound><base /><rate-limit-by-key calls="5" renewal-period="60" counter-key="@(context.Request.IpAddress)" /></inbound><backend><base /></backend><outbound><base /></outbound><on-error><base /></on-error></policies>';

export const isThrottlePolicy = (xml: string | undefined) => Boolean(xml && /rate-limit-by-key[^>]*calls="5"/.test(xml));

export async function readOperationPolicy(): Promise<string | undefined> {
  // `call` sends Accept: application/json, so this is the ARM JSON envelope (format "xml", re-indented).
  // `format=rawxml` on a GET returns bare XML with a UTF-8 BOM instead.
  const r = await arm<{ properties?: { value?: string } }>('GET', `${opPolicyPath()}?api-version=${v.apim}`);
  if (r.status === 404) return undefined;
  return r.body?.properties?.value ?? '';
}

export async function putOperationPolicy(xml: string): Promise<void> {
  await arm('PUT', `${opPolicyPath()}?api-version=${v.apim}`, { properties: { format: 'rawxml', value: xml } }, { 'if-match': '*' });
}

/** Deletes the getOrder operation policy (DELETE needs If-Match: *) and re-reads it to confirm, like s08 reset.ps1. */
export async function deleteOperationPolicy(): Promise<boolean> {
  const r = await arm('DELETE', `${opPolicyPath()}?api-version=${v.apim}`, undefined, { 'if-match': '*' });
  if (r.status === 404) return false;
  if ((await readOperationPolicy()) !== undefined) throw new Error(`Operation policy on ${config.apimApiId}/${config.apimThrottledOperation} still present after DELETE`);
  return true;
}

// ------------------------------------------------------------------ VM run-command (load generator)

/** Runs a bash script on the on-prem VM through the RunShellScript run command and returns stdout. Retries while another run command is in progress. */
export async function vmRunCommand(script: string, timeoutMs = 300_000): Promise<string> {
  const b64 = Buffer.from(script.replace(/\r\n/g, '\n'), 'utf8').toString('base64');
  const body = { commandId: 'RunShellScript', script: [`echo ${b64} | base64 -d | bash`] };
  let started: Awaited<ReturnType<typeof arm>> | undefined;
  for (let attempt = 1; !started; attempt++) {
    try {
      started = await arm('POST', `${ids.vm()}/runCommand?api-version=${v.compute}`, body);
    } catch (error) {
      if (!(error instanceof HttpError) || error.status !== 409 || attempt >= 6) throw error;
      await sleep(20_000);
    }
  }
  const location = started.headers.get('location') ?? started.headers.get('azure-asyncoperation');
  type RunResult = { status?: string; value?: { message?: string }[]; properties?: { output?: { value?: { message?: string }[] } } };
  let result = started.body as RunResult | undefined;
  if (started.status === 202 && location) {
    const deadline = Date.now() + timeoutMs;
    result = undefined;
    while (Date.now() < deadline) {
      await sleep(5_000);
      const r = await call<RunResult>('GET', location, resources.arm).catch((error: unknown) => {
        if (error instanceof HttpError && error.status === 403)
          throw new Error(`Run command on ${config.onpremVm} was submitted, but its status cannot be read: the identity needs Microsoft.Compute/locations/operations/read at subscription scope (Terraform: controller_compute_ops_read)`);
        throw error;
      });
      if (r.status === 202) continue;
      if (r.body?.status && /^(InProgress|Running)$/i.test(r.body.status)) continue;
      result = r.body;
      break;
    }
    if (!result) throw new Error(`Run command on ${config.onpremVm} timed out`);
  }
  const failed = result as RunResult & { error?: { message?: string } };
  if (failed?.status && /^(Failed|Canceled)$/i.test(failed.status)) throw new Error(`Run command on ${config.onpremVm} ${failed.status}: ${failed.error?.message ?? ''}`);
  const values = result?.value ?? result?.properties?.output?.value ?? [];
  const message = values.map((x) => x.message ?? '').join('\n');
  const m = /\[stdout\]\n?([\s\S]*?)\n?\[stderr\]\n?([\s\S]*)$/.exec(message);
  return (m ? m[1]! : message).trim();
}

let loadScript: string | undefined;
function loadSh(): string {
  loadScript ??= readFileSync(new URL('./load.sh', import.meta.url), 'utf8');
  return loadScript;
}

export async function startVmLoad(minutes = 30, sleepSeconds = 0.5): Promise<string> {
  const b64 = Buffer.from(loadSh().replace(/\r\n/g, '\n'), 'utf8').toString('base64');
  const out = await vmRunCommand(
    [
      'mkdir -p /opt/lab',
      `echo '${b64}' | base64 -d | tr -d '\\r' > /opt/lab/load.sh`,
      'chmod 755 /opt/lab/load.sh',
      'systemctl stop lab-load 2>/dev/null; systemctl reset-failed lab-load 2>/dev/null',
      `systemd-run --unit=lab-load --property=RuntimeMaxSec=${minutes * 60} --setenv=LOAD_SLEEP=${sleepSeconds} /opt/lab/load.sh`,
      'sleep 3; systemctl is-active lab-load',
    ].join('\n'),
  );
  if (!/\bactive\b/.test(out) || /inactive|failed/.test(out)) throw new Error(`lab-load did not start on ${config.onpremVm}: ${out}`);
  return out;
}

export async function stopVmLoad(): Promise<string> {
  return vmRunCommand('systemctl stop lab-load 2>/dev/null; systemctl reset-failed lab-load 2>/dev/null; systemctl is-active lab-load || true');
}

export async function vmLoadStatus(): Promise<string> {
  return vmRunCommand('systemctl is-active lab-load || true; journalctl -u lab-load -n 2 --no-pager -o cat 2>/dev/null || true');
}

// ------------------------------------------------------------------ zone posture (S09)

export interface ZoneRow {
  region: 'primary' | 'dr' | 'onprem';
  component: string;
  name: string;
  sku: string;
  zones: string;
  survivesZoneLoss: 'yes' | 'no' | 'unknown';
}

type Zonal = { name: string; zones?: string[]; sku?: { name?: string; tier?: string; capacity?: number } };

const zonesText = (z?: string[]) => (z?.length ? z.join(',') : '-');
const zoneVerdict = (z?: string[]): ZoneRow['survivesZoneLoss'] => ((z?.length ?? 0) >= 2 ? 'yes' : 'no');
/**
 * App Gateway v2 and Standard public IPs are zone-redundant by platform default in AZ regions (both lab
 * regions are) unless pinned to a single zone (Microsoft Learn: reliability-application-gateway-v2,
 * public IP availability zones). So no zones or >= 2 zones => yes; exactly one zone => no.
 */
const platformZoneRow = (z?: string[]): Pick<ZoneRow, 'zones' | 'survivesZoneLoss'> =>
  z?.length === 1
    ? { zones: `${z[0]} (pinned)`, survivesZoneLoss: 'no' }
    : { zones: z?.length ? z.join(',') : 'zone-redundant by platform default', survivesZoneLoss: 'yes' };

async function regionPosture(region: 'primary' | 'dr'): Promise<ZoneRow[]> {
  const rg = region === 'primary' ? config.rgPrimary : config.rgDr;
  const rows: ZoneRow[] = [];
  const agws = await armList<Zonal & { properties: { sku?: { name?: string; capacity?: number }; autoscaleConfiguration?: { minCapacity?: number }; frontendIPConfigurations?: { properties?: { publicIPAddress?: { id: string } } }[] } }>(
    `${rgPath(rg)}/providers/Microsoft.Network/applicationGateways?api-version=${v.network}`,
    1,
  );
  for (const agw of agws) {
    const agwSku = agw.properties.sku?.name ?? '';
    const agwZones = /_v2$/i.test(agwSku) ? platformZoneRow(agw.zones) : { zones: zonesText(agw.zones), survivesZoneLoss: zoneVerdict(agw.zones) };
    rows.push({ region, component: 'App Gateway', name: agw.name, sku: agwSku, ...agwZones });
    for (const fe of agw.properties.frontendIPConfigurations ?? []) {
      const pipId = fe.properties?.publicIPAddress?.id;
      if (!pipId) continue;
      const pip = (await arm<Zonal>('GET', `${pipId}?api-version=${v.network}`)).body;
      if (pip) {
        const pipSku = pip.sku?.name ?? '';
        const pipZones = /^standard$/i.test(pipSku) ? platformZoneRow(pip.zones) : { zones: zonesText(pip.zones), survivesZoneLoss: 'no' as const };
        rows.push({ region, component: 'Public IP (AGW)', name: pip.name, sku: pipSku, ...pipZones });
      }
    }
  }
  if (!agws.length) rows.push({ region, component: 'App Gateway', name: '(none)', sku: '', zones: '-', survivesZoneLoss: 'unknown' });

  const app = await getApp(rg);
  const envId = app?.properties.managedEnvironmentId ?? app?.properties.environmentId;
  if (envId) {
    const env = (await arm<{ name: string; properties?: { zoneRedundant?: boolean } }>('GET', `${envId}?api-version=${v.app}`)).body;
    const zr = Boolean(env?.properties?.zoneRedundant);
    rows.push({ region, component: 'Container Apps env', name: env?.name ?? envId.split('/').pop()!, sku: 'Consumption', zones: zr ? 'zoneRedundant' : '-', survivesZoneLoss: zr ? 'yes' : 'no' });
  }

  const apimName = region === 'primary' ? config.apimPrimary : config.apimDr;
  if (apimName) {
    const apim = (await arm<Zonal>('GET', `${ids.apim(rg, apimName)}?api-version=${v.apim}`)).body;
    if (apim)
      rows.push({
        region,
        component: 'API Management',
        name: apim.name,
        sku: `${apim.sku?.name ?? ''}${apim.sku?.capacity ? ` x${apim.sku.capacity}` : ''}`,
        zones: zonesText(apim.zones),
        survivesZoneLoss: /^developer$/i.test(apim.sku?.name ?? '') ? 'no' : zoneVerdict(apim.zones),
      });
  }
  return rows;
}

export async function zonePosture(): Promise<ZoneRow[]> {
  const [primary, dr] = await Promise.all([regionPosture('primary'), regionPosture('dr')]);
  const rows = [...primary, ...dr];
  if (config.onpremVm) {
    const vm = (await arm<Zonal & { properties?: { hardwareProfile?: { vmSize?: string } } }>('GET', `${ids.vm()}?api-version=${v.compute}`)).body;
    if (vm)
      rows.push({
        region: 'onprem',
        component: 'Probe VM (on-prem)',
        name: vm.name,
        sku: vm.properties?.hardwareProfile?.vmSize ?? '',
        zones: zonesText(vm.zones),
        survivesZoneLoss: 'no',
      });
  }
  return rows;
}

/** Fixed-width text table for the action log (rendered in a monospace font). */
export function zoneTable(rows: ZoneRow[]): string[] {
  const head: ZoneRow = { region: 'region' as ZoneRow['region'], component: 'component', name: 'name', sku: 'sku', zones: 'zones', survivesZoneLoss: 'zone-loss' as ZoneRow['survivesZoneLoss'] };
  const cols: (keyof ZoneRow)[] = ['region', 'component', 'name', 'sku', 'zones', 'survivesZoneLoss'];
  const all = [head, ...rows];
  const width = cols.map((c) => Math.max(...all.map((r) => String(r[c]).length)));
  return all.map((r) => cols.map((c, i) => String(r[c]).padEnd(width[i]!)).join('  ').trimEnd());
}
