#Requires -Version 7.0

<#
.SYNOPSIS
    One-time: generate + store the ARTEX secrets in Key Vault and fetch the
    Azure AI Foundry values (D-15, D-19, D-20).

.DESCRIPTION
    Run ONCE after `deploy-azure.ps1 -Action apply` (the vault, the Foundry
    account, and the VM MI's role assignments must already exist).

    It does two things:

      1. Generates the three ARTEX app secrets — artex-pg-password,
         artex-runner-token, artex-secret-key — and stores them in Key Vault.
         A secret is generated ONLY if it is not already present: existing
         values are NEVER regenerated or overwritten (SECURITY.md: "KV values
         are never regenerated"; the script is idempotent). Generation uses
         [System.Security.Cryptography.RandomNumberGenerator] (>= 256 bits),
         never Get-Random.

      2. Fetches the Azure AI Foundry values into the vault (D-20) so
         bootstrap.sh needs no extra arguments:
           - artex-foundry-key       (account key, via `account keys list`)
           - artex-foundry-endpoint  (OpenAI-compatible URL, derived per D-20)
           - artex-foundry-model     (the deployment matching foundryModelName)

    Secret handling (D-19b / SECURITY.md): secret values are NEVER passed as
    CLI arguments (they would leak into process lists and ~/.azure history).
    Each value is written to a 0600 temp file, pushed with
    `az keyvault secret set --file`, and the temp file is deleted immediately.

    Newly created values are printed exactly once so you can copy them into
    your password manager. Key Vault loss = secret loss — this is the only
    off-platform copy that exists (RUNBOOK 1.2).

.PARAMETER Subscription
    Optional. Passed through to `az` as --subscription on every call.

.PARAMETER ResourceGroup
    Optional override for the target resource group. Defaults to '<prefix>-rg'
    from infra/main.bicepparam.

.EXAMPLE
    pwsh scripts/setup-secrets.ps1
    # generate + store any missing secrets in the current subscription

.NOTES
    Requires the Azure CLI ('az'), an authenticated session, and a completed
    infra deployment. Never run this in CI (docs/ARCHITECTURE.md matrix).
#>

[CmdletBinding()]
param(
    [string] $Subscription,

    [string] $ResourceGroup
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-Step { param([string]$Message) Write-Host "==> $Message" }
function Write-Ok   { param([string]$Message) Write-Host "    $Message" -ForegroundColor Green }

# ---------------------------------------------------------------------------
# Paths + non-secret defaults from the committed params file.
# ---------------------------------------------------------------------------
$repoRoot     = Split-Path -Parent $PSScriptRoot
$infraDir     = Join-Path $repoRoot 'infra'
$paramsFile   = Join-Path $infraDir 'main.bicepparam'
if (-not (Test-Path -LiteralPath $paramsFile)) { throw "Parameters file not found: $paramsFile" }

if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw "Azure CLI ('az') was not found on PATH. Install it, then run 'az login'."
}
& az account show --output none 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) {
    throw "Not authenticated to Azure. Run 'az login' first."
}

$paramsContent = Get-Content -LiteralPath $paramsFile -Raw

function Get-BicepParamValue {
    param(
        [Parameter(Mandatory)] [string] $Content,
        [Parameter(Mandatory)] [string] $Name
    )
    $m = [regex]::Match($Content, "(?m)^\s*param\s+$([regex]::Escape($Name))\s*=\s*(.+?)\s*$")
    if (-not $m.Success) { return $null }
    $raw = $m.Groups[1].Value.Trim()
    if ($raw.Length -ge 2 -and $raw[0] -eq "'" -and $raw[-1] -eq "'") {
        return $raw.Substring(1, $raw.Length - 2)
    }
    return $raw
}

$prefix          = Get-BicepParamValue -Content $paramsContent -Name 'prefix'
$modelNameParam  = Get-BicepParamValue -Content $paramsContent -Name 'foundryModelName'
if ([string]::IsNullOrWhiteSpace($prefix)) { throw "Could not read 'prefix' from $paramsFile" }

if ([string]::IsNullOrWhiteSpace($ResourceGroup)) { $ResourceGroup = "$prefix-rg" }

Write-Step 'Target'
Write-Ok "Resource group : $ResourceGroup"
if ($Subscription) { Write-Ok "Subscription   : $Subscription" }
# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# List resource names of one type inside the target resource group.
function Get-RgResourceNames {
    param(
        [Parameter(Mandatory)][string] $ResourceGroup,
        [Parameter(Mandatory)][string] $Type
    )
    $azArgs = @('resource', 'list', '--resource-group', $ResourceGroup,
                '--resource-type', $Type, '--query', '[].name', '-o', 'tsv')
    if ($Subscription) { $azArgs += @('--subscription', $Subscription) }
    $out = & az @azArgs 2>$null
    if ($LASTEXITCODE -ne 0) { return @() }
    return @($out | ForEach-Object { ("$_").Trim() } | Where-Object { $_ })
}

# True if the secret already exists in the vault (never regenerated).
function Test-KvSecretExists {
    param(
        [Parameter(Mandatory)][string] $VaultName,
        [Parameter(Mandatory)][string] $SecretName
    )
    $azArgs = @('keyvault', 'secret', 'show', '--vault-name', $VaultName,
                '--name', $SecretName, '--query', 'name', '-o', 'tsv')
    if ($Subscription) { $azArgs += @('--subscription', $Subscription) }
    & az @azArgs 2>$null | Out-Null
    return ($LASTEXITCODE -eq 0)
}

# Best-effort: tighten a temp file so only the current user can read it.
function Protect-TempFile {
    param([Parameter(Mandatory)][string] $Path)
    try {
        if ($IsWindows) {
            $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
            & icacls $Path /inheritance:r /grant:r "${me}:F" *> $null
        } else {
            & chmod 600 $Path 2>$null
        }
    } catch {
        # Best effort only — never fail the run over a permission tweak.
    }
}

# Write a secret to a 0600 temp file, `az keyvault secret set --file` it, then
# delete the temp file. The value is never a CLI argument (D-19b).
function Set-KvSecret {
    param(
        [Parameter(Mandatory)][string] $VaultName,
        [Parameter(Mandatory)][string] $SecretName,
        [Parameter(Mandatory)][string] $Value
    )
    $temp = Join-Path ([System.IO.Path]::GetTempPath()) ('.artex-secret-' + [guid]::NewGuid().ToString('N'))
    try {
        # No trailing newline / no BOM — the file content IS the secret value.
        [System.IO.File]::WriteAllText($temp, $Value, (New-Object System.Text.UTF8Encoding($false)))
        Protect-TempFile $temp
        $azArgs = @('keyvault', 'secret', 'set', '--vault-name', $VaultName,
                    '--name', $SecretName, '--file', $temp, '--output', 'none')
        if ($Subscription) { $azArgs += @('--subscription', $Subscription) }
        & az @azArgs
        if ($LASTEXITCODE -ne 0) { throw "Failed to store secret '$SecretName' in vault '$VaultName'." }
    }
    finally {
        if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force }
    }
}

