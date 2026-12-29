#Requires -Version 7.0

<#
.SYNOPSIS
    Provision or update the ARTEX Azure infrastructure (D-05, D-08).

.DESCRIPTION
    Thin operator-side wrapper around the Azure CLI for the single infra
    template (infra/main.bicep). This is the primary deployment path; the
    README "Deploy to Azure" portal button runs the same template (D-30).
    There is no CI deployment path - see D-33 and docs/RUNBOOK.md section 1.5.

    What it does, in order:
      1. Verifies the Azure CLI is present and you are logged in.
      2. Reads the committed, non-secret defaults from infra/main.bicepparam
         (prefix, location) to derive the resource-group name and region.
      3. Supplies the SSH public key at deploy time from $env:ARTEX_SSH_PUBKEY
         (or an interactive prompt). The key is NEVER written into the repo and
         is NEVER committed (D-06); main.bicepparam deliberately omits it.
      4. Creates the resource group idempotently (first deploy only).
      5. Builds a temporary .bicepparam (the committed defaults + the key)
         beside main.bicep, runs `az deployment group what-if` (default) or
         `... create`, then deletes the temp file immediately.

    This script never generates or touches secrets (that is
    scripts/setup-secrets.ps1) and never touches the ARTEX app itself (that is
    /srv/artex/deploy.sh on the VM).

.PARAMETER Action
    'what-if' (default) runs a non-mutating change analysis.
    'apply' runs the real deployment.

.PARAMETER Subscription
    Optional. Passed through to `az` as --subscription on every call, so you do
    not have to `az account set` globally. Defaults to your current subscription.

.PARAMETER ResourceGroup
    Optional override for the target resource group. Defaults to '<prefix>-rg',
    where <prefix> is read from infra/main.bicepparam.

.EXAMPLE
    pwsh scripts/deploy-azure.ps1
    # what-if against the current subscription and default resource group

.EXAMPLE
    pwsh scripts/deploy-azure.ps1 -Action apply -Subscription 'MySub'
    # real deployment against a named subscription

.NOTES
    Requires the Azure CLI ('az') on PATH and an authenticated session
    ('az login'). Offline template validation is a separate step:
    `az bicep build --file infra/main.bicep`.
#>

[CmdletBinding()]
param(
    [ValidateSet('what-if', 'apply')]
    [string] $Action = 'what-if',

    [string] $Subscription,

    [string] $ResourceGroup
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-Step { param([string]$Message) Write-Host "==> $Message" }
function Write-Ok   { param([string]$Message) Write-Host "    $Message" -ForegroundColor Green }

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
$repoRoot     = Split-Path -Parent $PSScriptRoot
$infraDir     = Join-Path $repoRoot 'infra'
$templateFile = Join-Path $infraDir 'main.bicep'
$paramsFile   = Join-Path $infraDir 'main.bicepparam'

if (-not (Test-Path -LiteralPath $templateFile)) { throw "Template not found: $templateFile" }
if (-not (Test-Path -LiteralPath $paramsFile))   { throw "Parameters file not found: $paramsFile" }

if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw "Azure CLI ('az') was not found on PATH. Install it, then run 'az login'."
}

# Confirm we are authenticated before doing any work (clear, early error).
& az account show --output none 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) {
    throw "Not authenticated to Azure. Run 'az login' (and 'az account set' if you have several subscriptions) first."
}

# ---------------------------------------------------------------------------
# Read the non-secret defaults we need from the committed params file.
# Only 'prefix' (-> resource-group name) and 'location' are read here; every
# other value reaches Azure through the params file itself at deploy time.
# ---------------------------------------------------------------------------
$paramsContent = Get-Content -LiteralPath $paramsFile -Raw

function Get-BicepParamValue {
    param(
        [Parameter(Mandatory)] [string] $Content,
        [Parameter(Mandatory)] [string] $Name
    )
    # Match a  param <Name> = <value>  line and capture the value expression.
    $m = [regex]::Match($Content, "(?m)^\s*param\s+$([regex]::Escape($Name))\s*=\s*(.+?)\s*$")
    if (-not $m.Success) { return $null }
    $raw = $m.Groups[1].Value.Trim()
    # Strip a single-quoted string wrapper, if present.
    if ($raw.Length -ge 2 -and $raw[0] -eq "'" -and $raw[-1] -eq "'") {
        return $raw.Substring(1, $raw.Length - 2)
    }
    return $raw
}

$prefix         = Get-BicepParamValue -Content $paramsContent -Name 'prefix'
$location       = Get-BicepParamValue -Content $paramsContent -Name 'location'
$resourceSuffix = Get-BicepParamValue -Content $paramsContent -Name 'resourceSuffix'

