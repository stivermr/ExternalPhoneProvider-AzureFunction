#Requires -Version 7.0
<#
.SYNOPSIS
    Deploys the EPP endpoint to every configured region behind one Azure Front Door endpoint.
.DESCRIPTION
    1. Deploys Front Door, then each regional Function App (resources.bicep), then the origins and route.
    2. Publishes the JavaScript package to every region.
    3. Adds the Front Door identifier URI to the app registration (existing URIs are kept) and,
       for v1 tokens, to each region's Easy Auth allowed audiences.
    4. Adds outbound OAuth federation for each region's managed identity.
    Existing encryption settings are carried through redeployments. Run
    Update-EppEncryptionCertificate.ps1 to install or rotate the encryption certificate.
.PARAMETER PackagePath
    Ready-to-deploy ZIP built by package-javascript.ps1.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $PackagePath,
    [string] $ConfigPath = (Join-Path $PSScriptRoot 'multi-region.json'),
    [string] $SubscriptionId = $env:AZURE_SUBSCRIPTION_ID,
    [string] $TenantId = $env:AZURE_TENANT_ID,
    [string] $ApplicationId = $env:EPP_APPLICATION_ID
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'scripts/EppMultiRegion.psm1') -Force

$context = Get-EppDeploymentContext -ConfigPath $ConfigPath -SubscriptionId $SubscriptionId -TenantId $TenantId -ApplicationId $ApplicationId
Connect-EppGitHubAzure -TenantId $context.TenantId -SubscriptionId $context.SubscriptionId

# Validate the package exactly as setup does before changing anything.
$package = (Resolve-Path -LiteralPath $PackagePath).Path
& $SetupModule { param($Path); Assert-EppArchive -Path $Path -Language javascript -Kind ready } $package
$packageHash = (Get-FileHash -LiteralPath $package -Algorithm SHA256).Hash.ToLowerInvariant()

$application = Get-EppAppRegistration -Context $context
$tokenVersion = Get-EppTokenVersion -Application $application
$provider = Get-EppProviderSettings -Context $context
$operatorId = Get-EppOperatorObjectId
$config = $context.Config

Write-Host "Application: $($context.ApplicationId) (v$tokenVersion access tokens)"
Write-Host "Provider:    $($provider.Provider.DisplayName) ($($provider.Provider.AuthenticationMode), $($config.endpointRegion) route)"
Write-Host "Plan:        $($config.servicePlan)"
foreach ($region in $context.Regions) {
    Write-Host ("Region:      {0,-12} {1}{2}" -f $region.Location, $region.Names.functionApp, $(if ($region.Primary) { ' (primary)' } else { '' }))
}

$encryptionSettings = @(foreach ($region in $context.Regions) { Get-EppEncryptionSettings -Context $context -Region $region })
$parameters = @{
    regions = @{ value = @(foreach ($region in $context.Regions) {
        @{ location = $region.Location; priority = $region.Priority; weight = $region.Weight; resourceNames = $region.Names }
    }) }
    frontDoor = @{ value = $config.frontDoor }
    tenantId = @{ value = $context.TenantId }
    applicationId = @{ value = $context.ApplicationId }
    callerApplicationId = @{ value = (& $SetupModule { $script:MicrosoftPhoneProviderAppId }) }
    deployerObjectId = @{ value = $operatorId }
    tokenVersion = @{ value = $tokenVersion }
    providerSettings = @{ value = $provider.Settings }
    packageBlobName = @{ value = "$packageHash.zip" }
    servicePlan = @{ value = $config.servicePlan }
    encryptionSettings = @{ value = $encryptionSettings }
}
$parameterPath = Join-Path ([IO.Path]::GetTempPath()) "epp-multiregion-$([Guid]::NewGuid().ToString('N')).parameters.json"
@{ '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'; contentVersion = '1.0.0.0'; parameters = $parameters } |
    ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $parameterPath -Encoding utf8NoBOM

