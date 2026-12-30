#Requires -Version 7.0

<#
.SYNOPSIS
    Open (or close) temporary SSH access to the ARTEX VM from the operator's
    current public IP (D-04, D-19d).

.DESCRIPTION
    The NSG ships closed (D-04): zero inbound rules except the Azure fabric
    exception. This script lets the operator punch a temporary hole for SSH:

      * Resolves the caller's current public IPv4 address.
      * Creates an inbound NSG rule 'tmp-ssh-<ip>' allowing TCP/22 from
        '<ip>/32' (the source is ALWAYS a /32 — D-19d) at the lowest free NSG
        priority >= 300 (D-40: priorities are scanned at create time, never
        assumed; refreshing a rule for a source that already has one keeps that
        priority).
      * With -Remove, deletes the rule for the caller's current IP.
      * On every AUTO-DETECT run, sweeps stale 'tmp-ssh-*' rules whose source is
        no longer the caller's IP (so an IP change self-heals on the next run).
        The sweep is skipped when -IpAddress is given.
      * Prints the full list of currently open 'tmp-ssh-*' rules at the end of
        EVERY run, so leftovers are always visible (D-19d).

    Azure NSG rules cannot expire natively and — unlike most Azure resources —
    NSG security rules do NOT support tags (verified: 'az network nsg rule
    create' has no --tags). D-04's "creation-time tag" is therefore recorded in
    the rule's --description field (<= 140 chars), which is also what the final
    listing shows. "Expiry" stays lazy: a forgotten rule is swept the next time
    this script runs with a different IP; key-only auth + fail2ban contain it in
    the meantime (D-04 known limitation).

.MULTI-OPERATOR NOTE
    The sweep on every AUTO-DETECT run deletes ANY 'tmp-ssh-*' rule whose source is
    not the caller's current IP — including rules opened for other operators. With
    more than one operator, open and close access with -IpAddress (it skips the
    sweep); auto-detect remains the single-operator path. NSG priorities are
    scanned, never assumed (D-40), so several tmp-ssh rules coexist without
    collision. Remember the NSG rule and the authorized_keys entry are separate
    grants — revoke both to revoke fully.

.PARAMETER Subscription
    Optional. Passed through to `az` as --subscription on every call.

.PARAMETER ResourceGroup
    Optional override for the target resource group. Defaults to '<prefix>-rg'
    from infra/main.bicepparam.

.PARAMETER IpAddress
    Optional. A specific public IPv4 address (dotted quad, /32 implied) to open
    or close SSH for, instead of auto-detecting the caller's own public IP. Use
    this to grant access to a source other than the machine you run from (e.g. a
    static office IP, a colleague, or a jump host). Must be a bare IPv4 address
    — CIDR notation is rejected (the source is always a /32, D-19d).

    IMPORTANT: when -IpAddress is given the stale-rule SWEEP is skipped, so an
    explicit add never removes rules opened for other sources. The sweep only
    runs on the auto-detect path, where its job is to self-heal your own IP
    change.

.PARAMETER Remove
    Delete the temporary SSH rule for the caller's current IP (or for
    -IpAddress, if given) instead of adding it. Stale rules from other IPs are
    left alone (a normal auto-detect run sweeps those).

.EXAMPLE
    pwsh scripts/allow-ip.ps1
    # open SSH for your current IP; prints all open tmp-ssh-* rules when done

.EXAMPLE
    pwsh scripts/allow-ip.ps1 -IpAddress 203.0.113.5
    # open SSH for a specific IP without touching any existing rules

.EXAMPLE
    pwsh scripts/allow-ip.ps1 -Remove
    # close your current IP's SSH rule again

.EXAMPLE
    pwsh scripts/allow-ip.ps1 -IpAddress 203.0.113.5 -Remove
    # close the rule for that specific IP

.NOTES
    Requires the Azure CLI ('az') and an authenticated session with a completed
    infra deployment. Never run this in CI (docs/ARCHITECTURE.md matrix).
#>

