@description('Your Microsoft Entra tenant Id')
param tenantId string = tenant().tenantId

@description('Length for generated passwords that are stored in Key Vault')
@minValue(14)
param passwordLength int = 16

@description('Administrator login for the managed Azure SQL and PostgreSQL demo databases.')
param managedDatabaseAdminUsername string = 'arcboxadmin'

@description('Use the Azure SQL Database serverless free offer. Disable this when the subscription free database is already allocated.')
param useAzureSqlFreeLimit bool = true

@description('Username for Windows account')
param windowsAdminUsername string = 'AZAdmin'

@description('Enable automatic logon into ArcBox Virtual Machine')
param vmAutologon bool = true

@description('Override default RDP port using this parameter. Default is 3389. No changes will be made to the client VM.')
param rdpPort string = '3389'

@description('SQL Server edition to deploy. Valid values are: \'Developer\', \'Standard\', \'Enterprise\'')
@allowed([
  'Developer'
  'Enterprise'
])
param sqlServerEdition string = 'Developer'

@description('Target GitHub account')
param githubAccount string = 'ob1juan'

@description('Target GitHub repository name (under githubAccount)')
param githubRepo string = 'azurelocaldemo'

@description('Path inside the repo to the Azure Local lab root (no leading slash, trailing slash required)')
param githubRepoPath string = 'azurelocal/'

@description('Target GitHub branch')
param githubBranch string = 'main'

@description('Choice to deploy Bastion to connect to the client VM')
param deployBastion bool = true

@description('Bastion host Sku name. The Developer SKU is currently supported in a limited number of regions: https://learn.microsoft.com/azure/bastion/quickstart-developer-sku')
@allowed([
  'Basic'
  'Standard'
  'Developer'
])
param bastionSku string = 'Basic'

@description('Seed suffix used for deterministic generated credentials')
param guid string = substring(uniqueString(resourceGroup().id), 0, 4)

@description('Azure region for the lab compute, networking, and workload storage.')
param location string = 'centralus'

@description('Supported Azure Local registration region. This does not change the location of lab compute or workload storage.')
@allowed([
  'australiaeast'
  'southcentralus'
  'eastus'
  'uksouth'
  'ukwest'
  'germanywestcentral'
  'westeurope'
  'southeastasia'
  'canadacentral'
  'japaneast'
  'centralindia'
])
param azureLocalRegion string = 'eastus'

@description('Run Azure Local bootstrap. Disable only to stage or repair Azure infrastructure; infrastructure-only deployment is not a completed lab.')
param bootstrapEnabled bool = true

@description('Tenant-specific object ID of the Microsoft.AzureStackHCI Resource Provider enterprise application (application ID 1412d89f-b8a8-4111-b4fd-e82905cbd85d). The deployment wrapper resolves this automatically.')
@minLength(36)
@maxLength(36)
param hciResourceProviderObjectId string

@description('Use this parameter to enable or disable debug mode for the automation scripts on the client VM, effectively configuring PowerShell ErrorActionPreference to Break. Intended for use when troubleshooting automation scripts. Default is false.')
param debugEnabled bool = false

@description('Name of the NAT Gateway')
param natGatewayName string = '${namingPrefix}-NatGateway'

@maxLength(7)
@minLength(1)
@description('One to seven alphanumeric characters, starting with a letter. All lab Windows and Linux server names remain shorter than 15 characters.')
param namingPrefix string = 'AzLocal'

@minLength(3)
@maxLength(24)
@description('Azure Migrate project resource name. Azure Migrate allows only letters, numbers, and hyphens, so the default uses `Migration-Test` as the resource-safe form of `Migration Test`.')
param migrateProjectName string = 'AzureLocal-Test'

param autoShutdownEnabled bool = true
param autoShutdownTime string = '1800' // The time for auto-shutdown in HHmm format (24-hour clock)
@description('Timezone for the auto-shutdown schedule. Uses Windows timezone IDs as accepted by Azure DevTest Labs.')
@allowed([
  'UTC'
  'Hawaiian Standard Time'
  'Alaskan Standard Time'
  'Pacific Standard Time'
  'Mountain Standard Time'
  'Central Standard Time'
  'Eastern Standard Time'
  'Atlantic Standard Time'
  'E. South America Standard Time'
  'Argentina Standard Time'
  'Greenwich Standard Time'
  'GMT Standard Time'
  'W. Europe Standard Time'
  'Central Europe Standard Time'
  'Romance Standard Time'
  'South Africa Standard Time'
  'E. Africa Standard Time'
  'Arabian Standard Time'
  'Russian Standard Time'
  'India Standard Time'
  'China Standard Time'
  'Singapore Standard Time'
  'Tokyo Standard Time'
  'AUS Eastern Standard Time'
  'New Zealand Standard Time'
])
param autoShutdownTimezone string = 'Central Standard Time'
param autoShutdownEmailRecipient string = ''

