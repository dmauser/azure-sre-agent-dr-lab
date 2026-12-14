#!/usr/bin/env bash
# Smoke test of ONE APIM gateway from the simulated on-premises datacenter, bypassing DNS.
#
#   /opt/lab/smoke.sh <gateway-private-ip>
#
# Calls https://<api hostname>/health/, /health/deep and the authenticated /orders-api/orders
# pinned to the given IP (curl --resolve) with an Entra ID token from this VM's managed identity,
# and prints one line per call. Exit code 0 only when all three return 200.
# A single, argument-only command so that agents can run it through VM Run Command without
# embedding tokens, quotes or command substitution in the --scripts string.
set -uo pipefail

IP=${1:?usage: smoke.sh <gateway-private-ip>}
# shellcheck source=/dev/null
source /etc/lab/probe.env

TOKEN=$(curl -s --max-time 5 -H Metadata:true \
  "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=$API_AUDIENCE&client_id=$IDENTITY_CLIENT_ID" |
  jq -r '.access_token // empty')
[[ -z "$TOKEN" ]] && echo "WARN no managed identity token: /orders will return 401"

fail=0
call() {
  local name=$1 path=$2 auth=$3 hdr out
  hdr=$(mktemp)
  local args=(-s -o /dev/null -D "$hdr" --max-time 30 -w '%{http_code} %{time_total}'
    --cacert /etc/ssl/lab/ca.pem --resolve "$API_HOSTNAME:443:$IP")
  [[ "$auth" == "yes" ]] && args+=(-H "Authorization: Bearer $TOKEN")
  out=$(curl "${args[@]}" "https://$API_HOSTNAME$path" 2>&1) || out="000 0"
  local status=${out%% *}
  local apim backend version
  apim=$(grep -i '^x-apim-region:' "$hdr" | head -1 | cut -d' ' -f2- | tr -d '\r')
  backend=$(grep -i '^x-backend-region:' "$hdr" | head -1 | cut -d' ' -f2- | tr -d '\r')
  version=$(grep -i '^x-app-version:' "$hdr" | head -1 | cut -d' ' -f2- | tr -d '\r')
  rm -f "$hdr"
  [[ "$status" != "200" ]] && fail=1
  echo "$name status=$status time=${out##* }s apim=${apim:-?} backend=${backend:-?} version=${version:-?}"
}

echo "gateway=$IP host=$API_HOSTNAME"
call health /health/ no
call deep /health/deep no
call orders /orders-api/orders yes
[[ $fail -eq 0 ]] && echo "RESULT PASS" || echo "RESULT FAIL"
exit $fail
