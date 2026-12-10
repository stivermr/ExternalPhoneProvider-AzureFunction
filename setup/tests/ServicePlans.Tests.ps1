#Requires -Version 7.0
param([string] $TemplatePath)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$module = Import-Module (Join-Path $PSScriptRoot '../support/Epp.Setup.psm1') -Force -PassThru
$directory = Join-Path ([IO.Path]::GetTempPath()) "epp-plan-tests-$([Guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $directory | Out-Null
try {
    & $module {
        param($Directory, $TemplatePath)

        function script:Assert($Condition, [string] $Message) {
            if (-not $Condition) { throw $Message }
        }
        function script:Assert-Throws([scriptblock] $Action, [string] $Pattern) {
            try { $null = & $Action }
            catch {
                Assert ($_.Exception.Message -match $Pattern) "Unexpected failure: $($_.Exception.Message)"
                return
            }
            throw "Expected failure matching '$Pattern'."
        }
        $script:Messages = [Collections.Generic.List[string]]::new()
        $script:Calls = [Collections.Generic.List[string]]::new()
        $script:Activities = [Collections.Generic.List[string]]::new()
        $script:Answers = [Collections.Generic.Queue[string]]::new()
        $script:Regions = '[{"name":"West US 2"}]'
        $script:ExistingPlans = '[]'
        $script:PublicationError = ''
        $script:AuthError = ''
        $script:StartupError = ''
        $script:CloseError = ''
        $script:CliVersion = '2.60.0'
        function script:Write-Host {
            param([Parameter(ValueFromPipeline)] $Object, $ForegroundColor, [switch] $NoNewline)
            process { $script:Messages.Add([string]$Object) }
        }
        function script:Read-Host { param($Prompt); return $script:Answers.Dequeue() }
        function script:Invoke-EppAz {
            [CmdletBinding(PositionalBinding = $false)]
            param([Parameter(Position = 0, ValueFromRemainingArguments)][string[]] $Arguments, [string] $Activity)
            $command = $Arguments -join ' '
            $script:Calls.Add($command)
            if ($Activity) { $script:Activities.Add($Activity) }
            switch -Regex ($command) {
                '^version ' { return @{ 'azure-cli' = $script:CliVersion } | ConvertTo-Json }
                '^bicep version ' { return '' }
                '^functionapp list-flexconsumption-locations ' { return $script:Regions }
                '^appservice plan list ' { return $script:ExistingPlans }
                '^rest --method get .*Microsoft.Web/geoRegions ' {
                    $path = $Arguments[[Array]::IndexOf($Arguments, '--url-parameters') + 1].Substring(1)
                    $query = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
                    Assert ($query.sku -ceq 'ElasticPremium' -and $query.linuxWorkersEnabled -ceq 'true') 'EP1 must keep the Premium/Linux regional filter.'
                    return '{"value":[{"name":"West US 2"}]}'
                }
                '^(functionapp deployment source config-zip|storage blob upload) ' {
                    if ($script:PublicationError) { throw $script:PublicationError }
                    return ''
                }
                '^functionapp restart ' { return '' }
                '^deployment sub create ' {
                    $path = $Arguments[[Array]::IndexOf($Arguments, '--parameters') + 1].Substring(1)
                    $template = $Arguments[[Array]::IndexOf($Arguments, '--template-file') + 1]
                    Assert ($template -match 'main\.json$') 'Deploy the compiled JSON, not Bicep.'
                    $script:DeploymentParameters = (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable).parameters
                    throw 'stop-after-parameters'
                }
                default { throw "Unexpected Azure call (no network allowed): $command" }
            }
        }

        foreach ($id in @('FC1', 'EP1')) {
            $selected = Get-EppServicePlan -ServicePlan $id.ToLowerInvariant() -NonInteractive
            Assert ($selected.id -ceq $id) 'Explicit plan IDs must normalize to their canonical SKU.'
        }
        Assert-Throws { Get-EppServicePlan -NonInteractive } '\-ServicePlan is required'
        Assert-Throws { Get-EppServicePlan -ServicePlan Y1 -NonInteractive } 'Unknown ServicePlan'
        $script:Answers.Enqueue('1')
        Assert ((Get-EppServicePlan).id -ceq 'FC1') 'Option 1 must select Flex Consumption.'
        foreach ($blank in @('', '  ')) {
            $script:Answers.Enqueue($blank)
            Assert ((Get-EppServicePlan).id -ceq 'FC1') 'Enter must accept the Flex Consumption default.'
        }
        $script:Answers.Enqueue('2')
        Assert ((Get-EppServicePlan).id -ceq 'EP1') 'Option 2 must select Premium.'
        Assert (($script:Messages -join "`n") -match 'Service plan selection') 'The selection section must have its requested heading.'
        Assert (($script:Messages -join "`n").Contains('https://github.com/stivermr/ExternalPhoneProvider-AzureFunction/blob/main/docs/COST-CALCULATOR.md')) 'Link the repository cost estimator at plan selection.'
        Assert ($script:Calls.Count -eq 0) 'Selecting a plan must not contact Azure.'

        $inputs = @{
            TenantId = '11111111-1111-1111-1111-111111111111'
            ApplicationId = '22222222-2222-2222-2222-222222222222'
            SubscriptionId = '33333333-3333-3333-3333-333333333333'
            Location = 'westus2'; ResourcePrefix = 'unit'; Platform = 'Node.js'; Language = 'javascript'
            ProviderAuthentication = 'oauth'; ServicePlan = 'FC1'; BuildStrategy = 'ready'
            PackageFile = 'epp-javascript.zip'
            PackageReleaseTag = 'epp-packages-1-1'
            PackageUrl = 'https://github.com/stivermr/ExternalPhoneProvider-AzureFunction/releases/download/epp-packages-1-1/epp-javascript.zip'
            SourceRevision = ('a' * 40)
            SourceBaseUri = "https://raw.githubusercontent.com/stivermr/ExternalPhoneProvider-AzureFunction/$('a' * 40)/setup"
            PackageSha256 = ('a' * 64); SourcePackageSha256 = ('a' * 64)
        }
        $names = Get-EppResourceNames -SubscriptionId $inputs.SubscriptionId -ApplicationId $inputs.ApplicationId -ResourcePrefix unit
        $provider = @{
            DisplayName = 'Telesign'; EndpointRegion = 'global'; AuthenticationMode = 'oauth'
            TenantId = '44444444-4444-4444-4444-444444444444'
            AccessTokenScopeTenant = '77777777-7777-7777-7777-777777777777'
            Settings = @{
                EPP_PROVIDER_TENANT_ID = '77777777-7777-7777-7777-777777777777'
                EPP_PROVIDER_APP_ID = '88888888-8888-8888-8888-888888888888'
                EPP_PROVIDER_SCOPE = 'api://88888888-8888-8888-8888-888888888888/.default'
                EPP_PROVIDER_SMS_ENDPOINT = 'https://sms.provider.contoso.com/send'
                EPP_PROVIDER_VOICE_ENDPOINT = 'https://voice.provider.contoso.com/send'
                EPP_PROVIDER_TIMEOUT_MS = '1500'; EPP_PROVIDER_RETRY_INTERVAL_MS = '100'
            }
            Manifest = @{ deployment = @{ authentication = @{ mode = 'oauth' } } }
        }
        $context = @{
            Application = @{ SignInAudience = 'AzureADMultipleOrgs' }
            CertificatePlan = @{
                Action = 'Create'; KeyId = '66666666-6666-6666-6666-666666666666'
                CertificateName = 'phone-provider-encryption'; VaultName = $names.keyVault
                RemoveKeyIds = @(); ExistingCertificates = @()
            }
            InvokeRoleExists = $true; ProviderTenantRestricted = $true
            ResourceProviders = @(@{ Namespace = 'Microsoft.Web'; RegistrationState = 'Registered' })
            OperatorId = '55555555-5555-5555-5555-555555555555'; GraphOperatorId = 'operator'; TokenVersion = 2
        }
        foreach ($id in @('FC1', 'EP1')) {
            $inputs.ServicePlan = $id
            $script:Messages.Clear()
            Show-EppPlan -Inputs $inputs -Names $names -ProviderConfiguration $provider -Context $context
            $plan = $script:Messages -join "`n"
            Assert ($plan.Contains("Service plan: $id")) 'The approval must name the selected plan.'
            Assert ($plan.Contains('Language:') -and -not $plan.Contains('Platform:')) 'Use customer-facing language terminology.'
            Assert (-not $plan.Contains('Python')) 'Do not describe Python builds for JavaScript deployments.'
            Assert ($plan.Contains($inputs.SourceBaseUri) -and $plan.Contains($inputs.PackageUrl) -and
                $plan.Contains("Release:      $($inputs.PackageReleaseTag)")) 'The approval must identify the setup source and exact Function release URL.'
            Assert ($plan.Contains('SMS and voice (selected by each request)')) 'The approval must disclose support for both request channels.'
            Assert ($plan.Contains("SMS endpoint: $($provider.Settings.EPP_PROVIDER_SMS_ENDPOINT)")) 'The approval must disclose the SMS endpoint.'
            Assert ($plan.Contains("Voice endpoint: $($provider.Settings.EPP_PROVIDER_VOICE_ENDPOINT)")) 'The approval must disclose the voice endpoint.'
            foreach ($setting in @('EPP_KEY_VAULT_CACHE_ENABLED', 'EPP_ACCESS_TOKEN_CACHE_ENABLED')) {
                Assert (-not $plan.Contains($setting)) 'The approval must not advertise obsolete cache settings.'
            }
            Assert ($plan.Contains('Deploy the verified package, synchronize Function triggers, and enable HTTPS ingress after Easy Auth is verified.')) 'Describe the package publication result and authentication requirement.'
            $script:Calls.Clear()
            Assert-EppServicePlanLocation -Inputs $inputs
            Assert ($script:Calls.Count -eq 1) 'Availability must check only the selected plan.'
            if ($id -eq 'FC1') {
                Assert ($script:Calls[0] -like 'functionapp list-flexconsumption-locations *') 'FC1 must use Flex availability.'
                Assert ($plan.Contains('zero always-ready instances') -and $plan.Contains('free usage grant')) 'Disclose FC1 scale-to-zero and billing.'
            }
            else { Assert ($script:Calls[0] -like '*geoRegions*') 'EP1 must keep its ARM availability check.' }
        }
        $script:Messages.Clear()
        Show-EppPlan -Inputs $inputs -Names $names -ProviderConfiguration $provider -Context $context
        $plan = $script:Messages -join "`n"
        Assert ($plan.Contains("Security Store tenant: $($provider.TenantId)") -and
            $plan.Contains("Access-token tenant: $($provider.AccessTokenScopeTenant)")) 'Approval must disclose the two distinct provider tenants.'
        Assert ($plan.Contains('Telesign OAuth: add a federated credential') -and
            -not $plan.Contains('Soprano OAuth')) 'Federation guidance must identify the selected OAuth provider.'
        $inputs.ServicePlan = 'FC1'
        $script:Regions = '[{"name":"East US"}]'
        Assert-Throws { Assert-EppServicePlanLocation -Inputs $inputs } 'FC1 is unavailable'
        $script:Regions = '{}'
        Assert-Throws { Assert-EppServicePlanLocation -Inputs $inputs } 'invalid Flex Consumption'
        $script:Regions = '[{"name":"West US 2"}]'

        foreach ($existing in @('FC1', 'EP1')) {
            $script:ExistingPlans = @(@{ name = $names.hostingPlan; sku = @{ name = $existing } }) | ConvertTo-Json -AsArray
            $inputs.ServicePlan = $existing
            Assert-EppExistingServicePlan -Inputs $inputs -Names $names -Tags @{}
            $inputs.ServicePlan = if ($existing -eq 'FC1') { 'EP1' } else { 'FC1' }
            Assert-Throws { Assert-EppExistingServicePlan -Inputs $inputs -Names $names -Tags @{} } 'in-place plan migration is not supported'
            $script:Calls.Clear()
            Assert-Throws { Assert-EppExistingServicePlan -Inputs $inputs -Names $names -Tags @{ eppServicePlan = $existing } } 'different prefix'
            Assert ($script:Calls.Count -eq 0) 'A tagged plan mismatch must fail before further Azure calls.'
        }
        $script:ExistingPlans = '[]'
        Assert-EppExistingServicePlan -Inputs $inputs -Names $names -Tags @{}
        foreach ($invalid in @('{}', 'null')) {
            $script:ExistingPlans = $invalid
            Assert-Throws { Assert-EppExistingServicePlan -Inputs $inputs -Names $names -Tags @{} } 'invalid hosting-plan list'
        }
        $script:ExistingPlans = '[]'

        function script:Get-Command { param($Name, $ErrorAction); return @{ Name = $Name } }
        function script:Connect-EppAzureAccount { param($Inputs, [switch] $NonInteractive, [switch] $ForceAuthentication); throw 'passed-version-check' }
        foreach ($id in @('FC1', 'EP1')) {
            $inputs.ServicePlan = $id
            $script:CliVersion = if ($id -eq 'FC1') { '2.59.0' } else { '2.48.0' }
            Assert-Throws { Connect-EppContext -Inputs $inputs -Names $names -NonInteractive } 'Azure CLI .* or newer is required'
            $script:CliVersion = if ($id -eq 'FC1') { '2.60.0' } else { '2.48.1' }
            Assert-Throws { Connect-EppContext -Inputs $inputs -Names $names -NonInteractive } 'passed-version-check'
        }

        function script:Assert-EppAuthentication {
            param($SiteId, $Inputs, $Context, $IdentifierUri)
            $script:Calls.Add('authentication')
            if ($script:AuthError) { throw $script:AuthError }
        }
        function script:Set-EppPublicAccess {
            param($SiteId, $SubscriptionId, $Access)
            $script:Calls.Add("ingress:$Access")
            if ($Access -eq 'Disabled' -and $script:CloseError) { throw $script:CloseError }
        }
        function script:Sync-EppFunctionTriggers { param($SiteId, $SubscriptionId); $script:Calls.Add('triggers') }
        function script:Assert-EppFunctionPublished {
            param($Inputs, $Names)
            $script:Calls.Add('published')
            if ($script:StartupError) { throw $script:StartupError }
        }
        function script:Invoke-EppDataOperation { param([scriptblock] $Operation); & $Operation }
        $publish = @{
            Inputs = $inputs; Names = $names; Context = $context; SiteId = '/subscriptions/unit/resourceGroups/unit/providers/Microsoft.Web/sites/unit'
            Outputs = @{ identifierUri = @{ value = 'api://unit' }; packageContainerUrl = @{ value = "https://$($names.storageAccount).blob.core.windows.net/packages/" } }
            Package = @{ Path = (Join-Path $Directory 'ready.zip') }
            Directory = $Directory
        }
        foreach ($id in @('FC1', 'EP1')) {
            foreach ($language in @('javascript')) {
                $inputs.ServicePlan = $id; $inputs.Language = $language
                $script:Calls.Clear(); $script:Activities.Clear()
                $hash = Publish-EppFunction @publish
                $trace = $script:Calls -join "`n"
                Assert ($script:Calls[0] -ceq 'authentication') 'Authentication must be verified before any publication or ingress change.'
                Assert ($script:Calls[-1] -ceq 'published') 'Publication must finish with Function metadata readback.'
                Assert ($script:Activities.Count -gt 0) 'Every plan/language publication path must provide an activity indicator.'
                if ($id -eq 'FC1') {
                    Assert ($script:Calls[1] -ceq 'ingress:Enabled') 'Flex must open its authenticated deployment endpoint before One Deploy.'
                    Assert ($trace.Contains('functionapp deployment source config-zip') -and $trace.Contains('--build-remote false') -and
                        $trace.Contains("--src $($publish.Package.Path)")) 'Flex must upload the selected deployment ZIP with the configured publication flags.'
                    Assert ($trace -notmatch 'storage blob upload|functionapp restart|triggers') 'Flex must not use Premium publishing or run-from-package.'
                    Assert ($hash -ceq $inputs.PackageSha256) 'Flex must retain the verified package hash for every language.'
                }
                else {
                    Assert ($trace -match 'storage blob upload' -and $trace -match 'functionapp restart' -and $trace -match 'triggers') 'EP1 must retain managed-identity package publication and trigger synchronization.'
                    Assert ($trace -notmatch 'deployment source config-zip') 'EP1 must not use the Flex publishing branch.'
                    Assert ($hash -ceq $inputs.PackageSha256 -and $trace.Contains("$($inputs.PackageSha256).zip") -and
                        $trace.Contains("--file $($publish.Package.Path)")) 'EP1 must upload and mount the verified deployment ZIP for every language.'
                }
            }
        }
        foreach ($id in @('FC1', 'EP1')) {
            $inputs.ServicePlan = $id
            $script:Calls.Clear(); $script:AuthError = 'authentication-rejected'
            Assert-Throws { Publish-EppFunction @publish } 'authentication-rejected'
            Assert ($script:Calls.Count -eq 1) 'Failed authentication must not open ingress or publish.'
            $script:AuthError = ''; $script:PublicationError = 'publication-rejected'; $script:Calls.Clear()
            Assert-Throws { Publish-EppFunction @publish } 'publication-rejected'
            if ($id -eq 'FC1') { Assert ($script:Calls[-1] -ceq 'ingress:Disabled') 'Failed One Deploy must close ingress.' }
            $script:PublicationError = ''; $script:StartupError = 'startup-rejected'; $script:Calls.Clear()
            Assert-Throws { Publish-EppFunction @publish } 'startup-rejected'
            Assert ($script:Calls[-1] -ceq 'ingress:Disabled') 'Failed startup must close ingress for either plan.'
            $script:CloseError = 'close-rejected'
            Assert-Throws { Publish-EppFunction @publish } 'public ingress could not be disabled'
            $script:StartupError = ''; $script:CloseError = ''
        }

        function script:Get-EppGraphOperator { param($Inputs); return @{ Id = 'operator' } }
        $script:ArmOperator = $context.OperatorId
        function script:Get-EppArmOperatorObjectId { param($Inputs); return $script:ArmOperator }
        function script:Initialize-EppGraphAccess { param($Inputs, $Context); return @{} }
        function script:Initialize-EppResourceProviders { param($Inputs) }
        foreach ($id in @('FC1', 'EP1')) {
            $inputs.ServicePlan = $id
            $script:Activities.Clear()
            Assert-Throws {
                Invoke-EppDeployment -Inputs $inputs -Names $names -ProviderConfiguration $provider -Context $context `
                    -AssetDirectory $Directory -WorkingDirectory $Directory -Package $publish.Package -OutputDirectory $Directory
            } 'stop-after-parameters'
            Assert ($script:Activities -contains 'Deploying Azure resources') 'ARM deployment must use the shared activity indicator.'
            Assert ($script:DeploymentParameters.servicePlan.value -ceq $id) 'The approved plan must be passed to Bicep.'
            foreach ($setting in @('EPP_PROVIDER_SMS_ENDPOINT', 'EPP_PROVIDER_VOICE_ENDPOINT', 'EPP_PROVIDER_TENANT_ID', 'EPP_PROVIDER_SCOPE')) {
                Assert ($script:DeploymentParameters.providerSettings.value[$setting] -ceq $provider.Settings[$setting]) 'Approved endpoints and OAuth settings must be passed to Bicep.'
            }
            Assert ($script:DeploymentParameters.providerSettings.value.EPP_PROVIDER_TENANT_ID -ceq $provider.AccessTokenScopeTenant -and
                $script:DeploymentParameters.providerSettings.value.EPP_PROVIDER_TENANT_ID -cne $provider.TenantId) 'Deploy the access-token authority rather than the Security Store tenant.'
            Assert (-not $script:DeploymentParameters.providerSettings.value.ContainsKey('EPP_PROVIDER_CHANNEL')) 'Bicep must not receive a channel restriction.'
        }

        if ($TemplatePath) {
            $template = Get-Content -LiteralPath $TemplatePath -Raw | ConvertFrom-Json -AsHashtable
            $inner = ($template.resources | Where-Object type -eq 'Microsoft.Resources/deployments').properties.template
            Assert (($inner.parameters.servicePlan.allowedValues -join ',') -ceq 'FC1,EP1') 'Bicep must restrict service plans to the two offered SKUs.'
            Assert ($inner.variables.isFlexConsumption -ceq "[equals(parameters('servicePlan'), 'FC1')]") 'The Flex condition must use the selected SKU.'
            $nodeRuntime = $inner.variables.runtime
            Assert ($nodeRuntime.worker -ceq 'node' -and $nodeRuntime.stack -ceq 'NODE|24' -and
                $nodeRuntime.version -ceq '24') 'Both hosting plans must target Node.js 24.'
            Assert (($template.parameters.language.allowedValues -join ',') -ceq 'javascript') 'Bicep must accept only the JavaScript runtime.'
            Assert (-not $template.parameters.Contains('remoteBuild')) 'Bicep must not offer remote builds.'
            $plan = $inner.resources | Where-Object type -eq 'Microsoft.Web/serverfarms'
            Assert ($plan.sku -ceq "[if(variables('isFlexConsumption'), createObject('name', 'FC1', 'tier', 'FlexConsumption'), createObject('name', 'EP1', 'tier', 'ElasticPremium', 'capacity', 1))]") 'Bicep must deploy the selected SKU, tier, and Premium capacity.'
            $settings = ($inner.resources | Where-Object { $_.type -eq 'Microsoft.Web/sites/config' -and $_.name -like '*appsettings*' }).properties
            foreach ($setting in @('EPP_KEY_VAULT_CACHE_ENABLED', 'EPP_ACCESS_TOKEN_CACHE_ENABLED')) {
                Assert (-not $settings.Contains($setting)) 'Bicep must not configure removed credential caches.'
            }
            $site = ($inner.resources | Where-Object type -eq 'Microsoft.Web/sites').properties
            $identity = ($inner.resources | Where-Object type -eq 'Microsoft.Web/sites').identity
            Assert ($identity.StartsWith("[if(variables('usesOAuth'), ") -and $identity.EndsWith(", createObject('type', 'SystemAssigned'))]")) 'API-key Functions retain only the system identity; OAuth Functions also attach the outbound identity.'
            $outbound = $inner.resources | Where-Object type -eq 'Microsoft.ManagedIdentity/userAssignedIdentities'
            Assert ($outbound.condition -ceq "[variables('usesOAuth')]") 'Only OAuth provisioning creates an outbound user-assigned identity.'
            Assert ($inner.outputs.outboundPrincipalId.value.StartsWith("[if(variables('usesOAuth'), ") -and
                $inner.outputs.outboundPrincipalId.value.EndsWith(", '')]")) 'API-key output must not reference an absent OAuth identity.'
            Assert ($site -is [Collections.IDictionary]) 'Function App properties must remain a literal object so serverFarmId is visible during provider preflight.'
            Assert ($site.serverFarmId -ceq "[resourceId('Microsoft.Web/serverfarms', parameters('resourceNames').hostingPlan)]") 'The hosting-plan ID must be explicit without a runtime reference.'
            Assert ($site.httpsOnly -eq $true -and $site.publicNetworkAccess -ceq "[if(variables('behindFrontDoor'), 'Enabled', 'Disabled')]") 'The Function must retain HTTPS-only access and initially disabled public ingress outside Front Door.'
            $module = $template.resources | Where-Object type -eq 'Microsoft.Resources/deployments'
            Assert (-not $module.properties.parameters.Contains('frontDoorId') -and $inner.parameters.frontDoorId.defaultValue -ceq '') 'Guided setup must not place the Function behind Front Door.'
            Assert ($inner.parameters.authExcludedPaths.defaultValue.Count -eq 0 -and $inner.parameters.additionalAudiences.defaultValue.Count -eq 0) 'Guided setup keeps one audience and no unauthenticated paths.'
            Assert ($site.keyVaultReferenceIdentity -ceq 'SystemAssigned') 'Certificate references must use the Function system identity, not the outbound identity.'
            Assert ($site.siteConfig.Contains("'linuxFxVersion', variables('runtime').stack")) 'Premium must use the selected runtime stack.'
            $functionAppConfig = $site.functionAppConfig
            Assert ($functionAppConfig -is [string] -and $functionAppConfig.StartsWith("[if(variables('isFlexConsumption'), ") -and $functionAppConfig.EndsWith(', null())]')) 'Only functionAppConfig must be conditional on FC1, with no Flex configuration for EP1.'
            Assert ($functionAppConfig.Contains("'deployment', createObject('storage', createObject('type', 'blobContainer'") -and $functionAppConfig.Contains("reference(resourceId('Microsoft.Storage/storageAccounts', parameters('resourceNames').storageAccount), '2023-05-01').primaryEndpoints.blob")) 'Flex must retain its deployment container and storage endpoint lookup.'
            Assert ($functionAppConfig.Contains("'runtime', createObject('name', variables('runtime').worker, 'version', variables('runtime').version)")) 'Flex must use the selected runtime name and version.'
            Assert ($functionAppConfig.Contains("'instanceMemoryMB', 2048, 'maximumInstanceCount', 40, 'alwaysReady', createArray()") -and $functionAppConfig.Contains("'type', 'SystemAssignedIdentity'")) 'Flex must retain 2048 MB, up to 40 on-demand instances, zero always-ready instances, and managed-identity deployment storage.'
        }
    } $directory $TemplatePath
    Write-Host 'Service plan selection, approval, availability, migration guards, CLI versions, and publication checks passed.'
}
finally {
    Remove-Module -ModuleInfo $module -Force
    Remove-Item -LiteralPath $directory -Recurse -Force
}
