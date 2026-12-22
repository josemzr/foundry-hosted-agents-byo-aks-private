targetScope = 'resourceGroup'

param aksName string
param location string
param hostingIdentityResourceId string
param hostingPrincipalId string

resource aks 'Microsoft.ContainerService/managedClusters@2026-06-01' existing = {
  name: aksName
}

var principalId = toLower(location) == toLower(aks.location)
  ? hostingPrincipalId
  : fail('The requested location (${location}) must match the AKS cluster region (${aks.location}).')

var aksRoles = [
  'acdd72a7-3385-48ef-bd42-f606fba81ae7' // Reader
  '85cb6faf-e071-4c9b-8136-154b5a04f717' // Kubernetes Extension Contributor
]

resource hostingAksAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = [
  for role in aksRoles: {
    name: guid(aks.id, hostingIdentityResourceId, role)
    scope: aks
    properties: {
      roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', role)
      principalId: principalId
      principalType: 'ServicePrincipal'
    }
  }
]
