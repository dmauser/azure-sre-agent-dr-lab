#Requires -Version 7.2
<#
.SYNOPSIS
  Builds the Scenario Controller image and rolls it out to its Container App.

.DESCRIPTION
  Terraform (infra\terraform\controller.tf) owns every controller resource: resource group, ACR,
  Container Apps environment, the app (with its settings, identity and Entra sign-in) and RBAC.
  It starts the app on a public placeholder image; this script owns the image:

  1. npm ci + npm run build for apps\scenario-controller\backend and \frontend.
  2. Stages .build\controller (Dockerfile, package.json/lock, backend dist, frontend dist as public\).
  3. Hashes the staged content -> image tag (unchanged code = no rebuild, no new revision).
  4. az acr build in the controller ACR (no local Docker needed).
  5. az containerapp update --image, then waits for /healthz on the new revision.

  Called by scripts\deploy.ps1 after terraform apply. Re-run it on its own after changing the app.

.PARAMETER SubscriptionId
  Lab subscription. Defaults to the one in .lab-state.json.
.PARAMETER Force
  Build and roll out even if the image tag already exists.

.EXAMPLE
  ./scripts/deploy-controller.ps1
#>
[CmdletBinding()]
param(
    [string]$SubscriptionId,
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\lib\common.ps1"
if ($SubscriptionId) { Set-LabSubscription $SubscriptionId }

$o = Get-TfOutputs -Refresh
$app = $o['controller_app_name']
if (-not $app) { Write-Warn2 'Scenario Controller not deployed (deploy_controller = false); nothing to build.'; return }
$rg = Get-RequiredOutput $o 'controller_rg'
$acr = Get-RequiredOutput $o 'controller_acr_name'
$url = Get-RequiredOutput $o 'controller_url'
if (-not (Get-Command npm -ErrorAction SilentlyContinue)) { throw 'npm not found. Install Node.js 20+ (https://nodejs.org) to build the Scenario Controller.' }

$src = Join-Path $script:RepoRoot 'apps\scenario-controller'
$stage = Join-Path $script:BuildDir 'controller'

function Invoke-Npm([string]$Dir, [string[]]$NpmArgs) {
    Push-Location $Dir
    try {
        & npm @NpmArgs --no-audit --no-fund 2>&1 | ForEach-Object { Write-Verbose "$_" }
        if ($LASTEXITCODE) { throw "npm $($NpmArgs -join ' ') failed in $Dir (exit $LASTEXITCODE)" }
    } finally { Pop-Location }
}

Write-Step 'Building the Scenario Controller (backend + frontend)'
foreach ($part in 'backend', 'frontend') {
    $dir = Join-Path $src $part
    Invoke-Npm $dir @('ci')
    Invoke-Npm $dir @('run', 'build')
    Write-Ok "$part built"
}

Write-Step "Staging $stage"
if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
New-Item -ItemType Directory -Path $stage | Out-Null
Copy-Item (Join-Path $src 'Dockerfile') $stage
Copy-Item (Join-Path $src 'backend\package.json'), (Join-Path $src 'backend\package-lock.json') $stage
Copy-Item (Join-Path $src 'backend\dist') (Join-Path $stage 'dist') -Recurse
Copy-Item (Join-Path $src 'frontend\dist') (Join-Path $stage 'public') -Recurse
Get-ChildItem (Join-Path $stage 'dist') -Filter '*.map' -Recurse | Remove-Item

# Content hash of the staged files = image tag (stable across machines; ignores timestamps).
$sha = [System.Security.Cryptography.SHA256]::Create()
$files = Get-ChildItem $stage -Recurse -File | Sort-Object { $_.FullName.Substring($stage.Length).Replace('\', '/') }
$buf = [System.IO.MemoryStream]::new()
foreach ($f in $files) {
    $rel = [System.Text.Encoding]::UTF8.GetBytes($f.FullName.Substring($stage.Length).Replace('\', '/'))
    $buf.Write($rel, 0, $rel.Length)
    $bytes = [System.IO.File]::ReadAllBytes($f.FullName)
    $buf.Write($bytes, 0, $bytes.Length)
}
$tag = ([System.BitConverter]::ToString($sha.ComputeHash($buf.ToArray())) -replace '-', '').Substring(0, 12).ToLower()
$loginServer = "$acr.azurecr.io"
$image = "$loginServer/scenario-controller:$tag"
Write-Ok "image $image ($($files.Count) files)"

$current = Invoke-Az @('containerapp', 'show', '-g', $rg, '-n', $app, '--query', 'properties.template.containers[0].image', '-o', 'tsv') -Raw
$exists = Invoke-Az @('acr', 'repository', 'show-tags', '-n', $acr, '--repository', 'scenario-controller', '-o', 'tsv') -Raw -AllowFail
$tagExists = $exists -and (($exists -split "`n") -contains $tag)

if ($tagExists -and -not $Force) {
    Write-Ok "tag $tag already in $acr; skipping build"
} else {
    Write-Step "az acr build in $acr (cloud build, ~2 min)"
    Invoke-Az @('acr', 'build', '-r', $acr, '-t', "scenario-controller:$tag", '-t', 'scenario-controller:latest', '--no-logs', $stage) -Raw | Out-Null
    Write-Ok "pushed $image"
}

if ($current -eq $image -and -not $Force) {
    Write-Ok "$app already runs $image"
} else {
    Write-Step "Rolling out $image to $app"
    Invoke-Az @('containerapp', 'update', '-g', $rg, '-n', $app, '--image', $image, '--query', 'properties.latestRevisionName', '-o', 'tsv') -Raw | Out-Null
    Write-Ok 'new revision requested'
}

Write-Step 'Waiting for /healthz'
$deadline = (Get-Date).AddMinutes(5)
$healthy = $false
while ((Get-Date) -lt $deadline) {
    try {
        $h = Invoke-RestMethod -Uri "$url/healthz" -TimeoutSec 10
        if ($h -isnot [string] -and $h.ok) { $healthy = $true; break }
    } catch { Write-Verbose "healthz: $($_.Exception.Message)" }
    Start-Sleep -Seconds 10
}
if ($healthy) { Write-Ok "$url/healthz is up" } else { Write-Warn2 "$url/healthz not healthy after 5 min; see docs/CONTROLLER.md#troubleshooting" }
Write-Host "  Scenario Controller : $url  (Entra sign-in)"
