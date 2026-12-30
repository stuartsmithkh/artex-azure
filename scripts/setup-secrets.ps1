#Requires -Version 7.0

<#
.SYNOPSIS
    One-time: generate + store the ARTEX secrets in Key Vault and fetch the
    Azure AI Foundry values (D-15, D-19, D-20).

.DESCRIPTION
    Run ONCE after `deploy-azure.ps1 -Action apply` (the vault and the Foundry
    account must already exist; the VM MI's per-secret role assignments are
    created by this script, D-31).

    It does three things:

      0. Ensures the caller holds *Key Vault Secrets Officer* on the vault
         (idempotent). A freshly deployed vault has NO data-plane roles — the
         template grants only the VM MI per-secret read access (D-11/D-15),
         and subscription-level Owner does not imply Key Vault data-plane
         access. Creating the assignment requires Owner or User Access
         Administrator (RUNBOOK 1.2 / 2.6).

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

    Newly created values are printed exactly once — immediately after each is
    stored — so you can copy them into your password manager. Printing as you
    go means a failure later in the run cannot strand a stored value with no
    off-platform copy. Key Vault loss = secret loss — this is the only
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
# Fails loudly on an az error (auth, RBAC, bad RG) instead of returning @() —
# an empty result must mean "no such resources", not "the call failed".
function Get-RgResourceNames {
    param(
        [Parameter(Mandatory)][string] $ResourceGroup,
        [Parameter(Mandatory)][string] $Type
    )
    $azArgs = @('resource', 'list', '--resource-group', $ResourceGroup,
                '--resource-type', $Type, '--query', '[].name', '-o', 'tsv')
    if ($Subscription) { $azArgs += @('--subscription', $Subscription) }
    $out = & az @azArgs 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "'az resource list' failed for type '$Type' in RG '$ResourceGroup':`n$($out -join "`n")"
    }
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
# VERIFIED against the live ARM API (roleDefinitions?$filter=roleName eq ...).
# NOTE: an earlier revision hardcoded a40ae570-6f16-4489-8f58-12d1b043fa4f,
# which does not exist in any tenant and made every grant fail with
# RoleDefinitionDoesNotExist. The correct built-in GUID is below.
$script:KeyVaultSecretsUserRole = '4633458b-17de-408a-b874-0445c86b69e6'

# Idempotently grant the VM's managed identity "Key Vault Secrets User" scoped to
# ONE secret, so the VM can read that secret and no others (D-20).
#
# This lives here rather than in infra/main.bicep because a role assignment
# scoped to a secret resource cannot resolve at deployment time: the secret does
# not exist until this script creates it (D-31). The template still creates the
# container-scoped backup role assignment, which does exist at that point.
#
# Uses `az rest` (the ARM roleAssignments API) rather than `az role assignment
# create`, for two reasons found during the first live run:
#   * the CLI has no --role-definition-id flag (it was rejected outright), and
#   * `az role assignment --scope <nested keyvault secret path>` fails to
#     resolve the subscription in some CLI builds (MissingSubscription).
# `az rest` is not subject to either limitation. The assignment name is a
# deterministic GUID so the PUT stays idempotent even if the pre-check below
# ever missed an existing assignment (ARM does not de-duplicate the same
# scope+principal+role carried under different assignment names).
function Ensure-KvSecretRoleAssignment {
    param(
        [Parameter(Mandatory)][string] $SecretName,
        [Parameter(Mandatory)][string] $VaultId,
        [Parameter(Mandatory)][string] $VmPrincipalId
    )
    if ($VaultId -notmatch '^/subscriptions/([^/]+)/') {
        throw "VaultId is not a full ARM resource id: $VaultId"
    }
    $subId     = $Matches[1]
    $roleDefId = "/subscriptions/$subId/providers/Microsoft.Authorization/roleDefinitions/$($script:KeyVaultSecretsUserRole)"
    $secretId  = "$VaultId/secrets/$SecretName"
    $apiVer    = '2022-04-01'

    # Already granted directly on this secret? (idempotency + accurate report)
    $listJson = & az rest --method get --only-show-errors `
        --uri "https://management.azure.com$secretId/providers/Microsoft.Authorization/roleAssignments?api-version=$apiVer" 2>$null
    if ($LASTEXITCODE -eq 0) {
        $parsed = $null
        try { $parsed = ($listJson -join "`n") | ConvertFrom-Json } catch { $parsed = $null }
        if ($parsed -and $parsed.PSObject.Properties['value']) {
            foreach ($a in @($parsed.value)) {
                if ($a.PSObject.Properties['properties'] -and
                    "$($a.properties.principalId)" -eq $VmPrincipalId -and
                    "$($a.properties.roleDefinitionId)" -like "*$($script:KeyVaultSecretsUserRole)") {
                    return $false
                }
            }
        }
    }

    # Deterministic assignment name => re-running updates the same assignment
    # resource instead of creating a duplicate.
    $seedBytes = [System.Text.Encoding]::UTF8.GetBytes("$secretId|$VmPrincipalId|$roleDefId")
    $hash = [System.Security.Cryptography.SHA256]::HashData($seedBytes)
    # A PowerShell array slice yields Object[], which [guid]::new() would treat as a
    # string; copy the first 16 SHA256 bytes into a real byte[] for the byte[] ctor.
    $guidBytes = New-Object byte[] 16
    [Array]::Copy($hash, $guidBytes, 16)
    $assignmentName = [guid]::new($guidBytes).ToString()

    # PowerShell mangles the quotes in a JSON string passed as a native-exe
    # argument, so az would no longer see valid JSON and would not default
    # Content-Type to application/json (ARM: "Unsupported Media Type"). Pass
    # the body from a temp file instead - the same pattern deploy-azure.ps1
    # uses for the custom role definition. The body carries no secret values.
    $body = [ordered]@{
        properties = [ordered]@{
            roleDefinitionId = $roleDefId
            principalId      = $VmPrincipalId
            principalType    = 'ServicePrincipal'
        }
    } | ConvertTo-Json -Depth 5

    $putUri = "https://management.azure.com$secretId/providers/Microsoft.Authorization/roleAssignments/$($assignmentName)?api-version=$apiVer"
    $bodyTemp = Join-Path ([System.IO.Path]::GetTempPath()) ('.artex-roleassign-' + [guid]::NewGuid().ToString('N') + '.json')
    try {
        [System.IO.File]::WriteAllText($bodyTemp, $body, (New-Object System.Text.UTF8Encoding($false)))
        $errFile = Join-Path ([System.IO.Path]::GetTempPath()) ('.artex-roleassign-err-' + [guid]::NewGuid().ToString('N') + '.txt')
        try {
            & az rest --method put --uri $putUri --body "@$bodyTemp" --only-show-errors 2> $errFile | Out-Null
            if ($LASTEXITCODE -ne 0) {
                $armErr = if (Test-Path -LiteralPath $errFile) { (Get-Content -LiteralPath $errFile -Raw).Trim() } else { '' }
                throw "Failed to grant 'Key Vault Secrets User' on secret '$SecretName' to the VM managed identity. ARM error: $armErr"
            }
        } finally {
            if (Test-Path -LiteralPath $errFile) { Remove-Item -LiteralPath $errFile -Force }
        }
    } finally {
        if (Test-Path -LiteralPath $bodyTemp) { Remove-Item -LiteralPath $bodyTemp -Force }
    }
    return $true
}

