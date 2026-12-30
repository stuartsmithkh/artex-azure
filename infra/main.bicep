// ARTEX-on-Azure — infrastructure.
// Contract: docs/ARCHITECTURE.md ("Azure resources"), docs/DECISIONS.md, docs/SECURITY.md.
// Top-level resources are tagged project=artex, managed-by=bicep. ARM child resources
// (subnet, NSG rule, blob container, lifecycle policy, Foundry project/deployment) and
// role assignments carry no tags of their own — ARM does not propagate parent tags to
// them, so tagging is a property of the top-level resources only.
// sshPublicKey is a REQUIRED parameter with no default (D-06): it is passed at deploy
// time by scripts/deploy-azure.ps1 ($env:ARTEX_SSH_PUBKEY / prompt) or CI (repo secret),
// and never appears in main.bicepparam or any committed file.
//
// Two least-privilege pieces deliberately live OUTSIDE this template (see D-31):
//   * the custom "Storage Backup Writer" ROLE DEFINITION is subscription-scoped, and
//     Bicep cannot declare a subscription-scoped resource from a resource-group-scoped
//     file (BCP139) — scripts/deploy-azure.ps1 creates it idempotently before deploying;
//   * the per-secret "Key Vault Secrets User" ASSIGNMENTS are scoped to individual KV
//     secrets, which do not exist until scripts/setup-secrets.ps1 creates them — that
//     script creates the assignments after storing each secret.

targetScope = 'resourceGroup'

// ── Parameters ───────────────────────────────────────────────────────────────

@description('Name prefix all resources derive from (D-06). Defaults to \'artex\' so the Deploy-to-Azure portal form (D-30) needs no input here; scripts/deploy-azure.ps1 still takes it from main.bicepparam.')
param prefix string = 'artex'

@description('Short suffix appended to the globally-scoped resource names (storage, Key Vault, Foundry) so they are operator-known and reproducible (D-28). Lowercase alphanumeric, 1-15 chars: the length is enforced here, and the character set is validated by scripts/deploy-azure.ps1 and by Azure at deploy time (Bicep has no regex parameter decorator). These Azure names are GLOBAL, so the suffix must be unique across Azure; the operator chooses it and keeps it stable across redeploys (idempotency). Not a secret — but never a fixed shared value: set your own in main.bicepparam.')
@minLength(1)
@maxLength(15)
param resourceSuffix string

@description('Azure region (D-06, default swedencentral).')
param location string = 'swedencentral'

@description('VM size (D-12).')
param vmSize string = 'Standard_D4s_v5'

@description('OS disk size in GB (ARCHITECTURE: 128 GB StandardSSD_LRS).')
@minValue(128)
param osDiskSizeGb int = 128

@description('Data disk size in GB (D-09: 256 GB Premium_LRS, growable online).')
@minValue(64)
param dataDiskSizeGb int = 256

// Ubuntu 24.04 LTS (Noble) gen2 image reference (D-25d, corrected by D-32).
// D-32: the offer/sku are 'ubuntu-24_04-lts' / 'server' — NOT the
// '0001-com-ubuntu-server-noble' / '24_04-lts-gen2' pair that D-12/D-25d
// assumed. That offer does not exist in the Azure Marketplace catalog, so a
// VM create against it fails. For 24.04 Canonical dropped the
// '0001-com-ubuntu-server-<codename>' scheme; 'server' is the gen2 SKU and
// 'server-gen1' the gen1 one. allowExtensionOperations is an IMAGE FEATURE, not
// a VM property — nothing to set here (D-25d).
param imagePublisher string = 'Canonical'
param imageOffer string = 'ubuntu-24_04-lts'
param imageSku string = 'server'
@description('Image version, pinned (D-32). Bump deliberately; do not revert to "latest" — a floating version breaks redeploys and reproducibility.')
param imageVersion string = '24.04.202612220'

// Azure AI Foundry model deployment (D-20 mechanism, D-27 defaults).
param foundryModelName string = 'gpt-6-luna'
param foundryModelVersion string = '2026-09-22'
param foundryModelFormat string = 'OpenAI'
param foundrySku string = 'DataZoneStandard'
@description('Deployment capacity = TPM rate limit (D-27c: N = N x 1k TPM). Default 550 (550k TPM) per D-41; the original 50 (50k TPM) was exhausted within seconds of the first live task.')
param foundryCapacity int = 550

@description('VM admin username (SSH user). CONSTRAINT: this default must stay "artex", because infra/cloud-init.yml hardcodes it (AllowUsers, the sudoers drop-in, /srv/artex ownership) and every VM-side script assumes it, because cloud-init is embedded verbatim and cannot be templated. Changing this value requires editing cloud-init.yml and scripts/ to match.')
param adminUsername string = 'artex'

