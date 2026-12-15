/**
 * Building blocks for S10 (app registration failure, global identity), owned by the ops agent
 * (sre-ops-eus2). Identity is tenant-global, so nothing here is regional and failover never helps.
 *
 * The controller cannot run Terraform or Microsoft Graph, so it only drives the Key Vault side
 * (data-plane REST, api-version 7.4, managed-identity token for https://vault.azure.net; the role is
 * Key Vault Secrets Officer on the ONE secret). Same logic as scenarios/s10-app-identity-failure:
 *   - BadRotation: new version with a wrong random value, the good version's expiry, tag lab-scenario=s10.
 *   - Expiring:    new version with the same value, exp = now + N days, tag lab-scenario=s10.
 *   - reset:       if the newest version is tagged, re-write the newest enabled UNTAGGED version
 *                  (value, contentType, exp, no tags) as the newest version - Terraform sees no drift.
 * CredentialRevoked (delete the Entra credential) needs Graph + Terraform: CLI only (inject.ps1 / reset.ps1).
 * Secret values are never logged or returned.
 * PowerShell equivalents: Get-ClientSecretVersions / Get-ClientAppProbe in scenarios/_common/common.ps1.
 */

import { randomInt } from 'node:crypto';
import { call, kql, resources } from './azure.js';
import { config } from './config.js';

export const S10_TAG = 'lab-scenario';
export const S10_TAG_VALUE = 's10';
export const CLIENT_TARGET = 'client-app';

export type S10Mode = 'BadRotation' | 'Expiring';
export const S10_MODES: S10Mode[] = ['BadRotation', 'Expiring'];
export const EXPIRING_DAYS = 5;

export interface SecretVersion {
  version: string;
  id: string;
  created: string;
  expires?: string;
  enabled: boolean;
  injected: boolean;
  contentType?: string;
}

interface KvAttributes {
  enabled?: boolean;
  created?: number;
  exp?: number;
}

interface KvSecretItem {
  id: string;
  attributes?: KvAttributes;
  tags?: Record<string, string>;
  contentType?: string;
}

interface KvSecretBundle extends KvSecretItem {
  value?: string;
}

const iso = (unixSeconds?: number) => (unixSeconds ? new Date(unixSeconds * 1000).toISOString() : undefined);

function vaultUrl(): string {
  if (!config.keyVaultName) throw new Error('KEY_VAULT_NAME is not set (terraform output key_vault_name)');
  return `https://${config.keyVaultName}.vault.azure.net`;
}

export const secretLabel = () => `${config.keyVaultName || '(KEY_VAULT_NAME unset)'}/${config.clientSecretName}`;
const secretUrl = (suffix = '') => `${vaultUrl()}/secrets/${encodeURIComponent(config.clientSecretName)}${suffix}`;
const apiVersion = () => `api-version=${config.keyVaultApiVersion}`;

/** Every version of the client secret (metadata only), newest first, with an Injected flag. */
export async function listSecretVersions(): Promise<SecretVersion[]> {
  const items: KvSecretItem[] = [];
  let url: string | undefined = `${secretUrl('/versions')}?${apiVersion()}&maxresults=25`;
  for (let page = 0; url && page < 10; page++) {
    const r: { status: number; body?: { value?: KvSecretItem[]; nextLink?: string | null } } = await call('GET', url, resources.keyVault);
    if (r.status === 404) throw new Error(`Secret ${secretLabel()} not found`);
    items.push(...(r.body?.value ?? []));
    url = r.body?.nextLink ?? undefined;
  }
  return items
    .map((i) => ({
      version: i.id.split('/').pop() ?? '',
      id: i.id,
      created: iso(i.attributes?.created) ?? '',
      expires: iso(i.attributes?.exp),
      enabled: Boolean(i.attributes?.enabled),
      injected: i.tags?.[S10_TAG] === S10_TAG_VALUE,
      contentType: i.contentType,
    }))
    .sort((a, b) => b.created.localeCompare(a.created));
}

async function readVersion(version: string): Promise<KvSecretBundle> {
  const r = await call<KvSecretBundle>('GET', `${secretUrl(`/${encodeURIComponent(version)}`)}?${apiVersion()}`, resources.keyVault);
  if (r.status === 404 || !r.body) throw new Error(`Version ${version} of ${secretLabel()} not found`);
  return r.body;
}

/** PUT = new version. Tags are omitted when not given, so the new version carries none. */
async function writeSecret(value: string, opts: { contentType?: string; exp?: number; tags?: Record<string, string> }): Promise<string> {
  const body: Record<string, unknown> = { value, attributes: { enabled: true, ...(opts.exp ? { exp: opts.exp } : {}) } };
  if (opts.contentType) body.contentType = opts.contentType;
  if (opts.tags) body.tags = opts.tags;
  const r = await call<KvSecretBundle>('PUT', `${secretUrl()}?${apiVersion()}`, resources.keyVault, body);
  return r.body?.id?.split('/').pop() ?? '?';
}

const toUnix = (isoDate?: string) => (isoDate ? Math.floor(Date.parse(isoDate) / 1000) : undefined);
const injectedTags = () => ({ [S10_TAG]: S10_TAG_VALUE });
const clientContentType = (fallback?: string) => (config.clientAppId ? `entra-client-secret;appId=${config.clientAppId}` : fallback);