# A freshly-deployed vault has NO data-plane role assignments at all: the
# template grants only the VM MI per-secret *Key Vault Secrets User*
# (D-11/D-15), and subscription-level Owner does NOT imply Key Vault
# data-plane access. RUNBOOK 2.6 (secret rotation) needs write access too,
# so ensure the caller holds *Key Vault Secrets Officer* on the vault.
# Idempotent; creating the assignment requires Owner or User Access
# Administrator (least-privilege role work lives in the operator scripts,
# D-31).
function Ensure-OperatorVaultAccess {
    param(
        [Parameter(Mandatory)][string] $VaultName,
        [Parameter(Mandatory)][string] $ResourceGroup,
        [Parameter(Mandatory)][string] $SubscriptionId
    )
    $kvScope = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.KeyVault/vaults/$VaultName"

    $callerOid = & az ad signed-in-user show --query id -o tsv 2>$null
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace("$callerOid")) {
        throw @"
Could not resolve the signed-in user's object ID ('az ad signed-in-user show' failed).
This script expects an interactive 'az login' as a user principal. If you are signed
in as a service principal, grant access manually:
  az role assignment create --role "Key Vault Secrets Officer" --assignee-object-id <your-oid> --assignee-principal-type ServicePrincipal --scope $kvScope
"@
    }
    $callerOid = "$callerOid".Trim()

    $listArgs = @('role', 'assignment', 'list', '--scope', $kvScope,
                  '--assignee', $callerOid,
                  '--query', "[?roleDefinitionName=='Key Vault Secrets Officer'].id", '-o', 'tsv')
    if ($Subscription) { $listArgs += @('--subscription', $Subscription) }
    $existing = & az @listArgs 2>$null
    if ($LASTEXITCODE -eq 0) {
        $ids = @($existing | ForEach-Object { ("$_").Trim() } | Where-Object { $_ })
        if ($ids.Count -gt 0) {
            Write-Ok 'Caller already holds Key Vault Secrets Officer on the vault.'
            return
        }
    }

    $createArgs = @('role', 'assignment', 'create',
                    '--scope', $kvScope,
                    '--role', 'Key Vault Secrets Officer',
                    '--assignee-object-id', $callerOid,
                    '--assignee-principal-type', 'User',
                    '--output', 'none')
    if ($Subscription) { $createArgs += @('--subscription', $Subscription) }
    & az @createArgs 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw @"
