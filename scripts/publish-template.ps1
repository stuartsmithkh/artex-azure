#Requires -Version 7.0

<#
.SYNOPSIS
    Publish the compiled ARM template as the rolling GitHub release asset
    consumed by the README "Deploy to Azure" button (D-30).

.DESCRIPTION
    Human path for the same job .github/workflows/publish-template.yml does
    automatically on every push to main that touches infra/main.bicep or
    infra/cloud-init.yml (both are template inputs):

      1. Verifies az, gh, and git are present and gh is authenticated.
      2. Resolves the repository slug from `git remote get-url origin`
         (or -Repo owner/name).
      3. Compiles infra/main.bicep -> main.json with `az bicep build`
         (pure offline compilation - no Azure login, no subscription access)
         into a temp file, and sanity-checks it is a real ARM template.
      4. Creates the rolling release tagged `template` if missing, then
         uploads main.json with --clobber (idempotent: re-running just
         replaces the asset).

    Bicep remains the single source of truth; main.json is generated and is
    never committed (gitignored). The button URL only resolves for anonymous
    portal fetches once the repository is PUBLIC.

.EXAMPLE
    pwsh scripts/publish-template.ps1

.EXAMPLE
    pwsh scripts/publish-template.ps1 -Repo someone/artex-azure
#>

[CmdletBinding()]
param(
    # Repository slug (owner/name). Default: derived from the origin remote.
    [string]$Repo
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Stop-Script([string]$Message) {
    Write-Host "ERROR: $Message" -ForegroundColor Red
    exit 1
}

# ── 1. Prerequisites ─────────────────────────────────────────────────────────
foreach ($tool in 'az', 'gh', 'git') {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
        Stop-Script "$tool not found on PATH. Install it and retry."
    }
}

$authJson = & gh auth status 2>&1
if ($LASTEXITCODE -ne 0) {
    Stop-Script "gh is not authenticated. Run 'gh auth login' first.`n$authJson"
}

# ── 2. Repository slug ───────────────────────────────────────────────────────
if (-not $Repo) {
    $remote = & git remote get-url origin 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $remote) {
        Stop-Script "No 'origin' remote found. Pass -Repo owner/name explicitly."
    }
    # Accepts https://github.com/owner/name(.git) and git@github.com:owner/name(.git)
    if ($remote -match 'github\.com[/:](?<owner>[^/]+)/(?<name>[^/]+?)(\.git)?$') {
        $Repo = "$($Matches.owner)/$($Matches.name)"
    }
    else {
        Stop-Script "Could not parse owner/name from remote '$remote'. Pass -Repo owner/name explicitly."
    }
}
Write-Host "Repository: $Repo"

# ── 3. Compile + sanity-check ────────────────────────────────────────────────
$repoRoot = git rev-parse --show-toplevel
if ($LASTEXITCODE -ne 0) { Stop-Script "Not inside a git repository." }
$bicepFile = Join-Path $repoRoot 'infra/main.bicep'
if (-not (Test-Path $bicepFile)) { Stop-Script "Missing $bicepFile." }

$tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ("artex-template-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmpDir | Out-Null
try {
    $outFile = Join-Path $tmpDir 'main.json'
    Write-Host "Compiling $bicepFile ..."
    & az bicep build --file $bicepFile --outfile $outFile
    if ($LASTEXITCODE -ne 0) { Stop-Script "'az bicep build' failed (see output above)." }

    $tpl = Get-Content $outFile -Raw | ConvertFrom-Json
    $schemaProp = $tpl.PSObject.Properties['$schema']
    if (-not $schemaProp -or $schemaProp.Value -notlike '*deploymentTemplate.json*') {
        Stop-Script "Output does not look like an ARM deployment template ($($schemaProp.Value))."
    }
    $resCount = if ($tpl.PSObject.Properties['resources']) { @($tpl.resources).Count } else { 0 }
    $paramCount = if ($tpl.PSObject.Properties['parameters']) { @($tpl.parameters.PSObject.Properties).Count } else { 0 }
    Write-Host ("ARM template OK: {0} resources, {1} parameters." -f $resCount, $paramCount)

    # ── 4. Rolling release 'template' ────────────────────────────────────────
    & gh release view template --repo $Repo *> $null
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Creating rolling release 'template' ..."
        & gh release create template --repo $Repo `
            --title 'ARM template (generated)' `
            --notes 'Generated from infra/main.bicep by scripts/publish-template.ps1 / .github/workflows/publish-template.yml. Do not edit - regenerate (D-30). Consumed by the README Deploy to Azure button; live once this repository is public.'
        if ($LASTEXITCODE -ne 0) { Stop-Script "'gh release create' failed." }
    }

    Write-Host "Uploading main.json (clobber) ..."
    & gh release upload template $outFile --repo $Repo --clobber
    if ($LASTEXITCODE -ne 0) { Stop-Script "'gh release upload' failed." }

    $assetUrl = "https://github.com/$Repo/releases/download/template/main.json"
    Write-Host ""
    Write-Host "Published: $assetUrl" -ForegroundColor Green
    Write-Host "Portal button target (URL-encoded):"
    Write-Host ([uri]::EscapeDataString($assetUrl))
    Write-Host ""
    Write-Host "Reminder: the button only works for anonymous portal fetches"
    Write-Host "once the repository is public (D-30)."
}
finally {
    Remove-Item $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
}