@description('Operator SSH public key (WALA-injected). REQUIRED — no default, never committed (D-06).')
@maxLength(8192)
param sshPublicKey string

// ── Naming ───────────────────────────────────────────────────────────────────

var tags = {
  project: 'artex'
  'managed-by': 'bicep'
}
// Globally-scoped resource names derive from prefix + the operator-chosen
// resourceSuffix (D-28) — not uniqueString() — so the names are known and
// reproducible by the operator and by the on-VM scripts (bootstrap.sh,
// backup.sh), which can rebuild them from the same two values.
// Storage account names: lowercase alphanumeric, 3-24 chars.
var storageName = '${prefix}st${resourceSuffix}'
// CognitiveServices account names: alphanumeric + hyphen, 2-24 chars.
var foundryName = '${prefix}ai${resourceSuffix}'
var kvName = '${prefix}-kv-${resourceSuffix}'
var vnetName = '${prefix}-vnet'
var subnetName = '${prefix}-subnet'
var nsgName = '${prefix}-nsg'
var pipName = '${prefix}-pip'
var nicName = '${prefix}-nic'
var vmName = '${prefix}-vm'
var osDiskName = '${prefix}-osdisk'
var dataDiskName = '${prefix}-datadisk'
var backupContainerName = 'artex-backups'

// ── Network: VNet + ship-closed NSG (D-04/D-21) ─────────────────────────────

resource nsg 'Microsoft.Network/networkSecurityGroups@2024-01-01' = {
  name: nsgName
  location: location
  tags: tags
}

// The ONE inbound exception: Azure platform fabric (wire server / VM agent /
// run-command channel). Azure-owned, not internet-reachable (D-21).
// No custom outbound rules: the built-in AllowInternetOutbound / AllowVnetOutbound /
// AllowAzureLoadBalancer defaults give the outbound allow-all (GHCR, github.com,
// Foundry, apt, scan traffic, KV + blob endpoints).
resource nsgFabricRule 'Microsoft.Network/networkSecurityGroups/securityRules@2024-01-01' = {
  parent: nsg
  name: 'allow-azure-fabric-inbound'
  properties: {
    priority: 100
    direction: 'Inbound'
    access: 'Allow'
    protocol: '*'
    // Singular properties accept '*' and tag-style values; the plural *es
    // arrays reject '*' and well-known tags (found via live apply:
    // SecurityRuleParameterContainsInvalidPortRanges / UnsupportedValue).
    sourcePortRange: '*'
    sourceAddressPrefix: '168.63.129.0/24'
    destinationPortRange: '*'
    destinationAddressPrefix: '*'
  }
}

resource vnet 'Microsoft.Network/virtualNetworks@2024-01-01' = {
  name: vnetName
  location: location
  tags: tags
  properties: {
    addressSpace: {
      addressPrefixes: ['10.0.0.0/16']
    }
  }
}

resource subnet 'Microsoft.Network/virtualNetworks/subnets@2024-01-01' = {
  parent: vnet
  name: subnetName
  properties: {
    addressPrefix: '10.0.0.0/24'
    networkSecurityGroup: {
      id: nsg.id
    }
    privateEndpointNetworkPolicies: 'Disabled'
    privateLinkServiceNetworkPolicies: 'Enabled'
  }
}

resource pip 'Microsoft.Network/publicIPAddresses@2024-01-01' = {
  name: pipName
  location: location
  tags: tags
  sku: {
    name: 'Standard'
  }
  properties: {
    // Standard SKU supports STATIC allocation only (Basic SKU — the Dynamic one —
    // was retired 2025-09-30). Standard+Dynamic is rejected by ARM at deploy time.
    // D-35 supersedes D-05's dynamic-IP premise: the address is retained across
    // stop/start; it changes only if the resource is deleted/re-provisioned.
    publicIPAllocationMethod: 'Static'
    publicIPAddressVersion: 'IPv4'
  }
}

resource nic 'Microsoft.Network/networkInterfaces@2024-01-01' = {
  name: nicName
  location: location
  tags: tags
  properties: {
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          subnet: {
            id: subnet.id
          }
          publicIPAddress: {
            id: pip.id
          }
          primary: true
          // IP forwarding stays off (NIC default; ARCHITECTURE: "no IP forwarding").
        }
      }
    ]
  }
}

// ── Disks ────────────────────────────────────────────────────────────────────

// OS disk: 128 GB StandardSSD_LRS, platform-managed at-rest encryption (D-07).
// Created from the image by the VM (storageProfile.osDisk below).

// Data disk: 256 GB Premium_LRS, mounted /srv/artex by UUID in fstab, growable
// online (D-09). Survives VM rebuilds.
resource dataDisk 'Microsoft.Compute/disks@2024-03-02' = {
  name: dataDiskName
  location: location
  tags: tags
  sku: {
    name: 'Premium_LRS'
  }
  properties: {
    creationData: {
      createOption: 'Empty'
    }
    diskSizeGB: dataDiskSizeGb
    hyperVGeneration: 'V2'
    // Growable online: az disk update --size-gb + growpart + resize2fs (RUNBOOK §2.5).
  }
}

