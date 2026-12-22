targetScope = 'resourceGroup'

@sealed()
type ExistingNetwork = {
  @description('Resource ID of a dedicated IPv4 /27 or larger subnet delegated to Microsoft.App/environments.')
  delegatedSubnetId: string

  @description('Resource ID of a separate private endpoint subnet in the same VNet.')
  peSubnetId: string
}

@sealed()
type ModelDeployment = {
  @description('Deployment name the agent uses to select the model.')
  @minLength(1)
  name: string

  @description('Model catalog name, for example gpt-4.1.')
  @minLength(1)
  modelName: string

  @description('Exact model version, for example 2025-04-14.')
  @minLength(1)
  modelVersion: string

  @description('Capacity units for the DataZoneStandard deployment. Check regional model quota.')
  @minValue(1)
  capacity: int
}

@description('Lowercase alphanumeric prefix for names. Keep it stable for redeployments.')
@minLength(3)
@maxLength(9)
param namePrefix string

@description('Full ARM resource ID of the existing preview-qualified AKS cluster in this subscription.')
param aksClusterResourceId string

@description('Azure region of the existing AKS cluster and both subnets, for example swedencentral.')
param location string

@description('VNet ID for the AKS sandbox node pool. Required when creating a VNet; for an existing peered VNet, set it to link DNS to both VNets.')
param aksVnetResourceId string = ''

@description('AKS kubelet identity object (principal) ID. Leave empty only if image-pull access is managed separately.')
param aksKubeletPrincipalId string = ''

@description('Existing subnet IDs, or null to create a VNet with two subnets and peer it with the AKS VNet.')
param existingNetwork ExistingNetwork?

@description('For a new VNet only: non-overlapping RFC 1918 IPv4 /23 or larger CIDR. The template carves out a /24 for Foundry and a /27 for endpoints.')
param newVnetAddressPrefix string = '10.72.0.0/23'

@description('Name of the Foundry project.')
param projectName string = 'hosted-agents'

@description('Snapshot storage redundancy. Use ZRS where available.')
@allowed([
  'Standard_ZRS'
  'Standard_LRS'
])
param snapshotStorageSku string = 'Standard_ZRS'

@description('Optional OpenAI DataZoneStandard model deployment. Null skips model creation.')
param model ModelDeployment?

@description('Tags to apply to resources that support them.')
param tags object = {}

func checkedResourceId(id string, subscriptionId string, resourceType string) string =>
  length(split(id, '/')) == 9 && startsWith(toLower(id), '/subscriptions/${toLower(subscriptionId)}/resourcegroups/') && contains(
      toLower(id),
      '/providers/${toLower(resourceType)}/'
    ) && !empty(split(id, '/')[?4] ?? '') && !empty(last(split(id, '/')))
    ? id
    : fail('Expected a full ${resourceType} resource ID in the deployment subscription.')

func parentVnetId(subnetId string, subscriptionId string) string =>
  length(split(subnetId, '/')) == 11 && toLower(split(subnetId, '/')[?9] ?? '') == 'subnets' && !empty(last(split(
      subnetId,
      '/'
    )))
    ? checkedResourceId(join(take(split(subnetId, '/'), 9), '/'), subscriptionId, 'Microsoft.Network/virtualNetworks')
    : fail('Expected a full Microsoft.Network/virtualNetworks/subnets resource ID.')

var subscriptionId = subscription().subscriptionId
var aksId = checkedResourceId(aksClusterResourceId, subscriptionId, 'Microsoft.ContainerService/managedClusters')
var aksResourceGroup = split(aksId, '/')[4]
var aksName = last(split(aksId, '/'))

var suffix = uniqueString(resourceGroup().id, namePrefix)
var nameStem = '${namePrefix}-${suffix}'
var vnetName = '${nameStem}-vnet'
var delegatedSubnetName = 'foundry-agents'
var peSubnetName = 'private-endpoints'
var createVnet = existingNetwork == null

