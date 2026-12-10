#Requires -Version 7.0
# Offline tests for the multi-region deployment helpers. Azure CLI is replaced with a recorder.
param([string] $TemplatePath)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$module = Import-Module (Join-Path $PSScriptRoot '../scripts/EppMultiRegion.psm1') -Force -PassThru
$directory = Join-Path ([IO.Path]::GetTempPath()) "epp-multiregion-tests-$([Guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $directory | Out-Null
try {
    & $module {
        param($Directory, $TemplatePath, $SampleConfig)

        function script:Assert($Condition, [string] $Message) { if (-not $Condition) { throw $Message } }
        function script:Assert-Throws([scriptblock] $Action, [string] $Pattern) {
            try { $null = & $Action }
            catch {
                Assert ($_.Exception.Message -match $Pattern) "Unexpected failure: $($_.Exception.Message)"
                return
            }
            throw "Expected failure matching '$Pattern'."
        }
        function script:Write-Config([hashtable] $Config) {
            $path = Join-Path $Directory "$([Guid]::NewGuid().ToString('N')).json"
            $Config | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $path -Encoding utf8NoBOM
            return $path
        }
        function script:New-Config {
            $config = Get-Content -LiteralPath $SampleConfig -Raw | ConvertFrom-Json -AsHashtable
            $config['provider'] = 'infobip'
            return $config
        }
        $subscription = '11111111-1111-1111-1111-111111111111'
        $tenant = '22222222-2222-2222-2222-222222222222'
        $application = '33333333-3333-3333-3333-333333333333'

        # The checked-in sample must be completed before use.
        $context = $null
        Assert-Throws {
            $sample = Get-EppDeploymentContext -ConfigPath $SampleConfig -SubscriptionId $subscription -TenantId $tenant -ApplicationId $application
            Get-EppProviderSettings -Context $sample
        } 'Unknown provider'

        # Configuration validation.
        $config = New-Config
        $config['regions'] = @($config['regions'][0])
        Assert-Throws { Read-EppMultiRegionConfig -Path (Write-Config $config) } 'at least two regions'
        $config = New-Config
        $config['regions'][1]['primary'] = $true
        Assert-Throws { Read-EppMultiRegionConfig -Path (Write-Config $config) } 'exactly one region'
        $config = New-Config
        $config['regions'][1]['prefix'] = $config['regions'][0]['prefix']
        Assert-Throws { Read-EppMultiRegionConfig -Path (Write-Config $config) } 'used twice'
        $config = New-Config
        $config['regions'][0]['prefix'] = 'Bad-Prefix'
        Assert-Throws { Read-EppMultiRegionConfig -Path (Write-Config $config) } '2-8 lowercase'
        $config = New-Config
        $config['frontDoor'].Remove('endpointName')
        Assert-Throws { Read-EppMultiRegionConfig -Path (Write-Config $config) } 'frontDoor.endpointName'
        Assert-Throws { Get-EppDeploymentContext -ConfigPath (Write-Config (New-Config)) -SubscriptionId 'x' -TenantId $tenant -ApplicationId $application } 'AZURE_SUBSCRIPTION_ID must be a GUID'

        # Names match guided setup, so each region is a normal setup-shaped deployment.
        $context = Get-EppDeploymentContext -ConfigPath (Write-Config (New-Config)) -SubscriptionId $subscription -TenantId $tenant -ApplicationId $application
        Assert ($context.Regions.Count -eq 2 -and @($context.Regions | Where-Object Primary).Count -eq 1) 'Two regions, one primary.'
        foreach ($region in $context.Regions) {
            $expected = & $script:SetupModule { param($s, $a, $p) Get-EppResourceNames -SubscriptionId $s -ApplicationId $a -ResourcePrefix $p } $subscription $application $region.Prefix
            Assert (($region.Names | ConvertTo-Json -Compress) -ceq ($expected | ConvertTo-Json -Compress)) 'Regional names must match setup naming.'
            Assert ($region.Priority -eq 1 -and $region.Weight -eq 1000) 'Default origin priority and weight.'
        }

        # Provider settings use setup's validation and defaults.
        $provider = Get-EppProviderSettings -Context $context
        Assert ($provider.Settings.EPP_PROVIDER_AUTH_MODE -ceq 'oauth' -and $provider.Settings.INFOBIP_VOICE_SENDER_ID -ceq 'Microsoft') 'Apply provider defaults.'
        $context.Config['providerEnvironment'] = @{ UNKNOWN_SETTING = 'x' }
        Assert-Throws { Get-EppProviderSettings -Context $context } 'Unknown or fixed'
        $context.Config['providerEnvironment'] = @{}

        # Token version follows the app registration.
        Assert ((Get-EppTokenVersion -Application @{ api = @{ requestedAccessTokenVersion = $null } }) -eq 1) 'Null token version means v1.'
        Assert ((Get-EppTokenVersion -Application @{ api = @{ requestedAccessTokenVersion = 2 } }) -eq 2) 'v2 token version.'

        # Graph changes keep existing identifier URIs.
        $script:Calls = [Collections.Generic.List[object]]::new()
        function script:az {
            $arguments = @($args)
            $body = $null
            $index = [Array]::IndexOf($arguments, '--body')
            if ($index -ge 0) { $body = Get-Content -LiteralPath $arguments[$index + 1].Substring(1) -Raw | ConvertFrom-Json -AsHashtable }
            $script:Calls.Add([pscustomobject]@{ Arguments = $arguments -join ' '; Body = $body })
            $global:LASTEXITCODE = 0
            if ($arguments -contains 'get' -and ($arguments -join ' ') -match 'federatedIdentityCredentials') {
                return '{"value":[{"issuer":"https://login.microsoftonline.com/22222222-2222-2222-2222-222222222222/v2.0","subject":"existing","audiences":["api://AzureADTokenExchange"]}]}'
            }
            return ''
        }
        $app = @{ id = 'object-id'; identifierUris = @('api://regional/app') }
        Add-EppIdentifierUri -Application $app -IdentifierUri 'api://fd.azurefd.net/app'
        $patch = $script:Calls | Where-Object { $_.Arguments -match 'method patch' }
        Assert (@($patch).Count -eq 1 -and ($patch.Body.identifierUris -join ',') -ceq 'api://regional/app,api://fd.azurefd.net/app') 'Append the Front Door URI and keep existing URIs.'
        $script:Calls.Clear()
        Add-EppIdentifierUri -Application @{ id = 'object-id'; identifierUris = @('api://fd.azurefd.net/app') } -IdentifierUri 'api://fd.azurefd.net/app'
        Assert ($script:Calls.Count -eq 0) 'Do not patch when the URI is already registered.'

        # Federation is added once per regional outbound identity.
        Add-EppOutboundFederation -Context $context -Application $app -PrincipalId 'existing' -Location 'eastus2'
        Assert (-not @($script:Calls | Where-Object { $_.Arguments -match 'method post' }).Count) 'Keep existing federation.'
        Add-EppOutboundFederation -Context $context -Application $app -PrincipalId 'new-principal' -Location 'centralus'
        $post = @($script:Calls | Where-Object { $_.Arguments -match 'method post' })
        Assert ($post.Count -eq 1 -and $post[0].Body.subject -ceq 'new-principal' -and $post[0].Body.audiences[0] -ceq 'api://AzureADTokenExchange') 'Add federation for a new region.'

        # Temporary private-key files are wiped and removed with their directory.
        $pemDirectory = Join-Path $Directory 'pem'
        New-Item -ItemType Directory -Path $pemDirectory | Out-Null
        $pem = Join-Path $pemDirectory 'certificate.pem'
        Set-Content -LiteralPath $pem -Value '-----BEGIN PRIVATE KEY-----'
        Remove-EppTemporaryPem -Path $pem
        Assert (-not (Test-Path -LiteralPath $pemDirectory)) 'Remove the temporary PEM directory.'

        if ($TemplatePath) {
            $template = Get-Content -LiteralPath $TemplatePath -Raw | ConvertFrom-Json -AsHashtable
            foreach ($name in @('regions', 'frontDoor', 'encryptionSettings', 'tokenVersion', 'packageBlobName')) {
                Assert ($template.parameters.Contains($name)) "Template must declare '$name'."
            }
            $regional = $template.resources | Where-Object { $_.type -eq 'Microsoft.Resources/deployments' -and $_.properties.template.parameters.Contains('frontDoorId') }
            Assert ($regional) 'Regional module must expose the Front Door options.'
            $inner = $regional.properties.template
            $site = ($inner.resources | Where-Object type -eq 'Microsoft.Web/sites').properties
            $siteJson = $site | ConvertTo-Json -Depth 20 -Compress
            Assert ($siteJson.Contains('AzureFrontDoor.Backend') -and $siteJson.Contains('x-azure-fdid') -and $siteJson.Contains('Deny')) 'Restrict regional ingress to the Front Door profile.'
            $auth = ($inner.resources | Where-Object { $_.type -eq 'Microsoft.Web/sites/config' -and $_.name -like '*authsettingsV2*' }).properties
            Assert ($auth.globalValidation.excludedPaths -ceq "[parameters('authExcludedPaths')]") 'Easy Auth excluded paths come from the parameter.'
            $routeJson = $template | ConvertTo-Json -Depth 40 -Compress
            Assert ($routeJson.Contains('/api/SendOtp') -and $routeJson.Contains('Standard_AzureFrontDoor')) 'Front Door profile and SendOtp route are deployed.'
        }
    } $directory $TemplatePath (Join-Path $PSScriptRoot '../multi-region.json')
    Write-Host 'Multi-region deployment tests passed.'
}
finally {
    Remove-Item -LiteralPath $directory -Recurse -Force
    Remove-Module $module -Force
}