// ── VM (D-11, D-12, D-25d) ──────────────────────────────────────────────────

resource vm 'Microsoft.Compute/virtualMachines@2024-03-01' = {
  name: vmName
  location: location
  tags: tags
  identity: {
    type: 'SystemAssigned' // D-11: no long-lived credentials anywhere
  }
  properties: {
    hardwareProfile: {
      vmSize: vmSize
    }
    storageProfile: {
      imageReference: {
        publisher: imagePublisher
        offer: imageOffer
        sku: imageSku
        version: imageVersion
      }
      osDisk: {
        name: osDiskName
        createOption: 'FromImage'
        caching: 'ReadWrite'
        diskSizeGB: osDiskSizeGb
        managedDisk: {
          storageAccountType: 'StandardSSD_LRS'
        }
        // Platform-managed at-rest encryption is the default (D-07).
      }
      dataDisks: [
        {
          name: dataDisk.name
          caching: 'ReadWrite'
          createOption: 'Attach'
          managedDisk: {
            id: dataDisk.id
          }
          diskSizeGB: dataDiskSizeGb
          lun: 0
        }
      ]
    }
    osProfile: {
      computerName: vmName
      adminUsername: adminUsername // SSH key injected via WALA (osProfile.linuxConfiguration.ssh)
      linuxConfiguration: {
        disablePasswordAuthentication: true
        provisionVMAgent: true // az vm run-command support (D-25d)
        ssh: {
          publicKeys: [
            {
              // The Compute API requires the install path alongside the key
              // (found via live apply: publicKeys.path invalid).
              path: '/home/${adminUsername}/.ssh/authorized_keys'
              keyData: sshPublicKey
            }
          ]
        }
      }
      customData: base64(loadTextContent('cloud-init.yml'))
    }
    networkProfile: {
      networkInterfaces: [
        {
          id: nic.id
          properties: {
            primary: true
          }
        }
      ]
    }
  }
}

// ── Key Vault (D-15: RBAC, purge protection, 90-day soft delete) ────────────

// GA API version (not a *-preview pin): the template is meant to be re-applied
// for years; preview versions can be withdrawn by the RP.
resource keyVault 'Microsoft.KeyVault/vaults@2023-07-01' = {
  name: kvName
  location: location
  tags: tags
  properties: {
    sku: {
      family: 'A'
      name: 'standard'
    }
    tenantId: tenant().tenantId
    enableRbacAuthorization: true
    enabledForDeployment: false
    enabledForDiskEncryption: false
    enabledForTemplateDeployment: false
    enableSoftDelete: true
    softDeleteRetentionInDays: 90
    enablePurgeProtection: true
    publicNetworkAccess: 'Enabled' // internet-reachable; guarded by RBAC (accepted risk, D-24b)
  }
}

// ── Backup storage (D-16: hardened, MI-only) ────────────────────────────────

resource storageAccount 'Microsoft.Storage/storageAccounts@2023-01-01' = {
  name: storageName
  location: location
  tags: tags
  kind: 'StorageV2'
  sku: {
    name: 'Standard_LRS'
  }
  properties: {
    allowBlobPublicAccess: false
    minimumTlsVersion: 'TLS1_2'
    allowSharedKeyAccess: false // forces managed-identity access — shared keys cannot exist
    supportsHttpsTrafficOnly: true
  }
}

resource blobServices 'Microsoft.Storage/storageAccounts/blobServices@2023-01-01' = {
  parent: storageAccount
  name: 'default'
}

resource backupContainer 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-01-01' = {
  parent: blobServices
  name: backupContainerName
  properties: {
    publicAccess: 'None'
    immutableStorageWithVersioning: {
      enabled: false
    }
  }
}

// Lifecycle policy: blobs expire after 14 days. Expiry is EXCLUSIVELY this
// policy's job — the VM MI's backup role has no delete permission (D-16).
resource storageLifecycle 'Microsoft.Storage/storageAccounts/managementPolicies@2025-06-01' = {
  parent: storageAccount
  name: 'default'
  properties: {
    policy: {
      rules: [
        {
          enabled: true
          name: 'expire-backups-after-14-days'
          type: 'Lifecycle'
          definition: {
            actions: {
              baseBlob: {
                delete: {
                  daysAfterModificationGreaterThan: 14
                }
              }
            }
            filters: {
              blobTypes: [
                'blockBlob'
              ]
              prefixMatch: [
                'artex-db/'
              ]
            }
          }
        }
      ]
    }
  }
}