[CmdletBinding()]
param(
    [string] $Subscription,

    [string] $ResourceGroup,

    [Alias('SourceIp', 'Ip')]
    [string] $IpAddress,

    [switch] $Remove
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-Step { param([string]$Message) Write-Host "==> $Message" }
function Write-Ok   { param([string]$Message) Write-Host "    $Message" -ForegroundColor Green }
function Write-Warn { param([string]$Message) Write-Host "    $Message" -ForegroundColor Yellow }

# ---------------------------------------------------------------------------
# Paths + non-secret defaults from the committed params file.
# ---------------------------------------------------------------------------
$repoRoot   = Split-Path -Parent $PSScriptRoot
$paramsFile = Join-Path $repoRoot 'infra' 'main.bicepparam'
if (-not (Test-Path -LiteralPath $paramsFile)) { throw "Parameters file not found: $paramsFile" }

if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw "Azure CLI ('az') was not found on PATH. Install it, then run 'az login'."
}
& az account show --output none 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) { throw "Not authenticated to Azure. Run 'az login' first." }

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

$prefix = Get-BicepParamValue -Content $paramsContent -Name 'prefix'
if ([string]::IsNullOrWhiteSpace($prefix)) { throw "Could not read 'prefix' from $paramsFile" }

if ([string]::IsNullOrWhiteSpace($ResourceGroup)) { $ResourceGroup = "$prefix-rg" }
$nsgName = "$prefix-nsg"   # matches var nsgName in infra/main.bicep

# Priority bounds for temporary SSH rules (D-40). The NSG ships with only the
# fabric exception at priority 100 (D-04/D-21), so 300 is normally free — but it
# is no longer ASSUMED to be: the actual priorities in the NSG are scanned at
# create time, and a rule that already exists for this source keeps its priority.
$TmpSshPriorityBase = 300
$TmpSshPriorityMax  = 4096

Write-Step 'Target'
Write-Ok "Resource group : $ResourceGroup"
Write-Ok "NSG            : $nsgName"
if ($Subscription) { Write-Ok "Subscription   : $Subscription" }

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
# Resolve the caller's current public IPv4 address. Tries a couple of echo
# services; validates the result is a real IPv4 before returning it.
function Get-PublicIPv4 {
    $services = @('https://api.ipify.org', 'https://checkip.amazonaws.com', 'https://ifconfig.me/ip')
    $lastError = $null
    foreach ($svc in $services) {
        try {
            $raw = (Invoke-WebRequest -Uri $svc -UseBasicParsing -TimeoutSec 10).Content.Trim()
            $parsed = [System.Net.IPAddress]::Parse($raw)
            if ($parsed.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
                return $parsed.ToString()
            }
            $lastError = "$svc returned a non-IPv4 value: $raw"
        } catch {
            $lastError = "$svc failed: $($_.Exception.Message)"
        }
    }
    throw "Could not resolve the caller's public IPv4 address. $lastError. Check your internet connection, or run from a network that can reach an IP-echo service."
}

# Merge the plural and singular forms of an ARM list-or-scalar field. Every
# access is guarded with PSObject.Properties so Set-StrictMode never sees a
# missing property: ARM stores a single value in the SINGULAR field
# (sourceAddressPrefix, destinationPortRange) and leaves the plural array empty
# (verified against the live NSG, 2026-12-30), and az versions differ in whether
# they nest the fields under 'properties' (D-40).
function Get-FieldValues {
    param(
        [Parameter(Mandatory)] $Rule,
        [Parameter(Mandatory)][string] $Plural,
        [Parameter(Mandatory)][string] $Singular
    )
    $values = @()
    if ($Rule.PSObject.Properties[$Plural]) { $values = @($Rule.$Plural | Where-Object { $_ }) }
    if ($Rule.PSObject.Properties[$Singular] -and $Rule.$Singular) { $values = @($values) + @($Rule.$Singular) }
    return @($values)
}

