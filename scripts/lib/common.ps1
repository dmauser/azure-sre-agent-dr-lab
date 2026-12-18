#Requires -Version 7.2
# -----------------------------------------------------------------------------
# Shared helpers for the Azure SRE Agent regional failover (DR) lab scripts.
# Dot-source:  . "$PSScriptRoot\lib\common.ps1"
#
# Every az call goes through Invoke-Az, which always appends --subscription.
# The user's default az context may point at another subscription/tenant.
# -----------------------------------------------------------------------------

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$script:StateFile = Join-Path $script:RepoRoot '.lab-state.json'
$script:TfDir = Join-Path $script:RepoRoot 'infra\terraform'
$script:BuildDir = Join-Path $script:RepoRoot '.build'
$script:SensitiveOutputs = @('client_app_secret', 'appinsights_connection_string')
$script:LastAzError = ''
$script:LastRunCommandStderr = ''
if (-not (Get-Variable -Name LabSubscriptionId -Scope Script -ErrorAction SilentlyContinue)) { $script:LabSubscriptionId = $null }

# ----------------------------------------------------------------- output ----

function Write-Step([string]$Message) { Write-Host "`n==> $Message" -ForegroundColor Cyan }
function Write-Ok([string]$Message) { Write-Host "    OK  $Message" -ForegroundColor Green }
function Write-Warn2([string]$Message) { Write-Host "    !!  $Message" -ForegroundColor Yellow }
function Write-Fail([string]$Message) { Write-Host "    XX  $Message" -ForegroundColor Red }
function Write-Info([string]$Message) { Write-Host "        $Message" -ForegroundColor Gray }

# ------------------------------------------------------------------ state ----

function Get-LabState {
    if (Test-Path $script:StateFile) {
        $raw = Get-Content $script:StateFile -Raw
        if (-not [string]::IsNullOrWhiteSpace($raw)) { return $raw | ConvertFrom-Json -AsHashtable }
    }
    return @{}
}

function Save-LabState([hashtable]$State) {
    $State | ConvertTo-Json -Depth 20 | Set-Content -Path $script:StateFile -Encoding utf8 -WhatIf:$false -Confirm:$false
}

# Merges a few keys into .lab-state.json without clobbering what other scripts wrote.
function Update-LabState([hashtable]$Values) {
    $state = Get-LabState
    foreach ($k in $Values.Keys) { $state[$k] = $Values[$k] }
    Save-LabState $state
    return $state
}

# Scratch files live in the git-ignored .build folder of the repo (never in the system temp dir).
function New-LabTempFile([string]$Extension = '.tmp') {
    $dir = Join-Path $script:BuildDir 'tmp'
    New-Item -ItemType Directory -Force -Path $dir -WhatIf:$false -Confirm:$false | Out-Null
    return (Join-Path $dir ("{0}{1}" -f [guid]::NewGuid().ToString('N'), $Extension))
}

function Set-LabSubscription([string]$SubscriptionId) { if ($SubscriptionId) { $script:LabSubscriptionId = $SubscriptionId } }

function Get-LabSubscriptionId {
    if ($script:LabSubscriptionId) { return $script:LabSubscriptionId }
    $state = Get-LabState
    if ($state['subscriptionId']) { $script:LabSubscriptionId = $state['subscriptionId']; return $script:LabSubscriptionId }
    if ($state['tf'] -and $state['tf']['subscription_id']) { $script:LabSubscriptionId = $state['tf']['subscription_id']; return $script:LabSubscriptionId }
    $current = (& az account show --query id -o tsv 2>$null)
    if (-not $current) { throw 'No subscription specified and no az CLI context. Pass -SubscriptionId or run az login.' }
    $script:LabSubscriptionId = $current.Trim()
    return $script:LabSubscriptionId
}

# --------------------------------------------------------------------- az ----