/** Same alphabet as inject.ps1: 'S10~' + 36 alphanumerics. */
function wrongValue(): string {
  const alphabet = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz';
  let s = 'S10~';
  for (let i = 0; i < 36; i++) s += alphabet[randomInt(alphabet.length)];
  return s;
}

export function lastGoodSecret(versions: SecretVersion[]): SecretVersion | undefined {
  return versions.find((v) => !v.injected && v.enabled);
}

export interface InjectResult {
  mode: S10Mode;
  good: SecretVersion;
  newVersion: string;
  expires?: string;
}

export async function injectSecret(mode: S10Mode, days = EXPIRING_DAYS): Promise<InjectResult> {
  const versions = await listSecretVersions();
  const good = lastGoodSecret(versions);
  if (!good) throw new Error(`No good (untagged) version of ${secretLabel()} - run reset (or terraform apply) first.`);
  if (mode === 'BadRotation') {
    const newVersion = await writeSecret(wrongValue(), { contentType: clientContentType(good.contentType), exp: toUnix(good.expires), tags: injectedTags() });
    return { mode, good, newVersion, expires: good.expires };
  }
  const exp = Math.floor(Date.now() / 1000) + days * 86_400;
  const { value } = await readVersion(good.version);
  if (value === undefined) throw new Error(`Version ${good.version} of ${secretLabel()} returned no value`);
  const newVersion = await writeSecret(value, { contentType: clientContentType(good.contentType), exp, tags: injectedTags() });
  return { mode, good, newVersion, expires: iso(exp) };
}

export type ResetResult =
  | { action: 'rolled-back'; good: SecretVersion; newVersion: string; expires?: string }
  | { action: 'clean'; newest: SecretVersion };

export async function resetSecret(): Promise<ResetResult> {
  const versions = await listSecretVersions();
  const newest = versions[0];
  if (!newest) throw new Error(`No versions of ${secretLabel()}`);
  if (!newest.injected) return { action: 'clean', newest };
  const good = lastGoodSecret(versions);
  if (!good) throw new Error(`No untagged version of ${secretLabel()} to roll back to - run terraform apply -target=azurerm_key_vault_secret.orders_client`);
  const g = await readVersion(good.version);
  if (g.value === undefined) throw new Error(`Version ${good.version} of ${secretLabel()} returned no value`);
  const newVersion = await writeSecret(g.value, { contentType: g.contentType, exp: g.attributes?.exp });
  return { action: 'rolled-back', good, newVersion, expires: iso(g.attributes?.exp) };
}

// ------------------------------------------------------------------ client-app probe (ApiProbe_CL)

export interface ClientProbeRow {
  at: string;
  status: number;
  authStage: string;
  secretExpiresInDays: number | null;
  apimRegion: string;
  error: string;
}

const numOrNull = (x: unknown) => (x === null || x === undefined || x === '' || Number.isNaN(Number(x)) ? null : Number(x));

/** Last N client-app probe rows, newest first (same query as Get-ClientAppProbe). */
export async function readClientProbeRows(minutes = 15, take = 8): Promise<ClientProbeRow[]> {
  const rows = await kql<{ TimeGenerated: string; Status: unknown; AuthStage: string; SecretExpiresInDays: unknown; ApimRegion: string; Error: string }>(
    `ApiProbe_CL
| where TimeGenerated > ago(${minutes}m) and Target == "${CLIENT_TARGET}"
| top ${take} by TimeGenerated desc
| project TimeGenerated, Status, AuthStage, SecretExpiresInDays, ApimRegion, Error = substring(Error, 0, 120)`,
    'PT2H',
  );
  return rows.map((r) => ({
    at: r.TimeGenerated,
    status: Number(r.Status),
    authStage: r.AuthStage ?? '',
    secretExpiresInDays: numOrNull(r.SecretExpiresInDays),
    apimRegion: r.ApimRegion ?? '',
    error: r.Error ?? '',
  }));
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

/** Success rate and latest run of the client-app probe over `minutes` (what app-lab-client-* evaluate). */
export async function readClientProbeSummary(minutes: number): Promise<ClientProbeSummary> {
  const rows = await kql<Record<string, unknown>>(
    `ApiProbe_CL
| where TimeGenerated > ago(${minutes}m) and Target == "${CLIENT_TARGET}"
| summarize Total = count(), Ok = countif(Status == 200), arg_max(TimeGenerated, Status, AuthStage, SecretExpiresInDays, ApimRegion, Error)`,
    `PT${minutes + 5}M`,
  );
  const r = rows[0];
  const total = Number(r?.Total ?? 0);
  const ok = Number(r?.Ok ?? 0);
  if (!r || !total) return { windowMinutes: minutes, total: 0, ok: 0, okPct: null, secretExpiresInDays: null };
  const error = String(r.Error ?? '');
  return {
    windowMinutes: minutes,
    total,
    ok,
    okPct: Math.round((1000 * ok) / total) / 10,
    lastAt: String(r.TimeGenerated ?? ''),
    lastStatus: Number(r.Status),
    lastStage: String(r.AuthStage ?? ''),
    lastError: error.length > 160 ? `${error.slice(0, 157)}...` : error || undefined,
    secretExpiresInDays: numOrNull(r.SecretExpiresInDays),
    apimRegion: String(r.ApimRegion ?? '') || undefined,
  };
}