if ([string]::IsNullOrWhiteSpace($prefix))         { throw "Could not read 'prefix' from $paramsFile" }
# Same naming rules as resourceSuffix: the prefix is embedded in globally-unique
# storage / Key Vault / Foundry names (lowercase alphanumeric). Fail fast with a
# clear message instead of a cryptic Azure name error at deploy time.
if ($prefix -cnotmatch '^[a-z0-9]{1,15}$') {
    throw "prefix '$prefix' is invalid: it must be 1-15 lowercase letters/digits, because it is embedded in globally-unique Azure resource names. Fix it in $paramsFile."
}
if ([string]::IsNullOrWhiteSpace($location))       { throw "Could not read 'location' from $paramsFile" }
if ([string]::IsNullOrWhiteSpace($resourceSuffix)) { throw "Could not read 'resourceSuffix' from $paramsFile" }
# D-28: the suffix is appended to globally-unique Azure resource names (storage,
# Key Vault, Foundry). Bicep enforces only the length (no regex parameter
# decorator exists), so validate the character set here — a bad value then fails
# fast with a clear message instead of a cryptic Azure deploy-time name error.
# -cnotmatch (case-SENSITIVE) is deliberate: PowerShell's -notmatch is
# case-insensitive by default and would wrongly accept 'ARTX', which the
# storage-account name (lowercase-only) would then reject at deploy time.
if ($resourceSuffix -cnotmatch '^[a-z0-9]{1,15}$') {
    throw "resourceSuffix '$resourceSuffix' is invalid: it must be 1-15 lowercase letters/digits (no hyphens, no uppercase), because it is appended to globally-unique Azure resource names (D-28). Fix it in $paramsFile."
}

if ([string]::IsNullOrWhiteSpace($ResourceGroup)) { $ResourceGroup = "$prefix-rg" }

Write-Step 'Target'
Write-Ok "Resource group : $ResourceGroup"
Write-Ok "Location       : $location"
Write-Ok "Resource suffix: $resourceSuffix"
Write-Ok "Action         : $Action"
if ($Subscription) { Write-Ok "Subscription   : $Subscription" }

# ---------------------------------------------------------------------------
# SSH public key — supplied at deploy time, never committed (D-06).
# ---------------------------------------------------------------------------
$sshKey = $env:ARTEX_SSH_PUBKEY
if ([string]::IsNullOrWhiteSpace($sshKey)) {
    Write-Warning 'ARTEX_SSH_PUBKEY is not set in the environment; prompting instead.'
    $sshKey = Read-Host -Prompt 'Paste the SSH PUBLIC key to authorize for user "artex"'
}
$sshKey = ("$sshKey").Trim()
if ([string]::IsNullOrWhiteSpace($sshKey)) {
    throw 'No SSH public key provided. Set $env:ARTEX_SSH_PUBKEY or paste a key at the prompt.'
}
if ($sshKey -notmatch '^(ssh-(rsa|ed25519|dss)\s|ecdsa-)') {
    throw 'The value does not look like an SSH public key (expected ssh-rsa / ssh-ed25519 / ecdsa-...). Refusing to deploy.'
}

# ---------------------------------------------------------------------------
# Create the resource group if it does not exist yet (idempotent; D-05).
# ---------------------------------------------------------------------------
Write-Step 'Ensuring the resource group exists'
$rgArgs = @('group', 'show', '--name', $ResourceGroup, '--output', 'none')
if ($Subscription) { $rgArgs += @('--subscription', $Subscription) }
& az @rgArgs 2>$null | Out-Null
if ($LASTEXITCODE -eq 0) {
    Write-Ok "Resource group '$ResourceGroup' already exists."
} else {
    $createArgs = @('group', 'create', '--name', $ResourceGroup, '--location', $location, '--output', 'none')
    if ($Subscription) { $createArgs += @('--subscription', $Subscription) }
    & az @createArgs
    if ($LASTEXITCODE -ne 0) { throw "Failed to create resource group '$ResourceGroup'." }
    Write-Ok "Created resource group '$ResourceGroup' in $location."
}