resource vnet 'Microsoft.Network/virtualNetworks@2025-07-01' = if (createVnet) {
  name: createVnet && sameVnet
    ? fail('aksVnetResourceId must identify the existing AKS VNet, not the new Foundry VNet.')
    : vnetName
  location: location
  tags: tags
  properties: {
    addressSpace: {
      addressPrefixes: [newVnetAddressPrefix]
    }
    subnets: [
      {
        name: delegatedSubnetName
        properties: {
          addressPrefix: cidrSubnet(newVnetAddressPrefix, 24, 0)
          delegations: [
            {
              name: 'container-apps'
              properties: {
                serviceName: 'Microsoft.App/environments'
              }
            }
          ]
        }
      }
      {
        name: peSubnetName
        properties: {
          addressPrefix: cidrSubnet(cidrSubnet(newVnetAddressPrefix, 24, 1), 27, 0)
          privateEndpointNetworkPolicies: 'Enabled'
        }
      }
    ]
  }
}

var delegatedSubnetId = existingNetwork.?delegatedSubnetId ?? resourceId(
  'Microsoft.Network/virtualNetworks/subnets',
  vnetName,
  delegatedSubnetName
)
var vnetId = parentVnetId(delegatedSubnetId, subscriptionId)
var requestedPeSubnetId = existingNetwork.?peSubnetId ?? resourceId(
  'Microsoft.Network/virtualNetworks/subnets',
  vnetName,
  peSubnetName
)
var peSubnetId = toLower(parentVnetId(requestedPeSubnetId, subscriptionId)) == toLower(vnetId) && toLower(requestedPeSubnetId) != toLower(delegatedSubnetId)
  ? requestedPeSubnetId
  : fail('peSubnetId must be a different subnet in the same VNet as delegatedSubnetId.')

var aksVnetId = !empty(aksVnetResourceId)
  ? checkedResourceId(aksVnetResourceId, subscriptionId, 'Microsoft.Network/virtualNetworks')
  : createVnet ? fail('Provide aksVnetResourceId to peer the new Foundry VNet with the existing AKS VNet.') : vnetId
var sameVnet = toLower(vnetId) == toLower(aksVnetId)

module foundryToAks './vnet-peering.bicep' = if (createVnet) {
  name: '${nameStem}-peer-to-aks'
  params: {
    localVnetName: vnetName
    remoteVnetId: aksVnetId
  }
  dependsOn: [vnet]
}

module aksToFoundry './vnet-peering.bicep' = if (createVnet) {
  name: '${nameStem}-peer-to-foundry'
  scope: resourceGroup(split(aksVnetId, '/')[4])
  params: {
    localVnetName: last(split(aksVnetId, '/'))
    remoteVnetId: vnetId
  }
  dependsOn: [foundryToAks]
}

var foundryZoneNames = [
  'privatelink.cognitiveservices.azure.com'
  'privatelink.openai.azure.com'
  'privatelink.services.ai.azure.com'
]
var blobZoneName = 'privatelink.blob.${environment().suffixes.storage}'
var acrZoneName = 'privatelink.azurecr.io'
var zoneNames = concat(foundryZoneNames, [blobZoneName, acrZoneName])

resource privateDnsZones 'Microsoft.Network/privateDnsZones@2024-06-01' = [
  for zoneName in zoneNames: {
    name: zoneName
    location: 'global'
    tags: tags
  }
]

resource foundryDnsLinks 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = [
  for i in range(0, length(zoneNames)): {
    parent: privateDnsZones[i]
    name: 'vnet-${uniqueString(toLower(vnetId))}'
    location: 'global'
    properties: {
      registrationEnabled: false
      virtualNetwork: {
        id: vnetId
      }
    }
    dependsOn: [vnet]
  }
]

