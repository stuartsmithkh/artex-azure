// ARTEX-on-Azure — deployment parameters (non-sensitive config only).
//
// This file is committed and holds NO secrets. In particular it must NEVER
// contain `sshPublicKey` — a required Bicep parameter with no default (D-06).
// scripts/deploy-azure.ps1 supplies it at deploy time from $env:ARTEX_SSH_PUBKEY
// (or an interactive prompt); CI supplies it from the ARTEX_SSH_PUBKEY repo
// secret. See AGENTS.md "Hard constraints" and docs/DECISIONS.md D-06.
//
// Only non-sensitive configuration (region, sizes, model defaults) lives here.

using 'main.bicep'

// ── Core deployment settings ────────────────────────────────────────────────
param prefix = 'artex'

// ── Resource-name suffix (D-28) ─────────────────────────────────────────────
// Globally-scoped resource names are <prefix>…<suffix>: storage
// 'artexst<suffix>', Key Vault 'artex-kv-<suffix>', Foundry 'artexai<suffix>'.
// The default 'env' identifies this as the ARTEX environment. These Azure names
// are GLOBAL, so if a deploy ever fails with a name conflict, change the suffix
// to something unique (lowercase alphanumeric, 1-15 chars). Keep it stable
// across redeploys (idempotency) and pass the SAME value to bootstrap.sh -Suffix
// so it can rebuild the Key Vault name on the VM.
param resourceSuffix = 'env'

param location = 'swedencentral'

// ── VM sizing (D-12; ARCHITECTURE data layout) ──────────────────────────────
param vmSize = 'Standard_D4s_v5'
param osDiskSizeGb = 128
param dataDiskSizeGb = 256

// ── Image (D-25d) ───────────────────────────────────────────────────────────
// D-12: pin `imageVersion` to a specific image version before the first
// production apply. "latest" is only appropriate for a what-if rehearsal.
// Verify the exact version with:
//   az vm image list --publisher Canonical --offer 0001-com-ubuntu-server-noble \
//     --sku 24_04-lts-gen2 --location swedencentral --output table
// then set it here, e.g.  param imageVersion = '24.04.202512010'
param imageVersion = 'latest'

// ── Azure AI Foundry model deployment (D-20 mechanism, D-27 defaults) ───────
// Model availability is region-dependent (D-27): confirm before the first apply
// with  az cognitiveservices model list --location swedencentral --output table
// and adjust these values if gpt-6-luna is not offered in the region.
param foundryModelName = 'gpt-6-luna'
param foundryModelVersion = '2026-09-22'
param foundryModelFormat = 'OpenAI'
param foundrySku = 'DataZoneStandard'
param foundryCapacity = 50