// ── Azure AI Foundry (D-20 mechanism; D-27 defaults) ────────────────────────
// ARTEX consumes the account's OpenAI-compatible endpoint
// (https://<account>.services.ai.azure.com/openai/v1, Bearer key). The project
// is a Foundry UI workspace only; the deployment is account-level.
// disableLocalAuth: false — ARTEX sends a static Bearer key and cannot refresh
// Entra tokens (D-20). Model availability + quota are region-dependent: verify
// before apply (RUNBOOK §1.1).

// API version 2025-06-01 (matching the projects child resource) is required
// for allowProjectManagement to be a typed property (found via live apply;
// 2024-10-01 emits BCP037 and the projects API rejects accounts created
// without allowProjectManagement).
resource foundryAccount 'Microsoft.CognitiveServices/accounts@2025-06-01' = {
  name: foundryName
  location: location
  // The projects API requires a managed identity on the account before any
  // project can be created (found via live apply: "To create projects, you
  // must enable a managed identity on your resource"). System-assigned only;
  // ARTEX authenticates with the account key, not this identity.
  identity: {
    type: 'SystemAssigned'
  }
  tags: tags
  kind: 'AIServices'
  // Account SKU is S0 — the only SKU the AIServices account type offers (found
  // via live what-if; foundrySku 'DataZoneStandard' is a DEPLOYMENT sku and is
  // rejected here with InvalidSkuId). Data-zone protection is a property of the
  // model deployment, not the account.
  sku: {
    name: 'S0'
  }
  properties: {
    disableLocalAuth: false
    // Required explicitly by the accounts API on update (found via live apply:
    // "PublicNetworkAccess is required for this resource"). ARTEX calls Foundry
    // over the public endpoint with the API key (D-20); no private endpoints
    // are in scope.
    publicNetworkAccess: 'Enabled'
    // The projects child resource requires this on the parent account (found
    // via live apply: "Project can only created under AIServices Kind account
    // with allowProjectManagement set to true").
    allowProjectManagement: true
    // The projects API also requires a custom subdomain on the account before
    // any project can be created (found via live apply: "Account must set
    // CustomSubDomainName before creating projects"). Globally unique, like
    // the other three global names (D-28); derived from the same parts so it
    // moves with resourceSuffix.
    customSubDomainName: foundryName
  }
}

resource foundryProject 'Microsoft.CognitiveServices/accounts/projects@2025-06-01' = {
  parent: foundryAccount
  name: 'artex'
  // The projects API requires an explicit location (found via live apply:
  // LocationRequired) — it must match the parent account's.
  location: location
  properties: {
    displayName: 'ARTEX'
    description: 'ARTEX workspace (UI only — the model deployment is account-level, D-20).'
  }
}

// Deployment name == the `model` value ARTEX sends (D-20). Content-filter
// policy can reject exploit-generation prompts (D-27 operational note).
resource foundryDeployment 'Microsoft.CognitiveServices/accounts/deployments@2024-10-01' = {
  parent: foundryAccount
  name: foundryModelName
  sku: {
    name: foundrySku
    capacity: foundryCapacity
  }
  properties: {
    model: {
      // The deployments API requires the model NAME inside properties.model
      // (found via live what-if: "Required property 'name' not found").
      name: foundryModelName
      format: foundryModelFormat
      version: foundryModelVersion
    }
    raiPolicyName: 'Microsoft.DefaultV2'
    versionUpgradeOption: 'OnceNewDefaultVersionAvailable'
  }
}

// ── Role assignments (least privilege) ──────────────────────────────────────

// Custom "Storage Backup Writer" — upload/read/list blobs, NO delete (D-16).
// The DEFINITION is subscription-scoped and is created idempotently by
// scripts/deploy-azure.ps1 (Bicep cannot declare one from an RG-scoped file,
// BCP139); only the ASSIGNMENT lives here, scoped to the backup container.
// Because the definition sits at subscription scope it survives `az group delete`
// (RUNBOOK §3 orphan note) — re-creating the role definition is a no-op.
var backupWriterRoleId = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  '7d9f8a2e-4b6c-4e1a-9c3d-5f8e2a6b9c10'
)

// VM MI → Storage Backup Writer, scoped to the backup CONTAINER (D-16).
resource backupWriterAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: backupContainer
  name: guid(vm.id, backupWriterRoleId, backupContainerName)
  properties: {
    roleDefinitionId: backupWriterRoleId
    principalId: vm.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

// VM MI → Key Vault Secrets User, scoped PER SECRET (D-20), is NOT declared here:
// the six secrets are created by scripts/setup-secrets.ps1 AFTER this template runs,
// so a role assignment scoped to one of them cannot resolve at deploy time (D-31).
// setup-secrets.ps1 creates each assignment immediately after storing its secret,
// preserving the same per-secret least-privilege scoping.

