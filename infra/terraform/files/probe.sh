#!/usr/bin/env bash
# Synthetic API probe for the simulated on-premises datacenter.
#
# Every run calls the Orders API through BOTH consumer paths with an Entra ID
# token from this VM's managed identity (it holds the Orders.Read app role):
#   internal  https://api.contoso.internal/...  (private DNS -> internal APIM)
#   internet  https://<front-door-host>/...     (Front Door -> App Gateway -> APIM)
# and sends one row per call to Log Analytics (ApiProbe_CL) through the Logs
# Ingestion API, authenticated with the same managed identity.
set -uo pipefail

# shellcheck source=/dev/null
source /etc/lab/probe.env

imds_token() {
  curl -s --max-time 5 -H Metadata:true \
    "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=$1&client_id=$IDENTITY_CLIENT_ID" |
    jq -r '.access_token // empty'
}

API_TOKEN=$(imds_token "$API_AUDIENCE")
MON_TOKEN=$(imds_token "https://monitor.azure.com")
HOST=$(hostname)
ROWS="[]"

probe() {
  local target=$1 url=$2 cacert=$3 resolved="" status=0 latency=0 err="" apim="" backend="" version=""
  local hdr body
  hdr=$(mktemp); body=$(mktemp)

  if [[ "$target" == "internal" ]]; then
    resolved=$(getent ahostsv4 "$API_HOSTNAME" | awk 'NR==1{print $1}')
  fi

  local args=(-s -o "$body" -D "$hdr" --max-time 10 -w '%{http_code} %{time_total}' -H "Authorization: Bearer $API_TOKEN")
  [[ -n "$cacert" ]] && args+=(--cacert "$cacert")

  local out rc
  out=$(curl "${args[@]}" "$url" 2>&1); rc=$?
  if [[ $rc -eq 0 ]]; then
    status=${out%% *}
    latency=$(awk -v t="${out##* }" 'BEGIN{printf "%d", t*1000}')
    apim=$(grep -i '^x-apim-region:' "$hdr" | head -1 | cut -d' ' -f2- | tr -d '\r')
    backend=$(grep -i '^x-backend-region:' "$hdr" | head -1 | cut -d' ' -f2- | tr -d '\r')
    version=$(grep -i '^x-app-version:' "$hdr" | head -1 | cut -d' ' -f2- | tr -d '\r')
    [[ "$status" != "200" ]] && err=$(head -c 300 "$body" | tr -d '\r\n"')
  else
    err="curl exit $rc: $(echo "$out" | head -c 200 | tr -d '\r\n"')"
  fi
  rm -f "$hdr" "$body"

  ROWS=$(jq -c --arg t "$target" --arg u "$url" --argjson s "${status:-0}" --argjson l "${latency:-0}" \
    --arg a "$apim" --arg b "$backend" --arg v "$version" --arg r "$resolved" --arg src "$HOST" --arg e "$err" \
    --arg ts "$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)" \
    '. + [{TimeGenerated:$ts, Target:$t, Url:$u, Status:$s, LatencyMs:$l, ApimRegion:$a, BackendRegion:$b, AppVersion:$v, ResolvedIp:$r, Source:$src, Error:$e}]' <<<"$ROWS")
  echo "$(date -u +%T) $target status=$status latency=${latency}ms apim=$apim backend=$backend ip=$resolved $err"
}

probe internal "https://$API_HOSTNAME/orders-api/orders" /etc/ssl/lab/ca.pem
if [[ -n "${INTERNET_HOSTNAME:-}" ]]; then
  probe internet "https://$INTERNET_HOSTNAME/orders-api/orders" ""
fi

if [[ -n "$MON_TOKEN" ]]; then
  curl -s --max-time 10 -o /dev/null -w 'ingest=%{http_code}\n' -X POST \
    -H "Authorization: Bearer $MON_TOKEN" -H "Content-Type: application/json" \
    --data "$ROWS" \
    "$DCE_ENDPOINT/dataCollectionRules/$DCR_IMMUTABLE_ID/streams/Custom-ApiProbe_CL?api-version=2023-01-01"
else
  echo "no monitor token (managed identity not ready?)"
fi
