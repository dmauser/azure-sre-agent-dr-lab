#Requires -Version 7.2
# -----------------------------------------------------------------------------
# Shared DR runbook helpers for failover.ps1 / failback.ps1 / validate.ps1 / reset-lab.ps1.
# Dot-source after lib\common.ps1:  . "$PSScriptRoot\lib\runbook.ps1"
# -----------------------------------------------------------------------------

$script:RunbookLog = [System.Collections.Generic.List[object]]::new()

# Timestamped runbook log line (also kept in memory for the summary written to .lab-state.json).
function Write-RunbookLog {
    param([string]$Step, [string]$Message, [ValidateSet('info', 'ok', 'warn', 'fail')][string]$Level = 'info')
    $ts = (Get-Date).ToUniversalTime()
    $color = @{ info = 'Gray'; ok = 'Green'; warn = 'Yellow'; fail = 'Red' }[$Level]
    Write-Host ("[{0:HH:mm:ss}Z] [{1}] {2}" -f $ts, $Step, $Message) -ForegroundColor $color
    $script:RunbookLog.Add([ordered]@{ time = $ts.ToString('o'); step = $Step; level = $Level; message = $Message })
}

function Get-ZoneName([hashtable]$O) {
    if ($O['dns_zone_name']) { return $O['dns_zone_name'] }
    return (($O['api_hostname'] -split '\.', 2)[1])
}

function Get-RecordName([hashtable]$O) {
    if ($O['dns_record_name']) { return $O['dns_record_name'] }
    return (($O['api_hostname'] -split '\.', 2)[0])
}

function Get-DnsRecordIp([hashtable]$O, [string]$Name) {
    if (-not $Name) { $Name = Get-RecordName $O }
    return Invoke-Az @('network', 'private-dns', 'record-set', 'a', 'show', '-g', $O['rg_global'], '-z', (Get-ZoneName $O), '-n', $Name,
        '--query', 'aRecords[0].ipv4Address', '-o', 'tsv') -Raw
}

# Updates (never deletes) the A record - the same command the SRE Agent runs.
function Set-DnsRecordIp([hashtable]$O, [string]$Ip) {
    Invoke-Az @('network', 'private-dns', 'record-set', 'a', 'update', '-g', $O['rg_global'], '-z', (Get-ZoneName $O), '-n', (Get-RecordName $O),
        '--set', "aRecords[0].ipv4Address=$Ip") | Out-Null
}

function Get-AcaStatus([string]$ResourceGroup, [string]$App) {
    return Invoke-Az @('containerapp', 'show', '-g', $ResourceGroup, '-n', $App, '--query',
        '{prov:properties.provisioningState,running:properties.runningStatus,min:properties.template.scale.minReplicas,max:properties.template.scale.maxReplicas,revision:properties.latestReadyRevisionName}')
}

function Get-AcaRunningReplicas([string]$ResourceGroup, [string]$App) {
    $r = Invoke-Az @('containerapp', 'replica', 'list', '-g', $ResourceGroup, '-n', $App) -AllowFail
    return @(@($r) | Where-Object { $_ -and $_['properties'] -and $_['properties']['runningState'] -eq 'Running' }).Count
}

function Set-AcaMinReplicas([string]$ResourceGroup, [string]$App, [int]$Min) {
    Invoke-Az @('containerapp', 'update', '-g', $ResourceGroup, '-n', $App, '--min-replicas', "$Min") | Out-Null
}

function Wait-AcaReplicas([string]$ResourceGroup, [string]$App, [int]$TimeoutSeconds = 300) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        $n = Get-AcaRunningReplicas $ResourceGroup $App
        if ($n -ge 1) { return $n }
        Start-Sleep -Seconds 10
    } while ((Get-Date) -lt $deadline)
    return 0
}

function Get-AfdResourceGroup([hashtable]$O) {
    $s = Get-LabState
    if ($s['afdResourceGroup']) { return $s['afdResourceGroup'] }
    return $O['rg_global']
}

