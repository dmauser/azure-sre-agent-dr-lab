#!/bin/bash
# -----------------------------------------------------------------------------
# Consumer load generator for the in-region scenarios (S06-S08).
# Installed on the on-prem VM as /opt/lab/load.sh by Start-VmLoad and run as the
# transient systemd unit `lab-load` (RuntimeMaxSec bounds it; Stop-VmLoad stops it).
# Calls the INTERNAL API path (private DNS -> the active region's App Gateway ->
# APIM) with the VM's managed identity, mixing listOrders and getOrder so the
# regional APIM gateway logs carry enough traffic for the app-lab-* alerts.
# -----------------------------------------------------------------------------
set -u
source /etc/lab/probe.env
RPS_SLEEP="${LOAD_SLEEP:-0.5}"

token() {
  curl -s -H Metadata:true \
    "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=$API_AUDIENCE&client_id=$IDENTITY_CLIENT_ID" |
    python3 -c 'import sys,json;print(json.load(sys.stdin).get("access_token",""))' 2>/dev/null
}

TOKEN=$(token); TOKEN_AT=$(date +%s)
PATHS=(/orders-api/orders /orders-api/orders/ORD-1001 /orders-api/orders/ORD-1002 /orders-api/orders/ORD-1003)
n=0
while true; do
  if (( $(date +%s) - TOKEN_AT > 1800 )) || [[ -z "$TOKEN" ]]; then TOKEN=$(token); TOKEN_AT=$(date +%s); fi
  p=${PATHS[$((n % ${#PATHS[@]}))]}
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 --cacert /etc/ssl/lab/ca.pem \
    -H "Authorization: Bearer $TOKEN" "https://$API_HOSTNAME$p")
  n=$((n + 1))
  (( n % 60 == 0 )) && echo "lab-load: $n calls, last $p -> $code"
  sleep "$RPS_SLEEP"
done
