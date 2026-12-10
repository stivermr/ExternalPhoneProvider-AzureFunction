// Multi-region EPP deployment: one Front Door endpoint routing to a Function App per region.
// Each region reuses the single-region template in setup/infra/resources.bicep.
targetScope = 'subscription'

@description('Regions: [{ location, priority, weight, resourceNames }]. resourceNames matches the setup naming scheme.')
param regions array

@description('Front Door placement: { resourceGroup, location, profileName, endpointName }.')
param frontDoor object

param tenantId string
param applicationId string
param callerApplicationId string
param deployerObjectId string
@allowed([1, 2])
param tokenVersion int
param providerSettings object
param packageBlobName string
@allowed(['FC1', 'EP1'])
param servicePlan string = 'EP1'

@description('Per-region encryption app settings to preserve, in the same order as regions.')
param encryptionSettings array

param healthProbePath string = '/api/health/ready'

var tags = {
  managedBy: 'EPP-MultiRegion'
  eppApplicationId: applicationId
  eppLanguage: 'javascript'
  eppServicePlan: servicePlan
}

resource frontDoorGroup 'Microsoft.Resources/resourceGroups@2024-03-01' = {
  name: frontDoor.resourceGroup
  location: frontDoor.location
  tags: tags
}

module frontDoorProfile 'frontdoor-profile.bicep' = {
  name: 'epp-frontdoor-profile'
  scope: frontDoorGroup
  params: {
    profileName: frontDoor.profileName
    endpointName: frontDoor.endpointName
    tags: tags
  }
}

// Entra ID binds the endpoint URL host to an identifier URI. With v1 tokens, that URI is also
// the token audience, so Easy Auth must accept it.
var frontDoorIdentifierUri = 'api://${frontDoorProfile.outputs.hostName}/${applicationId}'

resource regionGroups 'Microsoft.Resources/resourceGroups@2024-03-01' = [for region in regions: {
  name: region.resourceNames.resourceGroup
  location: region.location
  tags: tags
}]

module regional '../../setup/infra/resources.bicep' = [for (region, i) in regions: {
  name: 'epp-region-${region.location}'
  scope: regionGroups[i]
  params: {
    resourceNames: region.resourceNames
    location: region.location
    tenantId: tenantId
    applicationId: applicationId
    callerApplicationId: callerApplicationId
    deployerObjectId: deployerObjectId
    tokenVersion: tokenVersion
    providerSettings: providerSettings
    packageBlobName: packageBlobName
    language: 'javascript'
    servicePlan: servicePlan
    frontDoorId: frontDoorProfile.outputs.frontDoorId
    additionalAudiences: tokenVersion == 2 ? [] : [frontDoorIdentifierUri]
    authExcludedPaths: [healthProbePath]
    encryptionSettings: encryptionSettings[i]
  }
}]

module frontDoorRoutes 'frontdoor-routes.bicep' = {
  name: 'epp-frontdoor-routes'
  scope: frontDoorGroup
  params: {
    profileName: frontDoor.profileName
    endpointName: frontDoor.endpointName
    healthProbePath: healthProbePath
    origins: [for (region, i) in regions: {
      name: region.location
      hostName: regional[i].outputs.defaultHostName
      priority: region.priority
      weight: region.weight
    }]
  }
}

output frontDoorHostName string = frontDoorProfile.outputs.hostName
output endpointUrl string = 'https://${frontDoorProfile.outputs.hostName}/api/SendOtp'
output identifierUri string = frontDoorIdentifierUri
output regions array = [for (region, i) in regions: {
  location: region.location
  resourceGroup: region.resourceNames.resourceGroup
  functionApp: regional[i].outputs.functionAppName
  keyVault: regional[i].outputs.keyVaultName
  storageAccount: regional[i].outputs.storageAccountName
  outboundPrincipalId: regional[i].outputs.outboundPrincipalId
  defaultHostName: regional[i].outputs.defaultHostName
}]