function Get-AfdOrigins([hashtable]$O) {
    if (-not $O['frontdoor_profile_name']) { return @() }
    $og = if ($O['frontdoor_origin_group_name']) { $O['frontdoor_origin_group_name'] } else { 'og-apim' }
    return @(Invoke-Az @('afd', 'origin', 'list', '-g', (Get-AfdResourceGroup $O), '--profile-name', $O['frontdoor_profile_name'], '--origin-group-name', $og,
            '--query', '[].{name:name,priority:priority,enabledState:enabledState,host:hostName}') -AllowFail)
}

function Set-AfdOriginState([hashtable]$O, [string]$Origin, [ValidateSet('Enabled', 'Disabled')][string]$State) {
    $og = if ($O['frontdoor_origin_group_name']) { $O['frontdoor_origin_group_name'] } else { 'og-apim' }
    Invoke-Az @('afd', 'origin', 'update', '-g', (Get-AfdResourceGroup $O), '--profile-name', $O['frontdoor_profile_name'], '--origin-group-name', $og,
        '--origin-name', $Origin, '--enabled-state', $State) | Out-Null
}

# Average OriginHealthPercentage per origin over the last 15 minutes (Front Door metric).
function Get-AfdOriginHealth([hashtable]$O) {
    if (-not $O['frontdoor_profile_name']) { return @{} }
    $id = Get-LabResourceId (Get-AfdResourceGroup $O) 'Microsoft.Cdn/profiles' $O['frontdoor_profile_name']
    $start = (Get-Date).ToUniversalTime().AddMinutes(-15).ToString('yyyy-MM-ddTHH:mm:ssZ')
    $m = Invoke-Az @('monitor', 'metrics', 'list', '--resource', $id, '--metric', 'OriginHealthPercentage', '--aggregation', 'Average',
        '--interval', 'PT5M', '--start-time', $start, '--filter', "Origin eq '*'") -AllowFail
    $result = @{}
    if (-not $m -or -not $m['value']) { return $result }
    foreach ($ts in @($m['value'][0]['timeseries'])) {
        $name = (@($ts['metadatavalues']) | Select-Object -First 1)
        $label = if ($name) { [string]$name['value'] } else { 'all' }
        $last = @($ts['data'] | Where-Object { $null -ne $_['average'] }) | Select-Object -Last 1
        $result[$label] = if ($last) { [math]::Round([double]$last['average'], 1) } else { $null }
    }
    return $result
}

# Bash snippet: flush caches and wait until $Fqdn resolves to $ExpectedIp on the VM (prints ##DNS lines).
function New-VmDnsWaitScript([string]$Fqdn, [string]$ExpectedIp, [int]$TimeoutSeconds = 150) {
    return @"
#!/bin/bash
FQDN='$Fqdn'; WANT='$ExpectedIp'; END=`$((`$(date +%s) + $TimeoutSeconds))
while :; do
  resolvectl flush-caches 2>/dev/null
  GOT=`$(getent hosts "`$FQDN" | awk '{print `$1}' | head -1)
  [ "`$GOT" = "`$WANT" ] && break
  [ `$(date +%s) -ge `$END ] && break
  sleep 5
done
echo "##DNS `$FQDN=`$GOT"
if command -v dig >/dev/null 2>&1; then echo "##DIG `$(dig +short "`$FQDN" | tr '\n' ' ')"; fi
resolvectl query "`$FQDN" 2>/dev/null | head -3 | sed 's/^/##RESOLVECTL /'
"@
}

function Get-VmLineValue([string]$Output, [string]$Tag) {
    $line = ($Output -split "`r?`n" | Where-Object { $_ -like "##$Tag *" } | Select-Object -Last 1)
    if (-not $line) { return '' }
    return $line.Substring($Tag.Length + 3).Trim()
}

function Save-RunbookSummary([string]$Key, [hashtable]$Summary) {
    $Summary['log'] = @($script:RunbookLog)
    Update-LabState @{ $Key = $Summary } | Out-Null
}