resource aksDnsLinks 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = [
  for i in range(0, sameVnet ? 0 : length(zoneNames)): {
    parent: privateDnsZones[i]
    name: 'vnet-${uniqueString(toLower(aksVnetId))}'
    location: 'global'
    properties: {
      registrationEnabled: false
      virtualNetwork: {
        id: aksVnetId
      }
    }
    dependsOn: [foundryDnsLinks[i]]
  }
]

resource hostingUami 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' = {
  name: '${nameStem}-hosting'
  location: location
  tags: tags
}

resource workloadUami 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' = {
  name: '${nameStem}-snapshots'
  location: location
  tags: tags
}

resource storageAccount 'Microsoft.Storage/storageAccounts@2025-06-01' = {
  name: 'st${namePrefix}${suffix}'
  location: location
  tags: tags
  kind: 'StorageV2'
  sku: {
    name: snapshotStorageSku
  }
  properties: {
    accessTier: 'Hot'
    supportsHttpsTrafficOnly: true
    minimumTlsVersion: 'TLS1_2'
    allowSharedKeyAccess: false
    allowBlobPublicAccess: false
    isHnsEnabled: false
    publicNetworkAccess: 'Disabled'
    networkAcls: {
      bypass: 'None'
      defaultAction: 'Deny'
    }
  }
}

var federatedCredentialContributor = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  '7e559ce2-48d7-4b27-9128-fa1b247f1308'
)
var storageBlobDataContributor = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  'ba92f5b4-2d11-453d-a403-e96b0029c9fe'
)
var acrPull = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '7f951dda-4ed3-4680-a7ca-43fe172d538d')

module aksAccess './aks-access.bicep' = {
  name: '${nameStem}-aks-access'
  scope: resourceGroup(aksResourceGroup)
  params: {
    aksName: aksName
    location: location
    hostingIdentityResourceId: hostingUami.id
    hostingPrincipalId: hostingUami.properties.principalId
  }
}

resource hostingFederatedCredentialAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(workloadUami.id, hostingUami.id, federatedCredentialContributor)
  scope: workloadUami
  properties: {
    roleDefinitionId: federatedCredentialContributor
    principalId: hostingUami.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource workloadBlobAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(storageAccount.id, workloadUami.id, storageBlobDataContributor)
  scope: storageAccount
  properties: {
    roleDefinitionId: storageBlobDataContributor
    principalId: workloadUami.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

module blobPrivateLink './private-endpoint.bicep' = {
  name: '${nameStem}-blob-private-link'
  params: {
    name: '${nameStem}-blob-pe'
    location: location
    subnetId: peSubnetId
    targetResourceId: storageAccount.id
    subresource: 'blob'
    zoneNames: [blobZoneName]
    tags: tags
  }
  dependsOn: [foundryDnsLinks, aksDnsLinks, aksToFoundry]
}

resource foundryAccount 'Microsoft.CognitiveServices/accounts@2026-07-15-preview' = {
  name: '${nameStem}-ai'
  location: location
  tags: tags
  kind: 'AIServices'
  sku: {
    name: 'S0'
  }
  identity: {
    type: 'SystemAssigned, UserAssigned'
    userAssignedIdentities: {
      '${hostingUami.id}': {}
    }
  }
  properties: {
    allowProjectManagement: true
    customSubDomainName: '${nameStem}-ai'
    disableLocalAuth: true
    publicNetworkAccess: 'Disabled'
    networkInjections: [
      {
        scenario: 'agent'
        subnetArmId: delegatedSubnetId
        useMicrosoftManagedNetwork: false
      }
    ]
    agentHostingConfigurations: [
      {
        hostingType: 'ManagedCluster'
        name: 'default'
        clusterResourceId: aksId
        hostingManagementIdentityResourceId: hostingUami.id
        storageAccountResourceId: storageAccount.id
        workloadIdentityResourceId: workloadUami.id
      }
    ]
  }
  dependsOn: [aksAccess, hostingFederatedCredentialAccess, workloadBlobAccess, blobPrivateLink]
}

resource foundryProject 'Microsoft.CognitiveServices/accounts/projects@2026-07-15-preview' = {
  name: projectName
  parent: foundryAccount
  location: location
  tags: tags
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    displayName: projectName
    description: 'Private hosted agents on customer-managed AKS.'
  }
}

resource modelDeployment 'Microsoft.CognitiveServices/accounts/deployments@2026-07-15-preview' = if (model != null) {
  name: model!.name
  parent: foundryAccount
  sku: {
    name: 'DataZoneStandard'
    capacity: model!.capacity
  }
  properties: {
    model: {
      format: 'OpenAI'
      name: model!.modelName
      version: model!.modelVersion
    }
  }
}

resource acr 'Microsoft.ContainerRegistry/registries@2025-11-01' = {
  name: 'cr${namePrefix}${suffix}'
  location: location
  tags: tags
  sku: {
    name: 'Premium'
  }
  properties: {
    adminUserEnabled: false
    anonymousPullEnabled: false
    publicNetworkAccess: 'Disabled'
    networkRuleBypassOptions: 'None'
    roleAssignmentMode: 'LegacyRegistryPermissions'
    policies: {
      azureADAuthenticationAsArmPolicy: {
        status: 'enabled'
      }
    }
  }
}

resource kubeletAcrPull 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(aksKubeletPrincipalId)) {
  name: guid(acr.id, toLower(aksKubeletPrincipalId), acrPull)
  scope: acr
  properties: {
    roleDefinitionId: acrPull
    principalId: aksKubeletPrincipalId
    principalType: 'ServicePrincipal'
  }
}