# All rules in the NSG (any direction/access), normalised to a flat shape
# { name, source[], destination[], priority, description }.
function Get-NsgRules {
    $azArgs = @('network', 'nsg', 'rule', 'list',
                '--resource-group', $ResourceGroup, '--nsg-name', $nsgName,
                '--only-show-errors', '-o', 'json')
    if ($Subscription) { $azArgs += @('--subscription', $Subscription) }
    $json = & az @azArgs 2>$null
    if ($LASTEXITCODE -ne 0) { throw "Failed to list NSG rules for '$nsgName' in '$ResourceGroup'." }
    $raw = @()
    if ($json) { $raw = @(($json -join "`n") | ConvertFrom-Json) }
    $rules = foreach ($r in $raw) {
        $p = $r
        if ($r.PSObject.Properties['properties']) { $p = $r.properties }
        [pscustomobject]@{
            name        = $r.name
            source      = Get-FieldValues -Rule $p -Plural 'sourceAddressPrefixes' -Singular 'sourceAddressPrefix'
            destination = Get-FieldValues -Rule $p -Plural 'destinationPortRanges' -Singular 'destinationPortRange'
            # Guarded because ARM OMITS optional properties (not null-valued) —
            # e.g. the fabric exception rule has no 'description' property at
            # all, which Set-StrictMode -Version Latest turns into a throwing
            # property access (D-40).
            priority    = $(if ($p.PSObject.Properties['priority']) { $p.priority } else { $null })
            description = $(if ($p.PSObject.Properties['description']) { $p.description } else { $null })
        }
    }
    return @($rules)
}

# The 'tmp-ssh-*' subset of the NSG rules (what the sweep and the listing show).
function Get-TmpSshRules {
    return @(Get-NsgRules | Where-Object { $_.name -like 'tmp-ssh-*' })
}

# Delete one NSG rule by name (best effort; a missing rule is not an error).
function Remove-NsgRule {
    param([Parameter(Mandatory)][string] $Name)
    $azArgs = @('network', 'nsg', 'rule', 'delete',
                '--resource-group', $ResourceGroup, '--nsg-name', $nsgName,
                '--name', $Name, '--only-show-errors', '--output', 'none')
    if ($Subscription) { $azArgs += @('--subscription', $Subscription) }
    & az @azArgs 2>$null | Out-Null
    return ($LASTEXITCODE -eq 0)
}