# Key Vault Secrets User is a BUILT-IN role; its GUID is stable across
# subscriptions/tenants, so the assignment can reference it directly.
$script:KeyVaultSecretsUserRole = 'a40ae570-6f16-4489-8f58-12d1b043fa4f'

# Idempotently grant the VM's managed identity "Key Vault Secrets User" scoped to
# ONE secret, so the VM can read that secret and no others (D-20).
#
# This lives here rather than in infra/main.bicep because a role assignment
# scoped to a secret resource cannot resolve at deployment time: the secret does
# not exist until this script creates it (D-31). The template still creates the
# container-scoped backup role assignment, which does exist at that point.
function Ensure-KvSecretRoleAssignment {
    param(
        [Parameter(Mandatory)][string] $SecretName,
        [Parameter(Mandatory)][string] $VaultId,
        [Parameter(Mandatory)][string] $VmPrincipalId,
        [Parameter(Mandatory)][string] $SubscriptionId
    )
    $secretId = "$VaultId/secrets/$SecretName"
    $listArgs = @('role', 'assignment', 'list', '--scope', $secretId,
                  '--query', '[].principalId', '-o', 'tsv')
    $existing = & az @listArgs 2>$null
    if ($LASTEXITCODE -eq 0) {
        $ids = @($existing | ForEach-Object { ("$_").Trim() } | Where-Object { $_ })
        if ($ids -contains $VmPrincipalId) { return $false }
    }
    $createArgs = @('role', 'assignment', 'create',
                    '--scope', $secretId,
                    '--role', 'Key Vault Secrets User',
                    '--assignee', $VmPrincipalId,
                    '--role-definition-id', $script:KeyVaultSecretsUserRole,
                    '--output', 'none')
    if ($Subscription) { $createArgs += @('--subscription', $Subscription) }
    & az @createArgs 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to grant 'Key Vault Secrets User' on secret '$SecretName' to the VM managed identity."
    }
    return $true
}