$primary = $context.Regions | Where-Object Primary
$deploymentName = "epp-multiregion-$(Get-Date -Format 'yyyyMMddHHmmss')"
Write-Host 'Deploying Front Door and regional resources. This can take 10-20 minutes...' -ForegroundColor Cyan
try {
    $outputs = Invoke-EppCliJson deployment sub create --name $deploymentName --location $primary.Location `
        --template-file (Join-Path $PSScriptRoot 'infra/main.bicep') --parameters "@$parameterPath" --query properties.outputs
}
finally { Remove-Item -LiteralPath $parameterPath -Force -ErrorAction SilentlyContinue }
$frontDoorHost = $outputs['frontDoorHostName']['value']
$identifierUri = $outputs['identifierUri']['value']
$regionOutputs = @($outputs['regions']['value'])

# Publish the same package to every region.
foreach ($region in $context.Regions) {
    $names = $region.Names
    if ($config.servicePlan -eq 'FC1') {
        Invoke-EppRetry -Description "Deploying the package to $($region.Location)" -Operation {
            Invoke-EppCli functionapp deployment source config-zip --resource-group $names.resourceGroup --name $names.functionApp `
                --src $package --build-remote false --timeout 1800 --output none | Out-Null
        }
    }
    else {
        # New blob-data role assignments can take a few minutes to apply.
        Invoke-EppRetry -Description "Uploading the package to $($names.storageAccount)" -Operation {
            Invoke-EppCli storage blob upload --account-name $names.storageAccount --container-name packages `
                --name "$packageHash.zip" --file $package --auth-mode login --overwrite true --output none | Out-Null
        }
        Invoke-EppCli functionapp restart --resource-group $names.resourceGroup --name $names.functionApp --output none | Out-Null
        $siteId = Get-EppSiteId -Context $context -Region $region
        Invoke-EppRetry -Description "Syncing triggers in $($region.Location)" -Attempts 6 -Operation {
            Invoke-EppCli rest --method post --url "https://management.azure.com$siteId/syncfunctiontriggers?api-version=$ArmApiVersion" --output none | Out-Null
        }
    }
    Write-Host "$($region.Location): package $packageHash published."
}

# Entra ID only calls URLs whose host is bound to an identifier URI on the app registration.
Add-EppIdentifierUri -Application $application -IdentifierUri $identifierUri

if ($provider.Provider.AuthenticationMode -eq 'oauth') {
    foreach ($output in $regionOutputs) {
        Add-EppOutboundFederation -Context $context -Application $application -PrincipalId $output['outboundPrincipalId'] -Location $output['location']
    }
}

$endpointUrl = "https://$frontDoorHost/api/SendOtp"
$missingKeys = @(for ($i = 0; $i -lt $context.Regions.Count; $i++) {
    if (-not $encryptionSettings[$i].ContainsKey('EPP_DECRYPTION_KEY_PEM') -and -not $encryptionSettings[$i].ContainsKey('EPP_DECRYPTION_KEY_PEM_NEXT')) {
        $context.Regions[$i].Location
    }
})

$ready = $false
if (-not $missingKeys.Count) {
    for ($attempt = 1; $attempt -le 20 -and -not $ready; $attempt++) {
        try {
            $ready = (Invoke-WebRequest -Uri "https://$frontDoorHost/api/health/ready" -Method Head -TimeoutSec 30 -SkipHttpErrorCheck).StatusCode -eq 200
        }
        catch { $ready = $false }
        if (-not $ready) { Start-Sleep -Seconds 30 }
    }
}

$lines = @(
    '## EPP multi-region deployment', '',
    "- Endpoint URL: ``$endpointUrl``",
    "- Identifier URI: ``$identifierUri``",
    "- Package SHA-256: ``$packageHash``",
    "- Front Door readiness: $(if ($ready) { '200 OK' } elseif ($missingKeys.Count) { 'skipped (no encryption key yet)' } else { 'not ready yet; Front Door can take several minutes to propagate' })", ''
)
foreach ($output in $regionOutputs) { $lines += "- $($output['location']): ``$($output['functionApp'])`` (``$($output['defaultHostName'])``)" }
if ($missingKeys.Count) {
    $lines += @('', "**Next:** no encryption certificate is configured in: $($missingKeys -join ', '). Run the **Manage encryption certificate** workflow with ``import`` (reuse an existing registered certificate) or ``rotate`` (issue a new one).")
}
$lines += @('', "Set the authentication method's endpoint URL to ``$endpointUrl`` and validate in evaluation mode before moving traffic.")
Write-EppSummary -Lines $lines