@description('Option to enable spot pricing for the ArcBox Client VM')
param enableAzureSpotPricing bool = false

@description('The availability zone for the Virtual Machine, public IP, and data disk for the ArcBox client VM')
@allowed([
  '1'
  '2'
  '3'
])
param zones string = '1'

@description('Non-overlapping address prefix assigned to the Azure Virtual WAN hub.')
param virtualHubAddressPrefix string = '10.20.0.0/23'

var templateBaseUrl = 'https://raw.githubusercontent.com/${githubAccount}/${githubRepo}/${githubBranch}/${githubRepoPath}'
var randomSeed = uniqueString(resourceGroup().id, guid)
var generatedWindowsAdminPassword = 'Aa1!${substring(base64('${randomSeed}-windows'), 0, passwordLength - 4)}'
var generatedManagedDatabasePassword = 'Aa1!${substring(base64('${randomSeed}-managed-databases'), 0, passwordLength - 4)}'
var hyperVNetworkAddressPrefix = '10.10.1.0/24'
var ubuntuVpnGatewayIp = '10.10.1.102'
var flavor = 'ITPro'
var customerUsageAttributionDeploymentName = 'c4a26bed-72cb-415d-91a3-e2577c7c92f5'
var migrateUtilityStorageAccountName = 'mig${uniqueString(resourceGroup().id, migrateProjectName)}'

module deploymentPrerequisites 'prerequisites/networkFeatures.bicep' = {
  name: 'deploymentPrerequisites'
  scope: subscription()
}

resource migrateUtilityStorageAccount 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: migrateUtilityStorageAccountName
  location: location
  sku: {
    name: 'Standard_LRS'
  }
  kind: 'StorageV2'
  properties: {
    accessTier: 'Hot'
    allowBlobPublicAccess: false
    allowSharedKeyAccess: true
    minimumTlsVersion: 'TLS1_2'
    publicNetworkAccess: 'Disabled'
    supportsHttpsTrafficOnly: true
    networkAcls: {
      bypass: 'AzureServices,Logging,Metrics'
      defaultAction: 'Deny'
      ipRules: []
      virtualNetworkRules: []
    }
  }
}

// Derive a stable VPN key from Azure-generated random key material so incremental redeployments
// do not rotate the tunnel secret unexpectedly.
var generatedVpnSharedKey = 'Vw1!${sys.guid(migrateUtilityStorageAccount.listKeys().keys[0].value, 'vwan-vpn')}'

resource migrateUtilityBlobService 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' = {
  parent: migrateUtilityStorageAccount
  name: 'default'
  properties: {
    deleteRetentionPolicy: {
      enabled: false
    }
    containerDeleteRetentionPolicy: {
      enabled: false
    }
    restorePolicy: {
      enabled: false
    }
  }
}

resource migrateUtilityFileService 'Microsoft.Storage/storageAccounts/fileServices@2023-05-01' = {
  parent: migrateUtilityStorageAccount
  name: 'default'
  properties: {
    shareDeleteRetentionPolicy: {
      enabled: false
    }
  }
}

resource migrateProject 'Microsoft.Migrate/migrateProjects@2020-05-01' = {
  name: migrateProjectName
  location: location
  properties: {
    publicNetworkAccess: 'Enabled'
    utilityStorageAccountId: migrateUtilityStorageAccount.id
  }
}

// The migrateProject resource on its own creates an empty project: its read-only `registeredTools`
// property is populated by registering solution child resources, which the portal normally creates
// behind the scenes. Without these solutions the Azure Migrate tools (Discovery and assessment,
// Migration and modernization) never appear and discovered/assessment data has nowhere to land,
// which is why the project looks half-configured. These three Server* solutions mirror what the
// portal registers for a new server-migration project.
resource serverDiscoverySolution 'Microsoft.Migrate/migrateProjects/solutions@2018-09-01-preview' = {
  parent: migrateProject
  name: 'Servers-Discovery-ServerDiscovery'
  properties: {
    tool: 'ServerDiscovery'
    purpose: 'Discovery'
    goal: 'Servers'
    status: 'Active'
  }
}