# Cryptographically secure random string (>= 256 bits), URL-safe (base64url,
# no padding) so it is safe inside .env values and connection strings.
function New-RandomSecret {
    param([int] $Bytes = 32)
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $buf = New-Object byte[] $Bytes
        $rng.GetBytes($buf)
    }
    finally {
        $rng.Dispose()
    }
    return [Convert]::ToBase64String($buf).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

# ---------------------------------------------------------------------------
# Discover the Key Vault and Foundry account names. They carry the
# operator-chosen resourceSuffix (D-28); resolving them from the deployed
# resource group avoids depending on the suffix or on Bicep outputs.
# ---------------------------------------------------------------------------
Write-Step 'Discovering deployed resources'
$kvNames       = Get-RgResourceNames -ResourceGroup $ResourceGroup -Type 'Microsoft.KeyVault/vaults'
$foundryNames  = Get-RgResourceNames -ResourceGroup $ResourceGroup -Type 'Microsoft.CognitiveServices/accounts'

if ($kvNames.Count -ne 1) {
    throw "Expected exactly one Key Vault in '$ResourceGroup' (found $($kvNames.Count)). Run 'deploy-azure.ps1 -Action apply' first."
}
if ($foundryNames.Count -ne 1) {
    throw "Expected exactly one Foundry account in '$ResourceGroup' (found $($foundryNames.Count)). Run 'deploy-azure.ps1 -Action apply' first."
}

$kvName          = $kvNames[0]
$foundryAccount  = $foundryNames[0]
Write-Ok "Key Vault       : $kvName"
Write-Ok "Foundry account : $foundryAccount"

# ---------------------------------------------------------------------------
# 1. The three ARTEX app secrets — generated ONLY where absent (never
#    regenerated, SECURITY.md). Each new value is printed exactly once.
# ---------------------------------------------------------------------------
Write-Step 'App secrets (generated once, stored in Key Vault)'
$created = @()
foreach ($name in @('artex-pg-password', 'artex-runner-token', 'artex-secret-key')) {
    if (Test-KvSecretExists -VaultName $kvName -SecretName $name) {
        Write-Ok "$name already exists — skipping (value never regenerated, not re-printed)."
        continue
    }
    $value = New-RandomSecret
    Set-KvSecret -VaultName $kvName -SecretName $name -Value $value
    $created += [pscustomobject]@{ Name = $name; Value = $value }
    Write-Ok "$name generated and stored."
}

# ---------------------------------------------------------------------------
# 2. Foundry account key — fetched once via `account keys list` (D-20).
# ---------------------------------------------------------------------------
Write-Step 'Foundry account key'
if (Test-KvSecretExists -VaultName $kvName -SecretName 'artex-foundry-key') {
    Write-Ok 'artex-foundry-key already exists — skipping.'
} else {
    $azArgs = @('cognitiveservices', 'account', 'keys', 'list',
                '--name', $foundryAccount, '--resource-group', $ResourceGroup, '-o', 'json')
    if ($Subscription) { $azArgs += @('--subscription', $Subscription) }
    $keysJson = & az @azArgs 2>$null
    if ($LASTEXITCODE -ne 0) { throw "Failed to list Foundry account keys for '$foundryAccount'." }
    $keys = ($keysJson -join "`n") | ConvertFrom-Json
    if (-not $keys -or @($keys).Count -lt 1) { throw "Foundry account '$foundryAccount' returned no keys." }
    $keyValue = @($keys)[0].value
    if ([string]::IsNullOrWhiteSpace($keyValue)) { throw 'Foundry key value was empty.' }
    Set-KvSecret -VaultName $kvName -SecretName 'artex-foundry-key' -Value $keyValue
    $created += [pscustomobject]@{ Name = 'artex-foundry-key'; Value = $keyValue }
    Write-Ok 'artex-foundry-key fetched and stored.'
}

# ---------------------------------------------------------------------------
# 3. Foundry endpoint + model (non-secret config, kept in KV so bootstrap needs
#    no extra args — D-20). Endpoint follows the D-20 OpenAI-compatible form.
# ---------------------------------------------------------------------------
Write-Step 'Foundry endpoint + model'
$endpoint = "https://$foundryAccount.services.ai.azure.com/openai/v1"
if (Test-KvSecretExists -VaultName $kvName -SecretName 'artex-foundry-endpoint') {
    Write-Ok 'artex-foundry-endpoint already exists — skipping.'
} else {
    Set-KvSecret -VaultName $kvName -SecretName 'artex-foundry-endpoint' -Value $endpoint
    Write-Ok "artex-foundry-endpoint stored: $endpoint"
}

