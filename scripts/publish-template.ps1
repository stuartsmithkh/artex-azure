#Requires -Version 7.0

<#
.SYNOPSIS
    Regenerate the compiled ARM template (infra/main.json) and publish it as
    the rolling GitHub release asset kept for provenance (D-30, D-43).

.DESCRIPTION
    Human path for the same job .github/workflows/publish-template.yml does
    automatically on every push to main that touches infra/main.bicep or
    infra/cloud-init.yml (both are template inputs):

      1. Verifies az, gh, and git are present and gh is authenticated.
      2. Resolves the repository slug from `git remote get-url origin`
         (or -Repo owner/name).
      3. Pins Bicep to v0.49.2 (the CI pin) and compiles infra/main.bicep ->
         infra/main.json IN PLACE with `az bicep build` (pure offline
         compilation - no Azure login, no subscription access), then
         sanity-checks it is a real ARM template.
      4. Creates the rolling release tagged `template` if missing, then
         uploads infra/main.json with --clobber (idempotent). This release is
         a PROVENANCE copy only; the README "Deploy to Azure" button reads the
         committed infra/main.json from raw.githubusercontent.com (D-43).

    Bicep remains the single source of truth; infra/main.json is generated and
    is never edited by hand. After this script runs you must commit and push
    infra/main.json for the button to serve the new template - the release
    asset alone is not what the button fetches.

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

# Must match .github/workflows/publish-template.yml so local regeneration is
# byte-identical to CI (same compiler stamp and templateHash).
$BicepVersion = 'v0.49.2'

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

# ── 3. Compile + sanity-check (in place, committed location) ─────────────────
$repoRoot = git rev-parse --show-toplevel
if ($LASTEXITCODE -ne 0) { Stop-Script "Not inside a git repository." }
$bicepFile = Join-Path $repoRoot 'infra/main.bicep'
$outFile   = Join-Path $repoRoot 'infra/main.json'
if (-not (Test-Path $bicepFile)) { Stop-Script "Missing $bicepFile." }

Write-Host "Pinning Bicep to $BicepVersion (matches CI) ..."
& az bicep install --version $BicepVersion
if ($LASTEXITCODE -ne 0) { Stop-Script "'az bicep install --version $BicepVersion' failed." }

Write-Host "Compiling $bicepFile -> $outFile ..."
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

# ── 4. Rolling release 'template' (provenance copy) ──────────────────────────
& gh release view template --repo $Repo *> $null
if ($LASTEXITCODE -ne 0) {
    Write-Host "Creating rolling release 'template' ..."
    & gh release create template --repo $Repo `
        --title 'ARM template (generated)' `
        --notes 'Provenance copy of infra/main.json, generated from infra/main.bicep by scripts/publish-template.ps1 / .github/workflows/publish-template.yml. Do not edit - regenerate (D-30). The README Deploy to Azure button fetches the committed infra/main.json via raw.githubusercontent.com (release assets lack the CORS headers the portal needs - D-43).'
    if ($LASTEXITCODE -ne 0) { Stop-Script "'gh release create' failed." }
}

Write-Host "Uploading infra/main.json to release 'template' (clobber) ..."
& gh release upload template $outFile --repo $Repo --clobber
if ($LASTEXITCODE -ne 0) { Stop-Script "'gh release upload' failed." }

# ── 5. Report ────────────────────────────────────────────────────────────────
# The README button is pinned to the 'main' branch, so report that exact URL
# (not the current branch, which may be detached or a feature branch).
$rawUrl = "https://raw.githubusercontent.com/$Repo/main/infra/main.json"
$assetUrl = "https://github.com/$Repo/releases/download/template/main.json"
Write-Host ""
Write-Host "Release (provenance) copy: $assetUrl" -ForegroundColor Green
Write-Host "Button fetches (URL-encoded):"
Write-Host ([uri]::EscapeDataString($rawUrl))
Write-Host ""
Write-Host "NEXT STEP - the button reads the COMMITTED file, not the release:" -ForegroundColor Yellow
Write-Host "  git add infra/main.json && git commit && git push"
Write-Host "Until that is pushed, raw.githubusercontent.com still serves the old template."