# ---------------------------------------------------------------------------
# Ensure the custom "Storage Backup Writer" role DEFINITION exists.
#
# This is a SUBSCRIPTION-scoped resource, so it cannot be declared in
# infra/main.bicep: that file is targetScope = 'resourceGroup', and Bicep
# rejects `scope: subscription()` inside it (BCP139). The template therefore
# references the definition by its fixed GUID and this script creates it
# idempotently before deploying.
#
# Role: upload/read/list blobs on the backup container, NO delete — a compromised
# VM cannot destroy its own backups (D-16). Expiry is the container lifecycle
# policy's job. Because the definition lives at subscription scope it also
# survives `az group delete`, so re-creating it on a later deploy is a no-op.
# ---------------------------------------------------------------------------
Write-Step 'Ensuring the Storage Backup Writer role definition exists'
$backupWriterRoleId = '7d9f8a2e-4b6c-4e1a-9c3d-5f8e2a6b9c10'
# Resolve the subscription ID for the REST call below (az rest needs the id in
# the URI; -Subscription may be a name or empty).
$subId = if ($Subscription) {
    ((& az account show --subscription $Subscription --query 'id' -o tsv 2>$null) -as [string])
} else {
    ((& az account show --query 'id' -o tsv 2>$null) -as [string])
}
if ([string]::IsNullOrWhiteSpace($subId)) { throw 'Could not resolve the subscription id.' }
# 'az role definition show' requires BOTH --scope and --name (usage error otherwise);
# without --scope the check below always failed and reported "Created" on every run.
$rdArgs = @('role', 'definition', 'show', '--scope', "/subscriptions/$subId", '--name', $backupWriterRoleId, '--output', 'none')
& az @rdArgs 2>$null | Out-Null
if ($LASTEXITCODE -eq 0) {
    Write-Ok "Role definition 'ARTEX Storage Backup Writer' already exists."
} else {
    # NOTE: 'az role definition create' takes no --name and generates a RANDOM
    # role id, so it cannot pin the fixed GUID that main.bicep's role assignment
    # references (found in the first live what-if, 2026). A PUT to the ARM REST
    # API with the GUID in the URI is the supported way to create a role
    # definition with a chosen id. The body must be wrapped in "properties"
    # (the ARM resource schema); the flat form is what the CLI builds internally.
    $rdJson = @'
{
  "properties": {
    "roleName": "ARTEX Storage Backup Writer",
    "description": "Upload/read/list blobs on the ARTEX backup container. No delete - a compromised VM cannot destroy its own backups (D-16).",
    "assignableScopes": [ "__SUBSCRIPTION_ID__" ],
    "permissions": [
      {
        "actions": [],
        "notActions": [],
        "dataActions": [
          "Microsoft.Storage/storageAccounts/blobServices/containers/blobs/read",
          "Microsoft.Storage/storageAccounts/blobServices/containers/blobs/write"
        ],
        "notDataActions": []
      }
    ]
  }
}
'@
    $rdJson = $rdJson.Replace('__SUBSCRIPTION_ID__', "/subscriptions/$subId")
    $rdTemp = Join-Path ([System.IO.Path]::GetTempPath()) ('.artex-role-' + [guid]::NewGuid().ToString('N') + '.json')
    try {
        [System.IO.File]::WriteAllText($rdTemp, $rdJson, (New-Object System.Text.UTF8Encoding($false)))
        $rdUri = 'https://management.azure.com/subscriptions/{0}/providers/Microsoft.Authorization/roleDefinitions/{1}?api-version=2022-04-01' -f $subId, $backupWriterRoleId
        $rdCreateArgs = @('rest', '--method', 'put', '--uri', $rdUri, '--body', "@$rdTemp", '--output', 'none')
        & az @rdCreateArgs
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to create the 'ARTEX Storage Backup Writer' role definition. Creating custom roles requires the User Access Administrator or Contributor role with role-assignment rights on the subscription."
        }
        Write-Ok "Created role definition 'ARTEX Storage Backup Writer' ($backupWriterRoleId)."
    } finally {
        if (Test-Path -LiteralPath $rdTemp) { Remove-Item -LiteralPath $rdTemp -Force }
    }
}

# ---------------------------------------------------------------------------
# Build the temporary params file: the committed non-secret defaults PLUS the
# SSH public key. The committed file must never contain the key (D-06), so we
# concatenate it here and delete the result as soon as the deployment returns.
# The temp file lives beside main.bicep so its `using 'main.bicep'` resolves.
# ---------------------------------------------------------------------------
$azSubcommand = if ($Action -eq 'apply') { 'create' } else { 'what-if' }
$tempParams   = Join-Path $infraDir ('.deploy-' + [guid]::NewGuid().ToString('N') + '.bicepparam')

try {
    $keyLine     = "param sshPublicKey = '" + $sshKey.Replace("'", "\'") + "'"
    $tempContent = $paramsContent.TrimEnd() + "`n" + $keyLine + "`n"
    Set-Content -LiteralPath $tempParams -Value $tempContent -Encoding utf8NoBOM -NoNewline

    # `--parameters` with a .bicepparam may only be passed once (az restriction),
    # which is exactly why the key is folded into the temp file rather than added
    # as a second --parameters argument.
    $deployArgs = @(
        'deployment', 'group', $azSubcommand,
        '--resource-group', $ResourceGroup,
        '--template-file',  $templateFile,
        '--parameters',     $tempParams
    )
    if ($Subscription) { $deployArgs += @('--subscription', $Subscription) }

    Write-Step "Running: az deployment group $azSubcommand"
    & az @deployArgs
    if ($LASTEXITCODE -ne 0) {
        throw "az deployment group $azSubcommand failed (exit code $LASTEXITCODE)."
    }
    Write-Ok "az deployment group $azSubcommand completed."
}
finally {
    # The temp params file holds the SSH public key — delete it immediately,
    # whether the deployment succeeded, failed, or threw.
    if (Test-Path -LiteralPath $tempParams) {
        Remove-Item -LiteralPath $tempParams -Force
        Write-Ok 'Removed temporary params file.'
    }
}