# Print the full list of open tmp-ssh-* rules (D-19d — run at the end of every
# invocation so leftovers are always visible).
function Show-TmpSshRules {
    Write-Step 'Currently open tmp-ssh-* rules'
    # @() is load-bearing: one rule comes back as a scalar, and .Count on a
    # scalar throws under Set-StrictMode.
    $rules = @(Get-TmpSshRules)
    if ($rules.Count -eq 0) {
        Write-Ok 'No temporary SSH rules are open (NSG is closed to the internet for SSH).'
        return
    }
    foreach ($r in $rules) {
        $src = ($r.source -join ', ')
        $dst = ($r.destination -join ', ')
        Write-Host ('    {0,-28} src={1,-18} dst=TCP/{2,-6} prio={3}' -f $r.name, $src, $dst, $r.priority)
        if ($r.description) { Write-Host ("      desc: {0}" -f $r.description) -ForegroundColor DarkGray }
    }
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
# Resolve the target IP. An explicit -IpAddress wins; otherwise auto-detect the
# caller's own public IPv4. $explicitIp drives the sweep decision below.
$explicitIp = -not [string]::IsNullOrWhiteSpace($IpAddress)
if ($explicitIp) {
    # Strict dotted-quad IPv4 validation (no CIDR, no hostname, no IPv6).
    $candidate = $IpAddress.Trim()
    if ($candidate -notmatch '^\d{1,3}(\.\d{1,3}){3}$') {
        throw "-IpAddress must be a bare IPv4 dotted quad (e.g. 203.0.113.5), got '$IpAddress'. CIDR notation is not accepted — the source is always a /32 (D-19d)."
    }
    foreach ($octet in $candidate.Split('.')) { if ([int]$octet -gt 255) { throw "-IpAddress '$IpAddress' has an octet greater than 255." } }
    $parsedIp = [System.Net.IPAddress]::Parse($candidate)
    if ($parsedIp.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) {
        throw "-IpAddress '$IpAddress' is not a valid IPv4 address."
    }
    $ip = $candidate
    Write-Step 'Target IP (explicit -IpAddress)'
    Write-Ok "IPv4        : $ip"
} else {
    $ip = Get-PublicIPv4
    Write-Step 'Caller public IP'
    Write-Ok "Public IPv4 : $ip"
}
$ruleName = 'tmp-ssh-' + ($ip -replace '\.', '-')   # e.g. tmp-ssh-203-0-113-45
Write-Ok "Rule name   : $ruleName"

# --- -Remove: delete the rule for the caller's current IP, then list. -------
if ($Remove) {
    Write-Step "Removing SSH rule for $ip"
    if (Remove-NsgRule -Name $ruleName) {
        Write-Ok "Deleted '$ruleName'."
    } else {
        Write-Warn "Rule '$ruleName' was not present — nothing to remove."
    }
    Show-TmpSshRules
    return
}

# --- Normal run: sweep stale rules (auto-detect only), then (re)create ours. ---
# The sweep implements D-04's lazy expiry: it deletes tmp-ssh-* rules whose
# source is no longer the caller's IP. It is NOT what keeps priorities unique —
# that is the priority scan at create time (D-40) — so the sweep only runs on
# the auto-detect path; when -IpAddress is given the operator is managing one
# specific source, and sweeping would delete rules opened for other sources
# (including the caller's own). Skip it there.
if ($explicitIp) {
    Write-Step 'Explicit -IpAddress given — skipping stale-rule sweep (other rules are left untouched)'
} else {
    Write-Step 'Sweeping stale tmp-ssh-* rules'
    $swept = 0
    foreach ($r in (Get-TmpSshRules)) {
        if (@($r.source) -notcontains "$ip/32") {
            Write-Ok ("Sweeping stale rule '{0}' (source: {1})" -f $r.name, ($r.source -join ', '))
            $null = Remove-NsgRule -Name $r.name
            $swept++
        }
    }
    if ($swept -eq 0) { Write-Ok 'No stale rules to sweep.' }
}

# Priority (D-40): a refresh keeps the existing rule's priority; a new rule gets
# the lowest free priority >= the base. The scan covers EVERY rule in the NSG,
# not just tmp-ssh-* — Azure requires unique priorities and a conservative scan
# scope costs nothing.
$existing = @(Get-TmpSshRules | Where-Object { $_.name -eq $ruleName })
if ($existing.Count -gt 0 -and $existing[0].priority) {
    $priority = [int]$existing[0].priority
    Write-Step "Rule '$ruleName' already exists — refreshing it at priority $priority"
} else {
    $used = @(Get-NsgRules | ForEach-Object { [int]$_.priority })
    $priority = $TmpSshPriorityBase
    while ($used -contains $priority) {
        $priority++
        if ($priority -gt $TmpSshPriorityMax) {
            throw "No free NSG priority between $TmpSshPriorityBase and $($TmpSshPriorityMax) in NSG '$nsgName'."
        }
    }
    Write-Step "Selected free priority $priority (base $TmpSshPriorityBase; in use: $($used -join ', '))"
}

Write-Step "Opening SSH for $ip (TCP/22, priority $priority)"
# NSG security rules support no tags, so the creation time (D-04's "tag") is
# recorded in the rule's --description field; the listing below shows it.
$createdUtc = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
$desc = "allow-ip.ps1 created $createdUtc"
$azArgs = @('network', 'nsg', 'rule', 'create',
            '--resource-group', $ResourceGroup, '--nsg-name', $nsgName,
            '--name', $ruleName, '--priority', [string] $priority,
            '--direction', 'Inbound', '--access', 'Allow', '--protocol', 'Tcp',
            '--source-address-prefixes', "$ip/32",
            '--destination-port-ranges', '22',
            '--description', $desc, '--only-show-errors', '--output', 'none')
if ($Subscription) { $azArgs += @('--subscription', $Subscription) }
# Capture az's own error output so a failed create is diagnosable — the old code
# discarded stderr and the failure mode (a priority collision, D-40) was
# invisible. $ErrorActionPreference is relaxed around the call so native stderr
# records land in $azOut instead of throwing before $LASTEXITCODE is checked.
$prevEap = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$azOut = & az @azArgs 2>&1
$ErrorActionPreference = $prevEap
if ($LASTEXITCODE -ne 0) {
    $azText = (($azOut | ForEach-Object {
        if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { [string]$_ }
    }) -join "`n").Trim()
    throw "Failed to create NSG rule '$ruleName' in NSG '$nsgName' (RG '$ResourceGroup').`naz output:`n$azText"
}
Write-Ok "Rule '$ruleName' is active."
Write-Warn 'Close it when you are done:  pwsh scripts/allow-ip.ps1 -Remove'

Show-TmpSshRules
