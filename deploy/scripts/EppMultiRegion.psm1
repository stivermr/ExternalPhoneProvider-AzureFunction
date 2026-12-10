#Requires -Version 7.0
# Shared helpers for the multi-region GitHub deployment and certificate workflows.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:RepositoryRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$script:SetupDirectory = Join-Path $script:RepositoryRoot 'setup'
$script:SetupModule = Import-Module (Join-Path $script:SetupDirectory 'support/Epp.Setup.psm1') -PassThru -Force -Scope Local
$script:CertificateName = 'phone-provider-encryption'
$script:CertificateSubject = 'CN=ExternalPhoneProvider'
$script:EncryptionSettingNames = @(
    'EPP_DECRYPTION_KEY_PEM', 'EPP_ENCRYPTION_KEY_ID', 'EPP_DECRYPTION_KEY_PEM_NEXT', 'EPP_ENCRYPTION_KEY_ID_NEXT'
)
$script:ArmApiVersion = '2024-04-01'

function Invoke-EppCli {
    <# Runs Azure CLI and throws on failure. Never pass secret values as arguments; use files. #>
    param([Parameter(ValueFromRemainingArguments)][string[]] $Arguments)

    $PSNativeCommandUseErrorActionPreference = $false
    $output = & az @Arguments --only-show-errors
    if ($LASTEXITCODE -ne 0) { throw "Azure CLI 'az $($Arguments[0]) $($Arguments[1])' failed (exit $LASTEXITCODE)." }
    return ($output -join "`n")
}

function Invoke-EppCliJson {
    param([Parameter(ValueFromRemainingArguments)][string[]] $Arguments)

    $text = Invoke-EppCli @Arguments --output json
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    return $text | ConvertFrom-Json -AsHashtable -NoEnumerate
}

function Invoke-EppRetry {
    param([scriptblock] $Operation, [string] $Description, [int] $Attempts = 10, [int] $DelaySeconds = 30)

    for ($attempt = 1; ; $attempt++) {
        try { return & $Operation }
        catch {
            if ($attempt -ge $Attempts) { throw }
            Write-Warning "$Description failed ($attempt/$Attempts): $($_.Exception.Message) Retrying in $DelaySeconds seconds."
            Start-Sleep -Seconds $DelaySeconds
        }
    }
}