resource projectAcrPull 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(acr.id, foundryProject.id, acrPull)
  scope: acr
  properties: {
    roleDefinitionId: acrPull
    principalId: foundryProject.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

module acrPrivateLink './private-endpoint.bicep' = {
  name: '${nameStem}-acr-private-link'
  params: {
    name: '${nameStem}-acr-pe'
    location: location
    subnetId: peSubnetId
    targetResourceId: acr.id
    subresource: 'registry'
    zoneNames: [acrZoneName]
    tags: tags
  }
  // Avoid concurrent endpoint writes against the same subnet.
  dependsOn: [blobPrivateLink]
}

module foundryPrivateLink './private-endpoint.bicep' = {
  name: '${nameStem}-foundry-private-link'
  params: {
    name: '${nameStem}-foundry-pe'
    location: location
    subnetId: peSubnetId
    targetResourceId: foundryAccount.id
    subresource: 'account'
    zoneNames: foundryZoneNames
    tags: tags
  }
  dependsOn: [acrPrivateLink]
}

resource registryConnection 'Microsoft.CognitiveServices/accounts/projects/connections@2026-07-15-preview' = {
  parent: foundryProject
  name: 'agent-registry'
  properties: {
    category: 'ContainerRegistry'
    authType: 'ManagedIdentity'
    target: acr.properties.loginServer
    isSharedToAll: false
    credentials: {
      clientId: foundryProject.identity.principalId
      resourceId: acr.id
    }
    metadata: {
      ResourceId: acr.id
    }
  }
  dependsOn: [projectAcrPull, kubeletAcrPull, foundryPrivateLink]
}

output foundryProjectId string = foundryProject.id
output foundryProjectEndpoint string = 'https://${foundryAccount.name}.services.ai.azure.com/api/projects/${foundryProject.name}'
output modelDeploymentName string = model.?name ?? ''
output registryConnectionId string = registryConnection.id
output acrId string = acr.id
output acrLoginServer string = acr.properties.loginServer
output snapshotStorageAccountId string = storageAccount.id
output virtualNetworkId string = vnetId
output foundryDelegatedSubnetId string = delegatedSubnetId
output privateEndpointSubnetId string = peSubnetId