resource serverAssessmentSolution 'Microsoft.Migrate/migrateProjects/solutions@2018-09-01-preview' = {
  parent: migrateProject
  name: 'Servers-Assessment-ServerAssessment'
  properties: {
    tool: 'ServerAssessment'
    purpose: 'Assessment'
    goal: 'Servers'
    status: 'Active'
  }
}

resource serverMigrationSolution 'Microsoft.Migrate/migrateProjects/solutions@2018-09-01-preview' = {
  parent: migrateProject
  name: 'Servers-Migration-ServerMigration'
  properties: {
    tool: 'ServerMigration'
    purpose: 'Migration'
    goal: 'Servers'
    status: 'Active'
  }
}

resource storagePrivateDnsZone 'Microsoft.Network/privateDnsZones@2020-06-01' = {
  name: 'privatelink.blob.${environment().suffixes.storage}'
  location: 'global'
}

resource storagePrivateDnsZoneVnetLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2020-06-01' = {
  parent: storagePrivateDnsZone
  name: '${namingPrefix}-storage-vnet-link'
  location: 'global'
  properties: {
    registrationEnabled: false
    virtualNetwork: {
      id: mgmtArtifactsAndPolicyDeployment.outputs.vnetId
    }
  }
}

resource storagePrivateEndpoint 'Microsoft.Network/privateEndpoints@2024-05-01' = {
  name: '${migrateUtilityStorageAccountName}-blob-pe'
  location: location
  properties: {
    subnet: {
      id: mgmtArtifactsAndPolicyDeployment.outputs.subnetId
    }
    privateLinkServiceConnections: [
      {
        name: '${migrateUtilityStorageAccountName}-blob-plsc'
        properties: {
          privateLinkServiceId: migrateUtilityStorageAccount.id
          groupIds: ['blob']
        }
      }
    ]
  }
}

resource storagePrivateEndpointDnsZoneGroup 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2024-05-01' = {
  parent: storagePrivateEndpoint
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [
      {
        name: 'privatelink-blob-core-windows-net'
        properties: {
          privateDnsZoneId: storagePrivateDnsZone.id
        }
      }
    ]
  }
}

module clientVmDeployment 'clientVm/clientVm.bicep' = {
  name: 'clientVmDeployment'
  params: {
    windowsAdminUsername: windowsAdminUsername
    windowsAdminPassword: generatedWindowsAdminPassword
    subnetId: mgmtArtifactsAndPolicyDeployment.outputs.subnetId
    deployBastion: deployBastion
    location: location
    namingPrefix: namingPrefix
    autoShutdownEnabled: autoShutdownEnabled
    autoShutdownTime: autoShutdownTime
    autoShutdownTimezone: autoShutdownTimezone
    autoShutdownEmailRecipient: empty(autoShutdownEmailRecipient) ? null : autoShutdownEmailRecipient
    zones: zones
    enableAzureSpotPricing: enableAzureSpotPricing
  }
}

module mgmtArtifactsAndPolicyDeployment 'mgmt/mgmtArtifacts.bicep' = {
  name: 'mgmtArtifactsAndPolicyDeployment'
  dependsOn: [
    deploymentPrerequisites
  ]
  params: {
    flavor: flavor
    deployBastion: deployBastion
    bastionSku: bastionSku
    location: location
    namingPrefix: namingPrefix
    natGatewayName: natGatewayName
    enableSiteToSiteVpn: true
  }
}

module virtualWanDeployment 'network/virtualWan.bicep' = {
  params: {
    location: location
    namingPrefix: namingPrefix
    connectedVnetId: mgmtArtifactsAndPolicyDeployment.outputs.vnetId
    vpnSitePublicIp: clientVmDeployment.outputs.publicIP
    vpnSharedKey: generatedVpnSharedKey
    azureVnetAddressPrefix: mgmtArtifactsAndPolicyDeployment.outputs.vnetAddressPrefix
    hyperVNetworkAddressPrefix: hyperVNetworkAddressPrefix
    virtualHubAddressPrefix: virtualHubAddressPrefix
  }
}

module managedDatabases 'data/managedDatabases.bicep' = {
  params: {
    location: location
    namingPrefix: namingPrefix
    administratorLogin: managedDatabaseAdminUsername
    administratorLoginPassword: generatedManagedDatabasePassword
    useAzureSqlFreeLimit: useAzureSqlFreeLimit
  }
}

