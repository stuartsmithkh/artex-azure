// ARTEX-on-Azure — infrastructure.
// Contract: docs/ARCHITECTURE.md ("Azure resources"), docs/DECISIONS.md (D-01..D-27),
// docs/SECURITY.md. All resources tagged project=artex, managed-by=bicep.
// sshPublicKey is a REQUIRED parameter with no default (D-06): it is passed at deploy
// time by scripts/deploy-azure.ps1 ($env:ARTEX_SSH_PUBKEY / prompt) or CI (repo secret),
// and never appears in main.bicepparam or any committed file.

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

// Ubuntu 24.04 LTS gen2 image reference (D-25d). allowExtensionOperations is an
// IMAGE FEATURE, not a VM property — nothing to set here (D-25d).
param imagePublisher string = 'Canonical'
param imageOffer string = '0001-com-ubuntu-server-noble'
param imageSku string = '24_04-lts-gen2'
@description('Image version. D-12: pin before first apply; "latest" only for what-if rehearsal.')
param imageVersion string = 'latest'

// Azure AI Foundry model deployment (D-20 mechanism, D-27 defaults).
param foundryModelName string = 'gpt-6-luna'
param foundryModelVersion string = '2026-09-22'
param foundryModelFormat string = 'OpenAI'
param foundrySku string = 'DataZoneStandard'
@description('Deployment capacity = TPM rate limit (D-27c: 50 = 50k TPM).')
param foundryCapacity int = 50

@description('VM admin username (SSH user; cloud-init AllowUsers matches it).')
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
    sourcePortRanges: ['*']
    sourceAddressPrefixes: ['168.63.129.0/24']
    destinationPortRanges: ['*']
    destinationAddressPrefixes: ['*']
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
    name: 'Standard' // Dynamic, Standard SKU (D-05)
  }
  properties: {
    publicIPAllocationMethod: 'Dynamic'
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

resource keyVault 'Microsoft.KeyVault/vaults@2024-04-01-preview' = {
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

resource foundryAccount 'Microsoft.CognitiveServices/accounts@2024-10-01' = {
  name: foundryName
  location: location
  tags: tags
  kind: 'AIServices'
  sku: {
    name: foundrySku
    capacity: foundryCapacity
  }
  properties: {
    disableLocalAuth: false
  }
}

resource foundryProject 'Microsoft.CognitiveServices/accounts/projects@2025-06-01' = {
  parent: foundryAccount
  name: 'artex'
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
      format: foundryModelFormat
      version: foundryModelVersion
    }
    raiPolicyName: 'Microsoft.DefaultV2'
    versionUpgradeOption: 'OnceNewDefaultVersionAvailable'
  }
}

// ── Role assignments (least privilege) ──────────────────────────────────────

// Custom "Storage Backup Writer" — upload/read/list blobs, NO delete (D-16).
// Subscription-scoped definition; assignments are scoped to the backup container.
// Survives `az group delete` (RUNBOOK §3 orphan note).
resource backupWriterRole 'Microsoft.Authorization/roleDefinitions@2022-04-01' = {
  name: '7d9f8a2e-4b6c-4e1a-9c3d-5f8e2a6b9c10'
  properties: {
    roleName: 'ARTEX Storage Backup Writer'
    description: 'Upload/read/list blobs on the ARTEX backup container. No delete — a compromised VM cannot destroy its own backups (D-16).'
    type: 'CustomRole'
    assignableScopes: [
      subscription().subscriptionId
    ]
    permissions: [
      {
        dataActions: [
          'Microsoft.Storage/storageAccounts/blobServices/containers/blobs/read' // read + list + download
          'Microsoft.Storage/storageAccounts/blobServices/containers/blobs/write' // create / overwrite / block upload
        ]
        notDataActions: []
        notActions: []
      }
    ]
  }
}