Failed to assign 'Key Vault Secrets Officer' on vault '$VaultName' to the caller.
Creating a role assignment requires Owner or User Access Administrator. Ask an
administrator to run:
  az role assignment create --role "Key Vault Secrets Officer" --assignee-object-id $callerOid --assignee-principal-type User --scope $kvScope
"@
    }
    Write-Ok "Assigned 'Key Vault Secrets Officer' to the caller on '$VaultName'."

    # RBAC propagation is not instant; poll the data plane until it works
    # (or give up after 90s with guidance).
    $deadline = (Get-Date).AddSeconds(90)
    $ready = $false
    while ((Get-Date) -lt $deadline) {
        $probeArgs = @('keyvault', 'secret', 'list', '--vault-name', $VaultName,
                       '--query', '[].name', '-o', 'tsv', '--only-show-errors')
        if ($Subscription) { $probeArgs += @('--subscription', $Subscription) }
        & az @probeArgs 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) { $ready = $true; break }
        Start-Sleep -Seconds 5
    }
    if (-not $ready) {
        throw "Key Vault data-plane access still not working for the caller after 90s. Verify with: az role assignment list --scope $kvScope"
    }
    Write-Ok 'Vault data-plane access verified for the caller.'
}

# Print a newly created value the moment it is stored (never re-printed on a
# later run). A failure anywhere after this point cannot then strand a stored
# secret with no off-platform copy.
$script:NewSecretWarningShown = $false
function Write-NewSecret {
    param(
        [Parameter(Mandatory)][string] $Name,
        [Parameter(Mandatory)][string] $Value
    )
    if (-not $script:NewSecretWarningShown) {
        $script:NewSecretWarningShown = $true
        Write-Host ''
        Write-Host '  Values created by THIS run are printed below as they are stored.' -ForegroundColor Yellow
        Write-Host '  COPY THEM INTO YOUR PASSWORD MANAGER NOW. Key Vault loss = secret' -ForegroundColor Yellow
        Write-Host '  loss, and this is the only off-platform copy that exists (RUNBOOK 1.2).' -ForegroundColor Yellow
        Write-Host ''
    }
    Write-Host ('    {0,-24} = {1}' -f $Name, $Value) -ForegroundColor Cyan
}

# Cryptographically secure random string (>= 256 bits), URL-safe (base64url,
# no padding) so it is safe inside .env values and connection strings.
# NOTE: artex-secret-key does NOT use this — the ARTEX app's "secrets at
# rest" decoder rejects unpadded base64url ("must be 32 bytes, base64 or
# hex encoded"; found via first live bootstrap). It uses New-RandomHexSecret.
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

