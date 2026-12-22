using './main.bicep'

// Replace these example IDs with resources in the deployment subscription.
var subscriptionId = '00000000-0000-0000-0000-000000000000'
param aksClusterResourceId = '/subscriptions/${subscriptionId}/resourceGroups/rg-aks-prod/providers/Microsoft.ContainerService/managedClusters/aks-agents'
param aksVnetResourceId = '/subscriptions/${subscriptionId}/resourceGroups/rg-aks-network/providers/Microsoft.Network/virtualNetworks/vnet-aks'
param location = 'swedencentral' // Must match the existing cluster and VNets.

// Set to identityProfile.kubeletidentity.objectId from az aks show, not clientId.
param aksKubeletPrincipalId = ''
param namePrefix = 'fndagents'
param projectName = 'hosted-agents'
param snapshotStorageSku = 'Standard_ZRS'

// Create and peer a new VNet. Replace the CIDR with an unused RFC 1918 range.
param existingNetwork = null
param newVnetAddressPrefix = '10.72.0.0/23'
// For an existing VNet, replace the null above with an object like this:
// {
//   delegatedSubnetId: '/subscriptions/${subscriptionId}/resourceGroups/rg-network/providers/Microsoft.Network/virtualNetworks/vnet-agents/subnets/foundry-agents'
//   peSubnetId: '/subscriptions/${subscriptionId}/resourceGroups/rg-network/providers/Microsoft.Network/virtualNetworks/vnet-agents/subnets/private-endpoints'
// }

// Optional. Replace null with this example for a qualified EU region such as swedencentral:
// { name: 'gpt-4.1', modelName: 'gpt-4.1', modelVersion: '2025-04-14', capacity: 10 }
param model = null

param tags = {
  workload: 'foundry-hosted-agents'
  environment: 'production'
}