if ([string]::IsNullOrWhiteSpace($modelNameParam)) {
    throw "Could not read 'foundryModelName' from $paramsFile — cannot resolve the model deployment."
}
if (Test-KvSecretExists -VaultName $kvName -SecretName 'artex-foundry-model') {
    Write-Ok 'artex-foundry-model already exists — skipping.'
} else {
    $azArgs = @('cognitiveservices', 'account', 'deployment', 'list',
                '--name', $foundryAccount, '--resource-group', $ResourceGroup, '-o', 'json')
    if ($Subscription) { $azArgs += @('--subscription', $Subscription) }
    $depJson = & az @azArgs 2>$null
    if ($LASTEXITCODE -ne 0) { throw "Failed to list Foundry deployments for '$foundryAccount'." }
    $deps = @(($depJson -join "`n") | ConvertFrom-Json)
    $match = @($deps | Where-Object { $_.name -eq $modelNameParam })
    if ($match.Count -lt 1) {
        $avail = ($deps | ForEach-Object { $_.name }) -join ', '
        throw "No Foundry deployment named '$modelNameParam' on '$foundryAccount' (available: $avail). Confirm D-27 model availability in the region."
    }
    $modelValue = $match[0].name
    Set-KvSecret -VaultName $kvName -SecretName 'artex-foundry-model' -Value $modelValue
    Write-Ok "artex-foundry-model stored: $modelValue"
}

# ---------------------------------------------------------------------------
# 4. Per-secret least-privilege grants (D-20). The VM's managed identity gets
#    "Key Vault Secrets User" scoped to each secret individually — never to the
#    vault — so a compromised VM can read only the six secrets it needs.
#
#    Done here, not in the Bicep template, because a role assignment scoped to a
#    secret cannot resolve until that secret exists (D-31). Idempotent: existing
#    assignments are detected and skipped, so re-running is safe.
# ---------------------------------------------------------------------------
Write-Step 'VM managed identity access (Key Vault Secrets User, per secret)'
$vmName = "$prefix-vm"
$vmArgs = @('vm', 'show', '--name', $vmName, '--resource-group', $ResourceGroup,
            '--query', 'identity.principalId', '-o', 'tsv')
if ($Subscription) { $vmArgs += @('--subscription', $Subscription) }
$vmPrincipalId = (& az @vmArgs 2>$null | Select-Object -First 1) -as [string]
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($vmPrincipalId)) {
    throw "Could not read the managed-identity principalId of VM '$vmName' in '$ResourceGroup'. Has the deployment completed?"
}
$vaultId = (& az keyvault show --name $kvName --resource-group $ResourceGroup --query 'id' -o tsv 2>$null) -as [string]
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($vaultId)) {
    throw "Could not resolve the resource id of Key Vault '$kvName'."
}
$subscriptionId = if ($Subscription) {
    $Subscription
} else {
    ((& az account show --query 'id' -o tsv 2>$null) -as [string])
}
if ([string]::IsNullOrWhiteSpace($subscriptionId)) { throw 'Could not resolve the subscription id.' }

$granted = 0
foreach ($name in @('artex-pg-password', 'artex-runner-token', 'artex-secret-key',
                    'artex-foundry-key', 'artex-foundry-endpoint', 'artex-foundry-model')) {
    if (Ensure-KvSecretRoleAssignment -SecretName $name -VaultId $vaultId `
            -VmPrincipalId $vmPrincipalId -SubscriptionId $subscriptionId) {
        Write-Ok "Granted 'Key Vault Secrets User' on '$name' to the VM identity."
        $granted++
    }
}
if ($granted -eq 0) {
    Write-Ok 'All six per-secret grants already in place — nothing changed.'
} else {
    Write-Ok "Created $granted of 6 per-secret grant(s); the rest already existed."
}

# ---------------------------------------------------------------------------
# Summary — print any NEWLY created secret values exactly once.
# ---------------------------------------------------------------------------
Write-Step 'Done'
if ($created.Count -gt 0) {
    Write-Host ''
    Write-Host '  The values below were created by THIS run. COPY THEM INTO YOUR' -ForegroundColor Yellow
    Write-Host '  PASSWORD MANAGER NOW. Key Vault loss = secret loss, and this is the' -ForegroundColor Yellow
    Write-Host '  only off-platform copy that exists (RUNBOOK 1.2).' -ForegroundColor Yellow
    Write-Host ''
    foreach ($item in $created) {
        Write-Host ('    {0,-24} = {1}' -f $item.Name, $item.Value) -ForegroundColor Cyan
    }
    Write-Host ''
} else {
    Write-Ok 'All secrets already existed — nothing new to copy.'
}
Write-Ok 'All six Key Vault secrets are in place. Next: allow-ip.ps1 + bootstrap (RUNBOOK 1.3).'