# Cryptographically secure 256-bit secret as lowercase hex. The ARTEX app
# accepts "32 bytes, base64 or hex" for ARTEX_SECRET_KEY; hex is chosen
# because it contains no characters that could ever need quoting in .env,
# and it avoids the base64url-vs-std-base64 padding trap that broke the
# first live bootstrap (2026-12-30).
function New-RandomHexSecret {
    param([int] $Bytes = 32)
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $buf = New-Object byte[] $Bytes
        $rng.GetBytes($buf)
    }
    finally {
        $rng.Dispose()
    }
    return (-join ($buf | ForEach-Object { $_.ToString('x2') }))
}

# ---------------------------------------------------------------------------
# Discover the Key Vault and Foundry account names. They carry the
# operator-chosen resourceSuffix (D-28); resolving them from the deployed
# resource group avoids depending on the suffix or on Bicep outputs.
# ---------------------------------------------------------------------------
Write-Step 'Discovering deployed resources'
# NOTE: the @() wrappers are load-bearing — a function returning a
# one-element array hands back a SCALAR (PowerShell pipeline unrolling), and
# .Count on a scalar throws under Set-StrictMode (found via live run).
$kvNames       = @(Get-RgResourceNames -ResourceGroup $ResourceGroup -Type 'Microsoft.KeyVault/vaults')
$foundryNames  = @(Get-RgResourceNames -ResourceGroup $ResourceGroup -Type 'Microsoft.CognitiveServices/accounts')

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
# 0. The caller must be able to write secrets to the vault before anything
#    else can happen (see Ensure-OperatorVaultAccess above).
# ---------------------------------------------------------------------------
Write-Step 'Ensuring operator access to the vault'
$subscriptionId = & az account show --query id -o tsv 2>$null
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace("$subscriptionId")) {
    throw 'Could not resolve the current subscription id (''az account show'' failed).'
}
Ensure-OperatorVaultAccess -VaultName $kvName -ResourceGroup $ResourceGroup -SubscriptionId "$subscriptionId".Trim()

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
    if ($name -eq 'artex-secret-key') {
        # Hex, not base64url: the app's decoder requires padded std base64 or
        # hex; unpadded base64url makes the panel crash-loop at startup.
        $value = New-RandomHexSecret
    } else {
        $value = New-RandomSecret
    }
    Set-KvSecret -VaultName $kvName -SecretName $name -Value $value
    $created += [pscustomobject]@{ Name = $name; Value = $value }
    Write-NewSecret $name $value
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
    $keysObj = ($keysJson -join "`n") | ConvertFrom-Json
    if (-not $keysObj) { throw "Foundry account '$foundryAccount' returned no keys." }
    # Two shapes in the wild:
    #   current az CLI: {"key1": "<value>", "key2": "<value>"}
    #   legacy az CLI:  [{"keyName": "key1", "value": "<value>", ...}]
    $keyValue = $null
    if ($keysObj -isnot [System.Array] -and $keysObj.PSObject.Properties['key1']) {
        $keyValue = [string]$keysObj.key1
    } else {
        $keyList = @($keysObj)
        if ($keyList.Count -ge 1 -and $keyList[0].PSObject.Properties['value']) {
            $keyValue = [string]$keyList[0].value
        }
    }
    if ([string]::IsNullOrWhiteSpace($keyValue)) {
        throw "Unrecognised key-list shape from 'az cognitiveservices account keys list' for '$foundryAccount' (or the key value was empty)."
    }
    Set-KvSecret -VaultName $kvName -SecretName 'artex-foundry-key' -Value $keyValue
    $created += [pscustomobject]@{ Name = 'artex-foundry-key'; Value = $keyValue }
    Write-NewSecret 'artex-foundry-key' $keyValue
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

$granted = 0
foreach ($name in @('artex-pg-password', 'artex-runner-token', 'artex-secret-key',
                    'artex-foundry-key', 'artex-foundry-endpoint', 'artex-foundry-model')) {
    if (Ensure-KvSecretRoleAssignment -SecretName $name -VaultId $vaultId `
            -VmPrincipalId $vmPrincipalId) {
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
    Write-Ok "Created $($created.Count) new value(s) — printed above as they were stored. Copy them into your password manager now."
} else {
    Write-Ok 'All secrets already existed — nothing new to copy.'
}
Write-Ok 'All six Key Vault secrets are in place. Next: allow-ip.ps1 + bootstrap (RUNBOOK 1.3).'
