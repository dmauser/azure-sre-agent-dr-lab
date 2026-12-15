#!/usr/bin/env bash
# Client-app probe (S10): exercises the orders-client APP REGISTRATION end to end,
# the way a confidential client (batch job, partner integration) really calls the API:
#   1. read the client secret (latest version) from Key Vault  - VM managed identity
#   2. client-credentials token from Microsoft Entra ID         - orders-client app id + secret
#   3. GET the Orders API on the private hostname with that token
# Every run mints a NEW token (no cache), so a revoked/expired secret, a bad rotation
# in the vault or a removed app role fails within one probe interval.
# One row per run goes to ApiProbe_CL with Target=client-app and AuthStage =
#   keyvault | token | api | ok   (the stage that failed, or ok)
# plus SecretExpiresInDays from the vault secret's expiry (proactive alerting).
set -uo pipefail

# shellcheck source=/dev/null
source /etc/lab/probe.env
# shellcheck source=/dev/null
source /etc/lab/client-probe.env

imds_token() {
  curl -s --max-time 5 -H Metadata:true \
    "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=$1&client_id=$IDENTITY_CLIENT_ID" |
    jq -r '.access_token // empty'
}

clean() { head -c "${2:-300}" <<<"$1" | tr -d '\r\n"'; }

url="https://$API_HOSTNAME/orders-api/orders"
stage="keyvault" status=0 latency=0 err="" apim="" backend="" version="" days=-1 resolved=""
resolved=$(getent ahostsv4 "$API_HOSTNAME" | awk 'NR==1{print $1}')

# 1. Key Vault
KV_TOKEN=$(imds_token "https://vault.azure.net")
kv=$(curl -s --max-time 10 -w '\n%{http_code}' -H "Authorization: Bearer $KV_TOKEN" \
  "https://$KV_NAME.vault.azure.net/secrets/$KV_SECRET_NAME?api-version=7.4")
kv_code=${kv##*$'\n'}; kv_body=${kv%$'\n'*}
secret=$(jq -r '.value // empty' <<<"$kv_body" 2>/dev/null)
exp=$(jq -r '.attributes.exp // empty' <<<"$kv_body" 2>/dev/null)
[[ -n "$exp" ]] && days=$(( (exp - $(date +%s)) / 86400 ))

if [[ "$kv_code" != "200" || -z "$secret" ]]; then
  status=${kv_code:-0}
  err="keyvault: $(clean "$(jq -r '.error.message // empty' <<<"$kv_body" 2>/dev/null || true)")"
else
  # 2. Entra token (client credentials)
  stage="token"
  tok=$(curl -s --max-time 10 -w '\n%{http_code}' -X POST \
    "https://login.microsoftonline.com/$TENANT_ID/oauth2/v2.0/token" \
    --data-urlencode "client_id=$CLIENT_APP_ID" \
    --data-urlencode "client_secret=$secret" \
    --data-urlencode "scope=$API_AUDIENCE/.default" \
    --data-urlencode "grant_type=client_credentials")
  tok_code=${tok##*$'\n'}; tok_body=${tok%$'\n'*}
  access=$(jq -r '.access_token // empty' <<<"$tok_body" 2>/dev/null)
  if [[ -z "$access" ]]; then
    status=${tok_code:-0}
    # error_description starts with the AADSTS code, e.g. AADSTS7000215 (invalid secret)
    err="token: $(clean "$(jq -r '.error_description // .error // empty' <<<"$tok_body" 2>/dev/null || true)" 250)"
  else
    # 3. Orders API
    stage="api"
    hdr=$(mktemp); body=$(mktemp)
    out=$(curl -s -o "$body" -D "$hdr" --max-time 10 --cacert /etc/ssl/lab/ca.pem \
      -w '%{http_code} %{time_total}' -H "Authorization: Bearer $access" "$url" 2>&1); rc=$?
    if [[ $rc -eq 0 ]]; then
      status=${out%% *}
      latency=$(awk -v t="${out##* }" 'BEGIN{printf "%d", t*1000}')
      apim=$(grep -i '^x-apim-region:' "$hdr" | head -1 | cut -d' ' -f2- | tr -d '\r')
      backend=$(grep -i '^x-backend-region:' "$hdr" | head -1 | cut -d' ' -f2- | tr -d '\r')
      version=$(grep -i '^x-app-version:' "$hdr" | head -1 | cut -d' ' -f2- | tr -d '\r')
      if [[ "$status" == "200" ]]; then stage="ok"; else err="api: $(clean "$(cat "$body")")"; fi
    else
      err="api: curl exit $rc: $(clean "$out" 200)"
    fi
    rm -f "$hdr" "$body"
  fi
fi

ROWS=$(jq -cn --arg u "$url" --argjson s "${status:-0}" --argjson l "${latency:-0}" \
  --arg a "$apim" --arg b "$backend" --arg v "$version" --arg r "$resolved" --arg src "$(hostname)" \
  --arg e "$err" --arg st "$stage" --argjson d "$days" --arg ts "$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)" \
  '[{TimeGenerated:$ts, Target:"client-app", Url:$u, Status:$s, LatencyMs:$l, ApimRegion:$a, BackendRegion:$b, AppVersion:$v, ResolvedIp:$r, Source:$src, Error:$e, AuthStage:$st, SecretExpiresInDays:$d}]')
echo "$(date -u +%T) client-app stage=$stage status=$status latency=${latency}ms apim=$apim secretDays=$days $err"

MON_TOKEN=$(imds_token "https://monitor.azure.com")
if [[ -n "$MON_TOKEN" ]]; then
  curl -s --max-time 10 -o /dev/null -w 'ingest=%{http_code}\n' -X POST \
    -H "Authorization: Bearer $MON_TOKEN" -H "Content-Type: application/json" --data "$ROWS" \
    "$DCE_ENDPOINT/dataCollectionRules/$DCR_IMMUTABLE_ID/streams/Custom-ApiProbe_CL?api-version=2023-01-01"
else
  echo "no monitor token (managed identity not ready?)"
fi