# Runs az and returns parsed JSON (hashtables), or trimmed text with -Raw.
# Always appends --subscription (unless the caller already passed one) and -o json (unless -Raw or -o given).
# Throws on non-zero exit unless -AllowFail (then returns $null and keeps the error in $script:LastAzError).
function Invoke-Az {
    param(
        [Parameter(Mandatory, Position = 0)][string[]]$Arguments,
        [switch]$Raw,
        [switch]$AllowFail,
        [string]$SubscriptionId
    )
    $sub = if ($SubscriptionId) { $SubscriptionId } else { Get-LabSubscriptionId }
    $azArgs = [System.Collections.Generic.List[string]]::new()
    foreach ($a in $Arguments) {
        # az is a .cmd on Windows: protect cmd.exe metacharacters in space-free arguments.
        if ($IsWindows -and $a -match '[&|<>^]' -and $a -notmatch '[\s"]') { $a = '"' + $a + '"' }
        $azArgs.Add($a)
    }
    if (-not $azArgs.Contains('--subscription')) { $azArgs.Add('--subscription'); $azArgs.Add($sub) }
    if (-not $Raw -and -not $azArgs.Contains('-o') -and -not $azArgs.Contains('--output')) { $azArgs.Add('-o'); $azArgs.Add('json') }
    Write-Verbose "az $($azArgs -join ' ')"
    $output = & az @azArgs --only-show-errors 2>&1
    $code = $LASTEXITCODE
    $stdout = @($output | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
    $stderr = @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
    if ($code -ne 0) {
        $script:LastAzError = (@($stderr) + @($stdout)) -join "`n"
        if ($AllowFail) { return $null }
        throw "az $($Arguments -join ' ') failed ($code):`n$script:LastAzError"
    }
    $text = ($stdout -join "`n").Trim()
    if ($Raw) { return $text }
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    return $text | ConvertFrom-Json -AsHashtable
}

# az rest with an optional JSON body (sent through a scratch file to avoid quoting issues).
function Invoke-AzRest {
    param(
        [Parameter(Mandatory)][ValidateSet('get', 'put', 'post', 'patch', 'delete')][string]$Method,
        [Parameter(Mandatory)][string]$Url,
        [object]$Body,
        [string[]]$UrlParameters,
        [string[]]$Headers,
        [switch]$AllowFail
    )
    if ($Url -notmatch '^https://') { $Url = "https://management.azure.com$Url" }
    $azArgs = @('rest', '--method', $Method, '--url', $Url)
    if ($UrlParameters) { $azArgs += '--url-parameters'; $azArgs += $UrlParameters }
    $hdrs = @($Headers | Where-Object { $_ })
    $file = $null
    try {
        if ($null -ne $Body) {
            $file = New-LabTempFile '.json'
            ($Body | ConvertTo-Json -Depth 20 -Compress) | Set-Content -Path $file -Encoding utf8NoBOM -WhatIf:$false -Confirm:$false
            $azArgs += @('--body', "@$file")
            $hdrs = @('Content-Type=application/json') + $hdrs
        }
        if ($hdrs.Count) { $azArgs += '--headers'; $azArgs += $hdrs }
        $script:LastAzError = $null
        $result = Invoke-Az $azArgs -AllowFail
        if ($null -eq $script:LastAzError) { return $result }
        # az rest on Windows crashes while decoding some API Management responses (UnicodeEncodeError on U+FEFF /
        # "Unexpected UTF-8 BOM") even though the request itself succeeded - repeat it natively (all calls are idempotent).
        if ($script:LastAzError -match 'UTF-8 BOM|\\ufeff|charmap') {
            return Invoke-ArmRestNative -Method $Method -Url $Url -BodyFile $file -Headers $hdrs -UrlParameters $UrlParameters -AllowFail:$AllowFail
        }
        if ($AllowFail) { return $null }
        throw "az $($azArgs -join ' ') failed:`n$script:LastAzError"
    } finally { if ($file) { Remove-Item $file -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false } }
}

function Invoke-ArmRestNative {
    param([string]$Method, [string]$Url, [string]$BodyFile, [string[]]$Headers, [string[]]$UrlParameters, [switch]$AllowFail)
    $token = Get-AzAccessToken 'https://management.azure.com/'
    $h = @{ Authorization = "Bearer $token" }
    foreach ($kv in $Headers) { $k, $v = $kv -split '=', 2; $h[$k] = $v }
    if ($UrlParameters) { $Url += ($(if ($Url.Contains('?')) { '&' } else { '?' }) + ($UrlParameters -join '&')) }
    $req = @{ Uri = $Url; Method = $Method; Headers = $h; SkipHttpErrorCheck = $true }
    if ($BodyFile) { $req.Body = [System.IO.File]::ReadAllBytes($BodyFile) }
    $r = Invoke-WebRequest @req
    if ($r.StatusCode -ge 400) {
        $script:LastAzError = "HTTP $($r.StatusCode) $Method $Url`n$($r.Content)"
        if ($AllowFail) { return $null }
        throw $script:LastAzError
    }
    $text = "$($r.Content)".Trim([char]0xFEFF).Trim()
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    return $text | ConvertFrom-Json -AsHashtable
}

function Get-AzAccessToken([Parameter(Mandatory)][string]$Resource) {
    return Invoke-Az @('account', 'get-access-token', '--resource', $Resource, '--query', 'accessToken', '-o', 'tsv') -Raw
}

# -------------------------------------------------------------- terraform ----

# Runs `terraform output -json` and caches the non-sensitive values in .lab-state.json ("tf" key).
# Falls back to the cache when terraform/state is not available. Returns a flat hashtable name -> value.
function Get-TfOutputs {
    param([switch]$Refresh, [switch]$NoCache)
    $state = Get-LabState
    if (-not $Refresh -and $state['tf'] -and $state['tf'].Count) {
        Set-LabSubscription $state['tf']['subscription_id']
        return $state['tf']
    }
    $outputs = @{}
    $tf = Get-Command terraform -ErrorAction SilentlyContinue
    if ($tf) {
        $json = & terraform "-chdir=$script:TfDir" output -json 2>$null
        if ($LASTEXITCODE -eq 0 -and $json) {
            $parsed = ($json -join "`n") | ConvertFrom-Json -AsHashtable
            foreach ($k in $parsed.Keys) {
                if ($k -in $script:SensitiveOutputs -or $parsed[$k]['sensitive']) { continue }
                $outputs[$k] = $parsed[$k]['value']
            }
        }
    }
    if (-not $outputs.Count) {
        if ($state['tf'] -and $state['tf'].Count) { Write-Warn2 'terraform outputs unavailable; using cached values from .lab-state.json'; return $state['tf'] }
        throw "No Terraform outputs found in $script:TfDir. Run ./scripts/deploy.ps1 first."
    }
    if (-not $NoCache) {
        $state['tf'] = $outputs
        if ($outputs['subscription_id']) { $state['subscriptionId'] = $outputs['subscription_id'] }
        if ($outputs['tenant_id']) { $state['tenantId'] = $outputs['tenant_id'] }
        Save-LabState $state
    }
    Set-LabSubscription $outputs['subscription_id']
    return $outputs
}

# Reads one (possibly sensitive) output directly from terraform; never cached on disk.
function Get-TfSecretOutput([Parameter(Mandatory)][string]$Name) {
    if (-not (Get-Command terraform -ErrorAction SilentlyContinue)) { throw 'terraform is not on PATH' }
    $value = & terraform "-chdir=$script:TfDir" output -raw $Name 2>$null
    if ($LASTEXITCODE -ne 0) { throw "terraform output $Name failed (is the state available in ${script:TfDir}?)" }
    return ($value -join "`n").Trim()
}

# Returns $Outputs[$Name] and throws a helpful error when the contract value is missing/empty.
function Get-RequiredOutput([hashtable]$Outputs, [string]$Name) {
    $v = $Outputs[$Name]
    if ($null -eq $v -or "$v" -eq '') { throw "Terraform output '$Name' is empty or missing; run ./scripts/deploy.ps1 (or terraform apply) first." }
    return $v
}

# --------------------------------------------------------------- SRE Agent ----

function Get-SreToken {
    return Get-AzAccessToken 'https://azuresre.dev'
}

# Calls the SRE Agent data plane. 409 (already exists) is treated as success and returns $null.
function Invoke-SreApi {
    param(
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$Endpoint,
        [Parameter(Mandatory)][string]$Path,
        [object]$Body,
        [hashtable]$Headers,
        [int]$Retries = 1,
        [int]$RetryDelay = 20
    )
    $uri = $Endpoint.TrimEnd('/') + '/' + $Path.TrimStart('/')
    for ($i = 1; $i -le $Retries; $i++) {
        try {
            $h = @{ Authorization = "Bearer $(Get-SreToken)" }
            if ($Headers) { foreach ($k in $Headers.Keys) { $h[$k] = $Headers[$k] } }
            $req = @{ Uri = $uri; Method = $Method; Headers = $h; TimeoutSec = 60 }
            if ($null -ne $Body) { $req.Body = ($Body | ConvertTo-Json -Depth 20 -Compress); $req.ContentType = 'application/json' }
            return Invoke-RestMethod @req
        } catch {
            $status = $null
            if ($_.Exception.PSObject.Properties['Response'] -and $_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode }
            if ($status -eq 409) { return $null }
            $detail = if ($_.ErrorDetails) { $_.ErrorDetails.Message } else { '' }
            if ($i -ge $Retries) { throw "$Method $uri failed ($status): $detail $($_.Exception.Message)" }
            Write-Warn2 "$Method $Path returned $status; retrying in ${RetryDelay}s ($i/$Retries)"
            Start-Sleep -Seconds $RetryDelay
        }
    }
}

# Splits optional YAML-ish front matter (simple key: value pairs) from a markdown file.
function Read-MarkdownSpec([string]$Path) {
    $text = (Get-Content $Path -Raw).Replace("`r`n", "`n")
    $meta = @{ name = [IO.Path]::GetFileNameWithoutExtension($Path); description = '' }
    if ($text -match '(?s)^---\n(.*?)\n---\n(.*)$') {
        $header = $Matches[1]; $text = $Matches[2]
        foreach ($line in $header -split "`n") {
            if ($line -match '^\s*(\w+)\s*:\s*(.*)$') { $meta[$Matches[1]] = $Matches[2].Trim().Trim('"') }
        }
    }
    $meta.body = $text.Trim()
    return $meta
}

# ------------------------------------------------------- Logs Ingestion API ----

# Posts rows to a DCR stream through the Data Collection Endpoint (caller needs Monitoring Metrics Publisher on the DCR).
function Send-LogsIngestion {
    param(
        [Parameter(Mandatory)][string]$DceEndpoint,
        [Parameter(Mandatory)][string]$DcrImmutableId,
        [Parameter(Mandatory)][string]$Stream,
        [Parameter(Mandatory)][object[]]$Rows,
        [int]$Retries = 4
    )
    $uri = "$($DceEndpoint.TrimEnd('/'))/dataCollectionRules/$DcrImmutableId/streams/${Stream}?api-version=2023-01-01"
    $body = ConvertTo-Json -InputObject @($Rows) -Depth 10 -Compress
    for ($i = 1; $i -le $Retries; $i++) {
        try {
            $token = Get-AzAccessToken 'https://monitor.azure.com'
            Invoke-RestMethod -Method Post -Uri $uri -Body $body -ContentType 'application/json' -Headers @{ Authorization = "Bearer $token" } -TimeoutSec 60 | Out-Null
            return
        } catch {
            $status = $null
            if ($_.Exception.PSObject.Properties['Response'] -and $_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode }
            # 403 right after deployment = role assignment not propagated yet.
            if ($i -ge $Retries -or $status -notin 403, 429, 500, 503) { throw "Logs Ingestion to $Stream failed ($status): $($_.Exception.Message)" }
            Write-Warn2 "Logs Ingestion returned $status; retrying in 30s ($i/$Retries)"
            Start-Sleep -Seconds 30
        }
    }
}

# Runs a KQL query against the lab workspace (customer id / GUID). Returns an array of hashtables.
function Invoke-LawQuery {
    param([Parameter(Mandatory)][string]$WorkspaceId, [Parameter(Mandatory)][string]$Query, [string]$Timespan = 'PT1H')
    $file = New-LabTempFile '.kql'
    try {
        Set-Content -Path $file -Value $Query -Encoding utf8NoBOM -WhatIf:$false -Confirm:$false
        return @(Invoke-Az @('monitor', 'log-analytics', 'query', '--workspace', $WorkspaceId, '--analytics-query', "@$file", '--timespan', $Timespan))
    } finally { Remove-Item $file -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
}

# ------------------------------------------------------------- VM helpers ----

# Runs a bash script on an Azure VM through `az vm run-command invoke` (RunShellScript) and returns stdout.
# stderr is kept in $script:LastRunCommandStderr. Retries while another run command is in progress.
function Invoke-VmRunCommand {
    param(
        [Parameter(Mandatory)][string]$ResourceGroup,
        [Parameter(Mandatory)][string]$VmName,
        [string]$Script,
        [string]$ScriptPath,
        [string[]]$Parameters = @(),
        [int]$Retries = 5
    )
    if ($ScriptPath) { $Script = Get-Content -Path $ScriptPath -Raw }
    if (-not $Script) { throw 'Invoke-VmRunCommand: -Script or -ScriptPath is required' }
    $file = New-LabTempFile '.sh'
    try {
        # Run-command executes the file with /bin/sh (dash); force bash so arrays etc. work.
        $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($Script -replace "`r`n", "`n")))
        [IO.File]::WriteAllText($file, "echo $b64 | base64 -d | bash`n")
        $azArgs = @('vm', 'run-command', 'invoke', '-g', $ResourceGroup, '-n', $VmName, '--command-id', 'RunShellScript', '--scripts', "@$file")
        if ($Parameters.Count) { $azArgs += '--parameters'; $azArgs += $Parameters }
        $result = $null
        for ($i = 1; $i -le $Retries; $i++) {
            $result = Invoke-Az $azArgs -AllowFail
            if ($result) { break }
            if ($i -ge $Retries -or $script:LastAzError -notmatch 'Conflict|in progress|OperationNotAllowed|another operation') {
                throw "Run command on $VmName failed: $script:LastAzError"
            }
            Write-Warn2 "Another run command is in progress on $VmName; retrying in 20s ($i/$Retries)"
            Start-Sleep -Seconds 20
        }
    } finally { Remove-Item $file -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
    $message = (@($result.value) | ForEach-Object { $_['message'] }) -join "`n"
    $stdout = $message; $script:LastRunCommandStderr = ''
    if ($message -match '(?s)\[stdout\]\n?(.*?)\n?\[stderr\]\n?(.*)$') { $stdout = $Matches[1]; $script:LastRunCommandStderr = $Matches[2].Trim() }
    if ($script:LastRunCommandStderr) { Write-Verbose "run-command stderr: $script:LastRunCommandStderr" }
    return $stdout.Trim()
}

function ConvertTo-BashLiteral([string]$Value) { return "'" + ($Value -replace "'", "'\''") + "'" }

# Builds a bash script that calls an API from the on-prem VM with an IMDS token for $Audience.
# Every call prints one line:  ##CALL {"i":1,"status":200,"ms":42,"apim":"East US 2","backend":"eastus2","ip":"10.10.1.5","err":""}
# -ConnectHost: resolve this name on the VM and pin the TLS host ($Url host) to that IP (curl --resolve), so
#               e.g. api-cus.contoso.internal can be tested with the api.contoso.internal certificate.
function New-VmApiCallScript {
    param(
        [Parameter(Mandatory)][string]$Url,
        [string]$Audience,
        [int]$Count = 1,
        [int]$IntervalSeconds = 2,
        [switch]$Anonymous,
        [string]$ConnectHost,
        [string]$ConnectIp,
        [string]$CaPath = '/etc/ssl/lab/ca.pem',
        [int]$TimeoutSeconds = 10
    )
    $uri = [uri]$Url
    $anon = if ($Anonymous -or -not $Audience) { 1 } else { 0 }
    return @"
#!/bin/bash
set -u
URL=$(ConvertTo-BashLiteral $Url)
AUD=$(ConvertTo-BashLiteral ([string]$Audience))
HOSTN=$(ConvertTo-BashLiteral $uri.Host)
CONNECT_HOST=$(ConvertTo-BashLiteral ([string]$ConnectHost))
CONNECT_IP=$(ConvertTo-BashLiteral ([string]$ConnectIp))
CA=$(ConvertTo-BashLiteral $CaPath)
COUNT=$Count; INTERVAL=$IntervalSeconds; ANON=$anon; TMO=$TimeoutSeconds
TOKEN=""
if [ "`$ANON" = "0" ]; then
  TOKEN=`$(curl -s -G -H Metadata:true --data-urlencode "resource=`$AUD" --data-urlencode "api-version=2018-02-01" \
    http://169.254.169.254/metadata/identity/oauth2/token | python3 -c 'import sys,json;print(json.load(sys.stdin).get("access_token",""))' 2>/dev/null)
  [ -z "`$TOKEN" ] && echo "##WARN could not get IMDS token for `$AUD"
fi
if [ -n "`$CONNECT_HOST" ] && [ -z "`$CONNECT_IP" ]; then
  CONNECT_IP=`$(getent hosts "`$CONNECT_HOST" | awk '{print `$1}' | head -1)
  echo "##RESOLVE `$CONNECT_HOST=`$CONNECT_IP"
fi
RESOLVE=()
[ -n "`$CONNECT_IP" ] && RESOLVE=(--resolve "`$HOSTN:443:`$CONNECT_IP")
CAOPT=()
[ -f "`$CA" ] && CAOPT=(--cacert "`$CA")
AUTH=()
[ -n "`$TOKEN" ] && AUTH=(-H "Authorization: Bearer `$TOKEN")
for i in `$(seq 1 `$COUNT); do
  OUT=`$(curl -s -o /dev/null -D - --max-time `$TMO "`${CAOPT[@]}" "`${RESOLVE[@]}" "`${AUTH[@]}" -w '\n##W %{http_code} %{time_total} %{remote_ip}\n' "`$URL" 2>&1)
  RC=`$?
  W=`$(echo "`$OUT" | grep '^##W ' | tail -1)
  CODE=`$(echo "`$W" | awk '{print `$2}'); SECS=`$(echo "`$W" | awk '{print `$3}'); IP=`$(echo "`$W" | awk '{print `$4}')
  MS=`$(awk -v s="`${SECS:-0}" 'BEGIN{printf "%d", s*1000}')
  APIM=`$(echo "`$OUT" | grep -i '^x-apim-region:' | tail -1 | cut -d: -f2- | tr -d '\r"' | sed 's/^ *//;s/ *`$//')
  BACK=`$(echo "`$OUT" | grep -i '^x-backend-region:' | tail -1 | cut -d: -f2- | tr -d '\r"' | sed 's/^ *//;s/ *`$//')
  ERR=""; [ "`$RC" != "0" ] && ERR="curl exit `$RC"
  printf '##CALL {"i":%d,"status":%d,"ms":%d,"apim":"%s","backend":"%s","ip":"%s","err":"%s"}\n' "`$i" "`${CODE:-0}" "`$MS" "`$APIM" "`$BACK" "`$IP" "`$ERR"
  [ "`$i" -lt "`$COUNT" ] && sleep "`$INTERVAL"
done
true
"@
}

