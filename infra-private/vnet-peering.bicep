targetScope = 'resourceGroup'

param localVnetName string
param remoteVnetId string

resource localVnet 'Microsoft.Network/virtualNetworks@2025-07-01' existing = {
  name: localVnetName
}

resource peering 'Microsoft.Network/virtualNetworks/virtualNetworkPeerings@2025-07-01' = {
  parent: localVnet
  name: 'to-${uniqueString(toLower(remoteVnetId))}'
  properties: {
    remoteVirtualNetwork: {
      id: remoteVnetId
    }
    allowVirtualNetworkAccess: true
    allowForwardedTraffic: false
    allowGatewayTransit: false
    useRemoteGateways: false
  }
}