module customerUsageAttribution 'mgmt/customerUsageAttribution.bicep' = {
  name: 'pid-${customerUsageAttributionDeploymentName}'
  params: {
  }
}

// Grant the client VM's managed identity subscription permissions before Bootstrap starts.
module arcOnboardingSubRoleAssignment 'clientVm/arcOnboardingSubRoleAssignment.bicep' = {
  name: 'arcOnboardingSubRoleAssignment'
  scope: subscription()
  params: {
    principalId: clientVmDeployment.outputs.vmPrincipalId
  }
}

module clientVmBootstrapDeployment 'clientVm/clientVmBootstrap.bicep' = if (bootstrapEnabled) {
  name: 'clientVmBootstrapDeployment'
  dependsOn: [
    arcOnboardingSubRoleAssignment
  ]
  params: {
    vmName: '${namingPrefix}-Host'
    windowsAdminUsername: windowsAdminUsername
    windowsAdminPasswordBase64: base64(generatedWindowsAdminPassword)
    managedDatabaseAdminUsername: managedDatabaseAdminUsername
    managedDatabaseAdminPasswordBase64: base64(generatedManagedDatabasePassword)
    azureSqlServerFqdn: managedDatabases.outputs.sqlServerFqdn
    azureSqlDatabaseName: managedDatabases.outputs.sqlDatabaseName
    azurePostgresqlServerFqdn: managedDatabases.outputs.postgresqlServerFqdn
    azurePostgresqlDatabaseName: managedDatabases.outputs.postgresqlDatabaseName
    vpnSharedKeyBase64: base64(generatedVpnSharedKey)
    vpnSitePublicIp: clientVmDeployment.outputs.publicIP
    vpnGatewayPublicIp: virtualWanDeployment.outputs.vpnGatewayPublicIp
    azureVnetAddressPrefix: mgmtArtifactsAndPolicyDeployment.outputs.vnetAddressPrefix
    hyperVNetworkAddressPrefix: hyperVNetworkAddressPrefix
    ubuntuVpnGatewayIp: ubuntuVpnGatewayIp
    tenantId: tenantId
    templateBaseUrl: templateBaseUrl
    flavor: flavor
    location: location
    vmAutologon: vmAutologon
    rdpPort: rdpPort
    namingPrefix: namingPrefix
    debugEnabled: debugEnabled
    autoShutdownEnabled: autoShutdownEnabled
    autoShutdownTimezone: autoShutdownTimezone
    sqlServerEdition: sqlServerEdition
    azureLocalRegion: azureLocalRegion
    hciResourceProviderObjectId: hciResourceProviderObjectId
  }
}

output clientVmLogonUserName string = ''
output centralKeyVaultId string = mgmtArtifactsAndPolicyDeployment.outputs.keyVaultId
output centralKeyVaultName string = mgmtArtifactsAndPolicyDeployment.outputs.keyVaultName
output azureMigrateProjectId string = migrateProject.id
output azureMigrateProjectName string = migrateProject.name
output logAnalyticsWorkspaceId string = mgmtArtifactsAndPolicyDeployment.outputs.logAnalyticsWorkspaceId
output vmInsightsDataCollectionRuleId string = mgmtArtifactsAndPolicyDeployment.outputs.vmInsightsDataCollectionRuleId
output azureSqlServerFqdn string = managedDatabases.outputs.sqlServerFqdn
output azureSqlDatabaseName string = managedDatabases.outputs.sqlDatabaseName
output azurePostgresqlServerFqdn string = managedDatabases.outputs.postgresqlServerFqdn
output azurePostgresqlDatabaseName string = managedDatabases.outputs.postgresqlDatabaseName
output virtualWanId string = virtualWanDeployment.outputs.virtualWanId
output virtualHubId string = virtualWanDeployment.outputs.virtualHubId
output virtualHubFirewallId string = virtualWanDeployment.outputs.firewallId
output virtualWanVpnGatewayId string = virtualWanDeployment.outputs.vpnGatewayId
output virtualWanVpnGatewayPublicIp string = virtualWanDeployment.outputs.vpnGatewayPublicIp
output hyperVSitePublicIp string = clientVmDeployment.outputs.publicIP
output azureLocalSitePublicIp string = clientVmDeployment.outputs.publicIP
output azureLocalNodeName string = '${namingPrefix}-node'
output azureLocalClusterName string = '${namingPrefix}-cl'
output azureLocalRegistrationRegion string = azureLocalRegion
