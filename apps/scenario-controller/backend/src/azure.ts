/**
 * Azure access without an SDK.
 *
 * In Azure Container Apps the managed identity token comes from the local
 * IDENTITY_ENDPOINT; AZURE_CLIENT_ID selects the user-assigned identity. On a
 * workstation we fall back to the Azure CLI so the controller can be run
 * locally with `npm start`. Tokens are cached per resource (ARM, Log Analytics,
 * Azure Monitor ingestion, Key Vault, the SRE Agent data plane and the Orders API).
 */

import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { config } from './config.js';
import { log } from './logger.js';

const execFileAsync = promisify(execFile);
export const ARM = 'https://management.azure.com';

export const resources = {
  arm: `${ARM}/`,
  logAnalytics: 'https://api.loganalytics.io',
  monitor: 'https://monitor.azure.com',
  keyVault: 'https://vault.azure.net',
  sre: () => config.sreTokenResource,
  ordersApi: () => config.apiAudience,
};

const cache = new Map<string, { token: string; expiresAt: number }>();

export async function getToken(resource: string): Promise<string> {
  const hit = cache.get(resource);
  if (hit && hit.expiresAt - Date.now() > 5 * 60_000) return hit.token;

  const endpoint = process.env.IDENTITY_ENDPOINT;
  const header = process.env.IDENTITY_HEADER;
  if (endpoint && header) {
    const clientId = process.env.AZURE_CLIENT_ID;
    const url = `${endpoint}?resource=${encodeURIComponent(resource)}&api-version=2019-08-01${
      clientId ? `&client_id=${encodeURIComponent(clientId)}` : ''
    }`;
    const response = await fetch(url, { headers: { 'X-IDENTITY-HEADER': header }, signal: AbortSignal.timeout(15_000) });
    if (!response.ok) {
      const text = await response.text();
      throw new Error(`managed identity token for ${resource} failed: ${response.status} ${text.slice(0, 200)}`);
    }
    const body = (await response.json()) as { access_token: string; expires_on: string };
    cache.set(resource, { token: body.access_token, expiresAt: Number(body.expires_on) * 1000 });
    return body.access_token;
  }

  const args = ['account', 'get-access-token', '--resource', resource, '-o', 'json'];
  if (config.subscriptionId) args.push('--subscription', config.subscriptionId);
  const { stdout } = await execFileAsync('az', args, { shell: process.platform === 'win32' });
  const body = JSON.parse(stdout) as { accessToken: string; expiresOn: string; expires_on?: number };
  const expiresAt = body.expires_on ? body.expires_on * 1000 : Date.parse(body.expiresOn);
  cache.set(resource, { token: body.accessToken, expiresAt });
  return body.accessToken;
}

export class HttpError extends Error {
  constructor(
    message: string,
    readonly status: number,
  ) {
    super(message);
  }
}

export interface HttpResult<T> {
  status: number;
  body: T | undefined;
  headers: Headers;
  ms: number;
}

/** Authenticated JSON call. 404 is returned (not thrown) so callers can treat "not found" as state. */
export async function call<T = unknown>(
  method: 'GET' | 'PUT' | 'PATCH' | 'DELETE' | 'POST',
  url: string,
  resource: string,
  body?: unknown,
  timeoutMs = 30_000,
  extraHeaders: Record<string, string> = {},
): Promise<HttpResult<T>> {
  const started = Date.now();
  const response = await fetch(url, {
    method,
    headers: {
      authorization: `Bearer ${await getToken(resource)}`,
      // APIM policy GETs content-negotiate: without this they return bare XML instead of the ARM JSON envelope.
      accept: 'application/json',
      'content-type': 'application/json',
      ...extraHeaders,
    },
    body: body === undefined ? undefined : JSON.stringify(body),
    signal: AbortSignal.timeout(timeoutMs),
  });
  const text = (await response.text()).replace(/^\uFEFF/, '');
  let parsed: T | undefined;
  try {
    parsed = text ? (JSON.parse(text) as T) : undefined;
  } catch {
    parsed = undefined;
  }
  if (response.status >= 400 && response.status !== 404) {
    const path = url.replace(/^https:\/\/[^/]+/, '').split('?')[0];
    throw new HttpError(`${method} ${path} -> ${response.status}: ${text.slice(0, 300)}`, response.status);
  }
  return { status: response.status, body: parsed, headers: response.headers, ms: Date.now() - started };
}

/** Azure Resource Manager call; `path` starts with /subscriptions/... and includes the api-version. */
export async function arm<T = unknown>(
  method: 'GET' | 'PUT' | 'PATCH' | 'DELETE' | 'POST',
  path: string,
  body?: unknown,
  headers?: Record<string, string>,
): Promise<HttpResult<T>> {
  return call<T>(method, `${ARM}${path}`, resources.arm, body, 30_000, headers);
}

/** Follows nextLink paging for ARM list operations. */
export async function armList<T = unknown>(path: string, maxPages = 5): Promise<T[]> {
  const items: T[] = [];
  let url: string | undefined = `${ARM}${path}`;
  for (let page = 0; url && page < maxPages; page++) {
    const result: HttpResult<{ value?: T[]; nextLink?: string }> = await call('GET', url, resources.arm);
    items.push(...(result.body?.value ?? []));
    url = result.body?.nextLink;
  }
  return items;
}

/** Log Analytics query (workspace-scoped). Returns rows as objects keyed by column name. */
export async function kql<T = Record<string, unknown>>(query: string, timespan = 'PT6H'): Promise<T[]> {
  const result = await call<{ tables?: { columns: { name: string }[]; rows: unknown[][] }[] }>(
    'POST',
    `https://api.loganalytics.io/v1/workspaces/${config.lawCustomerId}/query`,
    resources.logAnalytics,
    { query, timespan },
    45_000,
  );
  const table = result.body?.tables?.[0];
  if (!table) return [];
  return table.rows.map((row) => {
    const obj: Record<string, unknown> = {};
    table.columns.forEach((c, i) => (obj[c.name] = row[i]));
    return obj as T;
  });
}

const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
export { sleep };

/** Runs `fn`, logging and returning a fallback on failure so one broken source never blanks the console. */
export async function safely<T>(source: string, errors: { source: string; message: string }[], fn: () => Promise<T>, fallback: T): Promise<T> {
  try {
    return await fn();
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    errors.push({ source, message });
    log.warn('source failed', { source, error: message });
    return fallback;
  }
}