# Parses the ##CALL lines printed by New-VmApiCallScript.
function ConvertFrom-VmApiCallOutput([string]$Output) {
    $rows = foreach ($line in ($Output -split "`r?`n")) {
        if ($line -like '##CALL *') {
            try { $line.Substring(7) | ConvertFrom-Json -AsHashtable } catch { Write-Verbose "unparsable: $line" }
        }
    }
    return @($rows | Where-Object { $_ })
}

# Calls an API from the local machine; returns a hashtable shaped like the VM ##CALL rows.
function Invoke-LocalApiCall {
    param([Parameter(Mandatory)][string]$Url, [string]$Token, [int]$TimeoutSec = 20)
    $headers = @{}
    if ($Token) { $headers.Authorization = "Bearer $Token" }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $r = Invoke-WebRequest -Uri $Url -Headers $headers -TimeoutSec $TimeoutSec -SkipHttpErrorCheck -UseBasicParsing
        $sw.Stop()
        $h = { param($n) if ($r.Headers.ContainsKey($n)) { ($r.Headers[$n] -join ',') } else { '' } }
        return @{ status = [int]$r.StatusCode; ms = [int]$sw.ElapsedMilliseconds; apim = (& $h 'x-apim-region'); backend = (& $h 'x-backend-region'); ip = ''; err = '' }
    } catch {
        $sw.Stop()
        return @{ status = 0; ms = [int]$sw.ElapsedMilliseconds; apim = ''; backend = ''; ip = ''; err = $_.Exception.Message }
    }
}