function Connect-EppGitHubAzure {
    <#
    In GitHub Actions, exchanges a fresh OIDC token for an Azure CLI session and caches access
    tokens for every resource the scripts use. Outside Actions, the existing az login is used.
    #>
    param([string] $TenantId, [string] $SubscriptionId, [string] $ClientId = $env:AZURE_CLIENT_ID)

    if ($env:ACTIONS_ID_TOKEN_REQUEST_URL -and $env:ACTIONS_ID_TOKEN_REQUEST_TOKEN) {
        if (-not $ClientId) { throw 'Set the AZURE_CLIENT_ID GitHub variable for the deployment identity.' }
        $uri = "$($env:ACTIONS_ID_TOKEN_REQUEST_URL)&audience=api://AzureADTokenExchange"
        $response = Invoke-RestMethod -Uri $uri -Headers @{ Authorization = "bearer $($env:ACTIONS_ID_TOKEN_REQUEST_TOKEN)" }
        Write-Host "::add-mask::$($response.value)"
        Invoke-EppCli login --service-principal --username $ClientId --tenant $TenantId `
            --federated-token $response.value --allow-no-subscriptions --output none | Out-Null
    }
    Invoke-EppCli account set --subscription $SubscriptionId | Out-Null
    $account = Invoke-EppCliJson account show
    if ($account['tenantId'] -ne $TenantId) { throw 'The Azure CLI session belongs to a different tenant.' }
    # Cache tokens now; the federated assertion expires before long deployments finish.
    foreach ($resource in @('https://management.azure.com/', 'https://graph.microsoft.com/', 'https://vault.azure.net', 'https://storage.azure.com/')) {
        Invoke-EppCli account get-access-token --resource $resource --query expiresOn --output tsv | Out-Null
    }
}

function Get-EppOperatorObjectId {
    $token = Invoke-EppCli account get-access-token --resource 'https://management.azure.com/' --query accessToken --output tsv
    try {
        $payload = $token.Split('.')[1].Replace('-', '+').Replace('_', '/')
        $payload += '=' * ((4 - $payload.Length % 4) % 4)
        $claims = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payload)) | ConvertFrom-Json -AsHashtable
        return [string]$claims['oid']
    }
    finally { $token = $null }
}

function Read-EppMultiRegionConfig {
    param([string] $Path)

    $config = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable
    $issues = [Collections.Generic.List[string]]::new()
    foreach ($field in @('provider', 'endpointRegion', 'servicePlan')) {
        if ([string]::IsNullOrWhiteSpace([string]$config[$field])) { $issues.Add("$field is required") }
    }
    if ($config['endpointRegion'] -cnotin @('global', 'eu')) { $issues.Add('endpointRegion must be global or eu') }
    if ($config['servicePlan'] -cnotin @('FC1', 'EP1')) { $issues.Add('servicePlan must be FC1 or EP1') }
    if (-not $config.Contains('providerEnvironment')) { $config['providerEnvironment'] = @{} }
    if ($config['providerEnvironment'] -isnot [Collections.IDictionary]) { $issues.Add('providerEnvironment must be an object') }

    $regions = @($config['regions'])
    if ($regions.Count -lt 2) { $issues.Add('regions must list at least two regions') }
    $prefixes = @{}
    foreach ($region in $regions) {
        if ($region -isnot [Collections.IDictionary]) { $issues.Add('each region must be an object'); continue }
        if ([string]$region['prefix'] -cnotmatch '^[a-z][a-z0-9]{1,7}$') { $issues.Add("region prefix '$($region['prefix'])' must be 2-8 lowercase letters/digits, starting with a letter") }
        if ([string]$region['location'] -cnotmatch '^[a-z0-9]+$') { $issues.Add("region location '$($region['location'])' must be an Azure region name such as eastus2") }
        if ($prefixes.ContainsKey([string]$region['prefix'])) { $issues.Add("region prefix '$($region['prefix'])' is used twice") }
        $prefixes[[string]$region['prefix']] = $true
        if (-not $region.Contains('priority')) { $region['priority'] = 1 }
        if (-not $region.Contains('weight')) { $region['weight'] = 1000 }
        if (-not $region.Contains('primary')) { $region['primary'] = $false }
    }
    if (@($regions | Where-Object { $_ -is [Collections.IDictionary] -and $_['primary'] -eq $true }).Count -ne 1) {
        $issues.Add('exactly one region must set "primary": true (it issues new encryption certificates)')
    }

    $frontDoor = $config['frontDoor']
    if ($frontDoor -isnot [Collections.IDictionary]) { $issues.Add('frontDoor is required') }
    else {
        foreach ($field in @('resourceGroup', 'location', 'profileName', 'endpointName')) {
            if ([string]::IsNullOrWhiteSpace([string]$frontDoor[$field])) { $issues.Add("frontDoor.$field is required") }
        }
    }
    if ($issues.Count) { throw "Invalid multi-region configuration '$Path':`n - $($issues -join "`n - ")" }
    return $config
}

function Get-EppDeploymentContext {
    param([string] $ConfigPath, [string] $SubscriptionId, [string] $TenantId, [string] $ApplicationId)

    foreach ($value in @{ AZURE_SUBSCRIPTION_ID = $SubscriptionId; AZURE_TENANT_ID = $TenantId; EPP_APPLICATION_ID = $ApplicationId }.GetEnumerator()) {
        if ($value.Value -notmatch '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$') {
            throw "$($value.Key) must be a GUID. Set it as a GitHub variable or pass it as a parameter."
        }
    }
    $config = Read-EppMultiRegionConfig -Path $ConfigPath
    $regions = foreach ($region in $config['regions']) {
        $names = & $script:SetupModule {
            param($Subscription, $Application, $Prefix)
            Get-EppResourceNames -SubscriptionId $Subscription -ApplicationId $Application -ResourcePrefix $Prefix
        } $SubscriptionId $ApplicationId $region['prefix']
        [pscustomobject]@{
            Prefix = $region['prefix']; Location = $region['location']; Primary = [bool]$region['primary']
            Priority = [int]$region['priority']; Weight = [int]$region['weight']; Names = $names
        }
    }
    return [pscustomobject]@{
        Config = $config; SubscriptionId = $SubscriptionId.ToLowerInvariant(); TenantId = $TenantId.ToLowerInvariant()
        ApplicationId = $ApplicationId.ToLowerInvariant(); Regions = @($regions)
    }
}

function Get-EppProviderSettings {
    param($Context)

    $provider = & $script:SetupModule {
        param($Directory, $Name, $Route)
        Get-EppProvider -AssetDirectory $Directory -Provider $Name -EndpointRegion $Route -NonInteractive
    } $script:SetupDirectory $Context.Config['provider'] $Context.Config['endpointRegion']
    $settings = @{} + $provider.Settings
    $settings.EPP_PROVIDER_AUTH_MODE = $provider.AuthenticationMode
    # Same validation, defaults, and fixed values as guided setup.
    $environment = & $script:SetupModule {
        param($Configuration, $Values)
        Get-EppProviderEnvironment -ProviderConfiguration $Configuration -Values $Values -NonInteractive
    } $provider $Context.Config['providerEnvironment']
    foreach ($entry in $environment.GetEnumerator()) { $settings[$entry.Key] = [string]$entry.Value }
    return [pscustomobject]@{ Provider = $provider; Settings = $settings }
}

function Get-EppAppRegistration {
    param($Context)

    # keyCredentials.key is returned only when selected on a single application.
    $url = "https://graph.microsoft.com/v1.0/applications(appId='$($Context.ApplicationId)')?`$select=id,appId,identifierUris,keyCredentials,api"
    return Invoke-EppCliJson rest --method get --url $url
}

function Get-EppTokenVersion {
    param($Application)

    $api = $Application['api']
    if ($api -is [Collections.IDictionary] -and $api['requestedAccessTokenVersion'] -eq 2) { return 2 }
    return 1
}

function Invoke-EppGraphPatch {
    param([string] $ApplicationObjectId, [hashtable] $Body)

    $path = Join-Path ([IO.Path]::GetTempPath()) "epp-graph-$([Guid]::NewGuid().ToString('N')).json"
    try {
        $Body | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $path -Encoding utf8NoBOM
        Invoke-EppCli rest --method patch --url "https://graph.microsoft.com/v1.0/applications/$ApplicationObjectId" `
            --headers 'Content-Type=application/json' --body "@$path" --output none | Out-Null
    }
    finally { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
}

function Add-EppIdentifierUri {
    param($Application, [string] $IdentifierUri)

    $uris = @($Application['identifierUris'] | Where-Object { $_ })
    if ($uris -contains $IdentifierUri) {
        Write-Host "Identifier URI already registered: $IdentifierUri"
        return
    }
    Invoke-EppGraphPatch -ApplicationObjectId $Application['id'] -Body @{ identifierUris = @($uris + $IdentifierUri) }
    Write-Host "Identifier URI added: $IdentifierUri (existing URIs kept)"
}

function Add-EppOutboundFederation {
    param($Context, $Application, [string] $PrincipalId, [string] $Location)

    $issuer = "https://login.microsoftonline.com/$($Context.TenantId)/v2.0"
    $audience = 'api://AzureADTokenExchange'
    $base = "https://graph.microsoft.com/v1.0/applications/$($Application['id'])/federatedIdentityCredentials"
    $existing = @((Invoke-EppCliJson rest --method get --url $base)['value'])
    if (@($existing | Where-Object { $_['issuer'] -ceq $issuer -and $_['subject'] -ceq $PrincipalId -and @($_['audiences']) -contains $audience }).Count) {
        Write-Host "Outbound federation already present for $Location."
        return
    }
    $path = Join-Path ([IO.Path]::GetTempPath()) "epp-fic-$([Guid]::NewGuid().ToString('N')).json"
    try {
        @{ name = "epp-$PrincipalId-outbound"; issuer = $issuer; subject = $PrincipalId; audiences = @($audience) } |
            ConvertTo-Json | Set-Content -LiteralPath $path -Encoding utf8NoBOM
        Invoke-EppCli rest --method post --url $base --headers 'Content-Type=application/json' --body "@$path" --output none | Out-Null
    }
    finally { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
    Write-Host "Outbound federation added for $Location (subject $PrincipalId)."
}

function Get-EppSiteId {
    param($Context, $Region)
    return "/subscriptions/$($Context.SubscriptionId)/resourceGroups/$($Region.Names.resourceGroup)/providers/Microsoft.Web/sites/$($Region.Names.functionApp)"
}

function Test-EppFunctionExists {
    param($Context, $Region)

    $exists = Invoke-EppCli group exists --name $Region.Names.resourceGroup --output tsv
    if ($exists -ne 'true') { return $false }
    $names = Invoke-EppCliJson resource list --resource-group $Region.Names.resourceGroup --resource-type Microsoft.Web/sites --query '[].name'
    return @($names) -contains $Region.Names.functionApp
}

function Get-EppAppSettings {
    param($Context, $Region)

    $entries = Invoke-EppCliJson functionapp config appsettings list --resource-group $Region.Names.resourceGroup --name $Region.Names.functionApp
    $settings = @{}
    foreach ($entry in @($entries)) { $settings[$entry['name']] = $entry['value'] }
    return $settings
}

function Get-EppEncryptionSettings {
    param($Context, $Region)

    if (-not (Test-EppFunctionExists -Context $Context -Region $Region)) { return @{} }
    $all = Get-EppAppSettings -Context $Context -Region $Region
    $selected = @{}
    foreach ($name in $script:EncryptionSettingNames) {
        if ($all.ContainsKey($name) -and $all[$name]) { $selected[$name] = $all[$name] }
    }
    return $selected
}

function Set-EppAppSettings {
    param($Context, $Region, [hashtable] $Settings, [string[]] $Remove = @())

    if ($Settings.Count) {
        $path = Join-Path ([IO.Path]::GetTempPath()) "epp-settings-$([Guid]::NewGuid().ToString('N')).json"
        try {
            $Settings | ConvertTo-Json | Set-Content -LiteralPath $path -Encoding utf8NoBOM
            Invoke-EppCli functionapp config appsettings set --resource-group $Region.Names.resourceGroup `
                --name $Region.Names.functionApp --settings "@$path" --output none | Out-Null
        }
        finally { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
    }
    if ($Remove.Count) {
        Invoke-EppCli functionapp config appsettings delete --resource-group $Region.Names.resourceGroup `
            --name $Region.Names.functionApp --setting-names @Remove --output none | Out-Null
    }
}

function Wait-EppKeyVaultReference {
    <# Confirms the Function's identity resolves a Key Vault reference before credentials change. #>
    param($Context, $Region, [string] $SettingName, [string] $SecretId)

    $url = "https://management.azure.com$(Get-EppSiteId -Context $Context -Region $Region)/config/configreferences/appsettings"
    for ($attempt = 1; $attempt -le 18; $attempt++) {
        Invoke-EppCli rest --method post --url "$url/refresh?api-version=$script:ArmApiVersion" --output none | Out-Null
        $reference = Invoke-EppCliJson rest --method get --url "$url/$SettingName`?api-version=$script:ArmApiVersion"
        $properties = $reference['properties']
        if ($properties['status'] -eq 'Resolved') {
            if ($properties['reference'] -ine "@Microsoft.KeyVault(SecretUri=$SecretId)") {
                throw "$($Region.Location): $SettingName resolved an unexpected reference."
            }
            Write-Host "$($Region.Location): $SettingName resolves from Key Vault."
            return
        }
        Write-Warning "$($Region.Location): waiting for $SettingName to resolve ($attempt/18, status $($properties['status']))."
        Start-Sleep -Seconds 10
    }
    throw "$($Region.Location): $SettingName did not resolve. Check the Function identity's Key Vault access."
}

function Get-EppCertificatePolicyPath {
    param([switch] $ForImport)

    $policy = if ($ForImport) {
        @{
            keyProperties = @{ exportable = $true; keyType = 'RSA'; keySize = 2048; reuseKey = $false }
            secretProperties = @{ contentType = 'application/x-pem-file' }
        }
    }
    else {
        # Same issuance profile as setup, but a new key for every rotation.
        @{
            issuerParameters = @{ name = 'Self' }
            keyProperties = @{ exportable = $true; keyType = 'RSA'; keySize = 2048; reuseKey = $false }
            secretProperties = @{ contentType = 'application/x-pem-file' }
            x509CertificateProperties = @{
                subject = $script:CertificateSubject
                validityInMonths = 12
                keyUsage = @('keyEncipherment', 'dataEncipherment')
            }
            lifetimeActions = @(@{ action = @{ actionType = 'EmailContacts' }; trigger = @{ daysBeforeExpiry = 30 } })
        }
    }
    $path = Join-Path ([IO.Path]::GetTempPath()) "epp-policy-$([Guid]::NewGuid().ToString('N')).json"
    $policy | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $path -Encoding utf8NoBOM
    return $path
}

function ConvertFrom-EppCertificateBundle {
    param([Collections.IDictionary] $Bundle)

    $der = [Convert]::FromBase64String([string]$Bundle['cer'])
    $certificate = [Security.Cryptography.X509Certificates.X509Certificate2]::new($der)
    return [pscustomobject]@{
        CertificateId = [string]$Bundle['id']; SecretId = [string]$Bundle['sid']
        Thumbprint = $certificate.Thumbprint; Certificate = $certificate
    }
}

function Get-EppVaultCertificate {
    param([string] $VaultName, [string] $Name = $script:CertificateName, [string] $SubscriptionId)

    $arguments = @('keyvault', 'certificate', 'show', '--vault-name', $VaultName, '--name', $Name)
    if ($SubscriptionId) { $arguments += @('--subscription', $SubscriptionId) }
    try { $bundle = Invoke-EppCliJson @arguments }
    catch { return $null }
    return ConvertFrom-EppCertificateBundle -Bundle $bundle
}

function Export-EppCertificatePem {
    <# Writes the PEM (certificate and private key) to a temporary file. The caller must delete it. #>
    param([string] $SecretId, [string] $SubscriptionId)

    $directory = Join-Path ([IO.Path]::GetTempPath()) "epp-cert-$([Guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path $directory | Out-Null
    if (-not $IsWindows) { & chmod 700 $directory }
    $path = Join-Path $directory 'certificate.pem'
    $arguments = @('keyvault', 'secret', 'download', '--id', $SecretId, '--file', $path, '--encoding', 'utf-8')
    if ($SubscriptionId) { $arguments += @('--subscription', $SubscriptionId) }
    Invoke-EppCli @arguments | Out-Null
    if ((Get-Content -LiteralPath $path -Raw) -notmatch '-----BEGIN [A-Z ]*PRIVATE KEY-----') {
        Remove-EppTemporaryPem -Path $path
        throw 'The certificate secret does not contain a PEM private key. Use a certificate with an exportable key and PEM content type.'
    }
    return $path
}

function Remove-EppTemporaryPem {
    param([string] $Path)

    if ($Path -and (Test-Path -LiteralPath $Path)) {
        # Overwrite before deleting so the key does not linger in the runner's temp directory.
        $length = (Get-Item -LiteralPath $Path).Length
        [IO.File]::WriteAllBytes($Path, [byte[]]::new($length))
        Remove-Item -LiteralPath (Split-Path -Parent $Path) -Recurse -Force
    }
}

function Import-EppCertificatePem {
    param([string] $VaultName, [string] $PemPath, [string] $ExpectedThumbprint)

    $current = Get-EppVaultCertificate -VaultName $VaultName
    if ($current -and $current.Thumbprint -eq $ExpectedThumbprint) {
        Write-Host "${VaultName}: certificate $ExpectedThumbprint already present."
        return $current
    }
    $policyPath = Get-EppCertificatePolicyPath -ForImport
    try {
        $bundle = Invoke-EppRetry -Description "Importing the certificate into $VaultName" -Attempts 6 -Operation {
            Invoke-EppCliJson keyvault certificate import --vault-name $VaultName --name $script:CertificateName `
                --file $PemPath --policy "@$policyPath"
        }
    }
    finally { Remove-Item -LiteralPath $policyPath -Force -ErrorAction SilentlyContinue }
    $imported = ConvertFrom-EppCertificateBundle -Bundle $bundle
    if ($imported.Thumbprint -ne $ExpectedThumbprint) { throw "${VaultName}: imported certificate thumbprint does not match the source." }
    Write-Host "${VaultName}: imported certificate $ExpectedThumbprint."
    return $imported
}

function Write-EppSummary {
    param([string[]] $Lines)

    $Lines | ForEach-Object { Write-Host $_ }
    if ($env:GITHUB_STEP_SUMMARY) { $Lines | Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Encoding utf8 }
}

Export-ModuleMember -Function * -Variable CertificateName, CertificateSubject, EncryptionSettingNames, ArmApiVersion, SetupDirectory, SetupModule