// VM MI → Storage Backup Writer, scoped to the backup CONTAINER (D-16).
resource backupWriterAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: backupContainer
  name: guid(vm.id, backupWriterRole.id, backupContainerName)
  properties: {
    roleDefinitionId: backupWriterRole.id
    principalId: vm.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

// VM MI → Key Vault Secrets User, scoped PER SECRET (the six secrets below, D-20).
// Bicep requires a resource reference for `scope` and resource arrays only
// accept `for` loops, so each assignment is an explicit declaration — one per
// secret, no loop.
var keyVaultSecretsUserRole = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'a40ae570-6f16-4489-8f58-12d1b043fa4f') // built-in: Key Vault Secrets User

resource kvSecretPgPassword 'Microsoft.KeyVault/vaults/secrets@2024-04-01-preview' existing = {
  parent: keyVault
  name: 'artex-pg-password'
}
resource kvSecretRunnerToken 'Microsoft.KeyVault/vaults/secrets@2024-04-01-preview' existing = {
  parent: keyVault
  name: 'artex-runner-token'
}
resource kvSecretSecretKey 'Microsoft.KeyVault/vaults/secrets@2024-04-01-preview' existing = {
  parent: keyVault
  name: 'artex-secret-key'
}
resource kvSecretFoundryKey 'Microsoft.KeyVault/vaults/secrets@2024-04-01-preview' existing = {
  parent: keyVault
  name: 'artex-foundry-key'
}
resource kvSecretFoundryEndpoint 'Microsoft.KeyVault/vaults/secrets@2024-04-01-preview' existing = {
  parent: keyVault
  name: 'artex-foundry-endpoint'
}
resource kvSecretFoundryModel 'Microsoft.KeyVault/vaults/secrets@2024-04-01-preview' existing = {
  parent: keyVault
  name: 'artex-foundry-model'
}

resource kvSecretsUserAssignPgPassword 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: kvSecretPgPassword
  name: guid(keyVault.id, 'artex-pg-password', 'KeyVaultSecretsUser')
  properties: {
    roleDefinitionId: keyVaultSecretsUserRole
    principalId: vm.identity.principalId
    principalType: 'ServicePrincipal'
  }
}
resource kvSecretsUserAssignRunnerToken 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: kvSecretRunnerToken
  name: guid(keyVault.id, 'artex-runner-token', 'KeyVaultSecretsUser')
  properties: {
    roleDefinitionId: keyVaultSecretsUserRole
    principalId: vm.identity.principalId
    principalType: 'ServicePrincipal'
  }
}
resource kvSecretsUserAssignSecretKey 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: kvSecretSecretKey
  name: guid(keyVault.id, 'artex-secret-key', 'KeyVaultSecretsUser')
  properties: {
    roleDefinitionId: keyVaultSecretsUserRole
    principalId: vm.identity.principalId
    principalType: 'ServicePrincipal'
  }
}
resource kvSecretsUserAssignFoundryKey 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: kvSecretFoundryKey
  name: guid(keyVault.id, 'artex-foundry-key', 'KeyVaultSecretsUser')
  properties: {
    roleDefinitionId: keyVaultSecretsUserRole
    principalId: vm.identity.principalId
    principalType: 'ServicePrincipal'
  }
}
resource kvSecretsUserAssignFoundryEndpoint 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: kvSecretFoundryEndpoint
  name: guid(keyVault.id, 'artex-foundry-endpoint', 'KeyVaultSecretsUser')
  properties: {
    roleDefinitionId: keyVaultSecretsUserRole
    principalId: vm.identity.principalId
    principalType: 'ServicePrincipal'
  }
}
resource kvSecretsUserAssignFoundryModel 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: kvSecretFoundryModel
  name: guid(keyVault.id, 'artex-foundry-model', 'KeyVaultSecretsUser')
  properties: {
    roleDefinitionId: keyVaultSecretsUserRole
    principalId: vm.identity.principalId
    principalType: 'ServicePrincipal'
  }
}