# Client-credentials token for the orders-client app (secret read from terraform, never stored).
function Get-ClientCredentialsToken {
    param([Parameter(Mandatory)][string]$TenantId, [Parameter(Mandatory)][string]$ClientId, [Parameter(Mandatory)][string]$Audience, [string]$ClientSecret)
    if (-not $ClientSecret) { $ClientSecret = Get-TfSecretOutput 'client_app_secret' }
    $body = @{ grant_type = 'client_credentials'; client_id = $ClientId; client_secret = $ClientSecret; scope = "$($Audience.TrimEnd('/'))/.default" }
    $r = Invoke-RestMethod -Method Post -Uri "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token" -Body $body -ContentType 'application/x-www-form-urlencoded' -TimeoutSec 30
    return $r.access_token
}

# Resource ID helpers (resource names come from the Terraform output contract).
function Get-LabResourceId([string]$ResourceGroup, [string]$Provider, [string]$Name) {
    return "/subscriptions/$(Get-LabSubscriptionId)/resourceGroups/$ResourceGroup/providers/$Provider/$Name"
}

# Summary of ApiProbe_CL over the last N minutes, per Target. RegionalFail = no answer from the backend
# (connection failure, or a gateway-generated 5xx without x-app-version); app 4xx/5xx are not regional.
function Get-ProbeSummary([hashtable]$Outputs, [int]$Minutes = 10) {
    $q = @"
ApiProbe_CL
| where TimeGenerated > ago(${Minutes}m)
| summarize Total = count(), Ok = countif(Status == 200), Failed = countif(Status != 200),
            RegionalFail = countif(Status == 0 or (Status >= 500 and isempty(AppVersion))),
            arg_max(TimeGenerated, Status, ApimRegion, BackendRegion, ResolvedIp) by Target
| project Target, Total, Ok, Failed, RegionalFail, LastSeen = TimeGenerated, LastStatus = Status, ApimRegion, BackendRegion, ResolvedIp
"@
    return Invoke-LawQuery -WorkspaceId (Get-RequiredOutput $Outputs 'law_customer_id') -Query $q -Timespan 'PT1H'
}
