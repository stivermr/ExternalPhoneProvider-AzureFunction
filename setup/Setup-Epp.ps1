#Requires -Version 7.0
<#
.SYNOPSIS
    Download the EPP deployment tools, collect settings, and review one deployment plan.
.DESCRIPTION
    Download only this file. Supporting PowerShell, Bicep, and provider JSON files come from
    the selected public GitHub repository (Azure-Samples by default), or from the local checkout
    when -UseLocalSource is specified.
    Microsoft Graph operations reuse the Azure CLI user session through az ad and az rest.
    Interactive setup can select cached tenants, subscriptions, applications, and Azure regions,
    or create a dedicated app registration after final deployment approval.
    Press Enter to accept a displayed default; use 0 or Cancel where offered to cancel.
    Provider selection has no default. Deployment approval still defaults to No.
    The endpoint supports SMS and voice, selected by each request.
    Policy activation remains manual.
    No Azure resources or app registrations are changed until you approve the complete plan.
.PARAMETER ApplicationId
    Existing application client ID. Omit interactively to select, enter, or plan a new application.
    Enter at the application picker or manual client-ID prompt defaults to creating a new application.
    Press Enter at the new application name prompt to use EPP Application.
    New applications use an alphabetized provider list and are created only after deployment approval.
    Required for unattended setup.
.PARAMETER SourceRepository
    Public GitHub owner/repository containing the setup files. Use with SourceRef to test a fork.
.PARAMETER PackageReleaseTag
    Optional exact stable epp-packages-<run>-<attempt>-<language> tag (javascript, dotnet, or python).
    By default, setup uses the latest stable CI release for the selected language; C# uses dotnet.
.PARAMETER UseLocalSource
    Use setup assets and build the selected Function package from the local repository checkout.
.PARAMETER ServicePlan
    FC1 for Flex Consumption with a free usage grant, or EP1 for Premium with a warm instance.
    Prompts with FC1 as the interactive default when omitted; required for unattended setup.
.PARAMETER Language
    JavaScript by default, without a prompt. Use csharp or python to select another language.
    The value dotnet is also accepted for C#.
.PARAMETER EndpointRegion
    Optional eu/global provider route assertion. Setup detects the tenant replication scope
    and rejects a conflicting value. Omit to use the detected route.
.PARAMETER ResourcePrefix
    Interactive resource-name prefix, defaulting to epp on Enter. Required for unattended setup.
.PARAMETER InstallPrerequisites
    Install the Azure CLI Bicep component after explicit opt-in.
.PARAMETER ForceAuthentication
    Require fresh tenant-specific Azure CLI device-code sign-in. Graph reuses that CLI session.
.PARAMETER PassThru
    Return the structured deployment result in addition to console output. The summary JSON is
    saved whether or not this switch is supplied.
.PARAMETER CertificateAction
    Create when no encryption certificate is registered, Reuse a selected certificate, or Replace
    all registered encryption certificates. Interactive selection defaults to Replace when
    encryption certificates exist; changes still require final deployment approval.
    An explicit choice is required for existing certificates in unattended mode.
.PARAMETER EncryptionKeyId
    App-registration key ID to keep when reusing a certificate. Required for unattended reuse.
.PARAMETER KeyVaultCertificateId
    Versioned Key Vault certificate URL for reuse, not a public certificate file or secret value.
.PARAMETER KeyVaultSubscriptionId
    Subscription containing the reused certificate's vault. Defaults to the deployment subscription.
.EXAMPLE
    .\Setup-Epp.ps1
.EXAMPLE
    .\Setup-Epp.ps1 -TenantId '<tenant-id>' -SubscriptionId '<subscription-id>' -ApplicationId '<client-id>'
#>
[CmdletBinding()]
param(
    [string] $TenantId,
    [string] $SubscriptionId,
    [string] $ApplicationId,
    [string] $Location,
    [string] $Provider,
    [string] $EndpointRegion,
    [string] $ResourcePrefix,
    [string] $Language = 'javascript',
    [string] $ServicePlan,
    [ValidateSet('Create', 'Reuse', 'Replace')]
    [string] $CertificateAction,
    [string] $EncryptionKeyId,
    [string] $KeyVaultCertificateId,
    [string] $KeyVaultSubscriptionId,
    [string] $OutputDirectory = (Join-Path $PSScriptRoot 'epp-output'),
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9][A-Za-z0-9_.-]*$')]
    [string] $SourceRepository = 'Azure-Samples/ExternalPhoneProvider-AzureFunction-Sample',
    [string] $SourceRef = 'main',
    [string] $PackageReleaseTag,
    [switch] $UseLocalSource,
    [switch] $NonInteractive,
    [switch] $InstallPrerequisites,
    [switch] $ForceAuthentication,
    [switch] $ApproveDeployment,
    [switch] $PassThru
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$repository = $SourceRepository
$arguments = @{} + $PSBoundParameters
$arguments.Remove('SourceRef')
$arguments.Remove('UseLocalSource')
$arguments.OutputDirectory = $OutputDirectory
$arguments.SourceRepository = $SourceRepository
$downloadDirectory = Join-Path ([IO.Path]::GetTempPath()) "epp-download-$([Guid]::NewGuid().ToString('N'))"
$module = $null
$localSourceDirectory = $null

try {
    if ($UseLocalSource) {
        if ($PSBoundParameters.ContainsKey('SourceRef') -or $PSBoundParameters.ContainsKey('SourceRepository') -or
            $PSBoundParameters.ContainsKey('PackageReleaseTag')) {
            throw '-UseLocalSource cannot be combined with -SourceRef, -SourceRepository, or -PackageReleaseTag.'
        }
        $localSourceDirectory = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
        $localSetupDirectory = Join-Path $localSourceDirectory 'setup'
        $localAssets = @(
            'support/Epp.Setup.psm1', 'support/Epp.Packages.ps1', 'support/Epp.Graph.ps1',
            'providers/catalog.json', 'packages/catalog.json', 'infra/main.bicep', 'infra/resources.bicep'
        )
        foreach ($file in $localAssets) {
            if (-not (Test-Path -LiteralPath (Join-Path $localSetupDirectory $file) -PathType Leaf)) {
                throw "Local source is incomplete; missing setup asset: $file"
            }
        }
        foreach ($scriptName in @('package-javascript.ps1', 'package-dotnet.ps1', 'package-python.ps1')) {
            if (-not (Test-Path -LiteralPath (Join-Path $localSourceDirectory $scriptName) -PathType Leaf)) {
                throw "Local source is incomplete; missing package builder: $scriptName"
            }
        }
        foreach ($file in $localAssets) {
            $destination = Join-Path $downloadDirectory $file
            New-Item -ItemType Directory -Path (Split-Path -Parent $destination) -Force | Out-Null
            Copy-Item -LiteralPath (Join-Path $localSetupDirectory $file) -Destination $destination
        }
        $sourceBaseUri = 'local working tree (uncommitted source)'
        $revision = 'local'
        Write-Host "Using local source from $localSourceDirectory"
    }
    else {
        # Resolve once so a branch update cannot mix scripts, templates, and provider profiles.
        $revision = $SourceRef
        if ($revision -notmatch '^[0-9a-fA-F]{40}$') {
            $commit = Invoke-RestMethod -Uri "https://api.github.com/repos/$repository/commits/$([Uri]::EscapeDataString($SourceRef))" `
                -Headers @{ 'User-Agent' = 'EPP-Setup'; Accept = 'application/vnd.github+json' } -TimeoutSec 60
            $revision = $commit.sha
        }
        if ($revision -notmatch '^[0-9a-fA-F]{40}$') { throw 'GitHub did not return a valid commit ID.' }
        $sourceBaseUri = "https://raw.githubusercontent.com/$repository/$revision/setup"
        Write-Host "Downloading deployment tools from $repository at $revision"

        foreach ($file in @('support/Epp.Setup.psm1', 'support/Epp.Packages.ps1', 'support/Epp.Graph.ps1', 'providers/catalog.json', 'packages/catalog.json', 'infra/main.bicep', 'infra/resources.bicep')) {
            $destination = Join-Path $downloadDirectory $file
            New-Item -ItemType Directory -Path (Split-Path -Parent $destination) -Force | Out-Null
            Invoke-WebRequest -Uri "$sourceBaseUri/$file" -OutFile $destination -TimeoutSec 60 -MaximumRedirection 0
            if ((Get-Item -LiteralPath $destination).Length -eq 0) { throw "GitHub returned an empty file: $file" }
        }
    }

    $providerCatalog = Get-Content -LiteralPath (Join-Path $downloadDirectory 'providers/catalog.json') -Raw |
        ConvertFrom-Json -ErrorAction Stop
    if ($providerCatalog.schemaVersion -ne 1 -or -not @($providerCatalog.providers).Count) {
        throw 'The downloaded provider catalog is unsupported or empty.'
    }
    $providerFiles = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($providerEntry in @($providerCatalog.providers)) {
        $file = [string]$providerEntry.file
        if ($file -cnotmatch '^[a-z][a-z0-9-]{1,31}\.json$' -or -not $providerFiles.Add($file)) {
            throw 'The downloaded provider catalog contains an invalid or duplicate file.'
        }
        $relativePath = "providers/$file"
        $destination = Join-Path $downloadDirectory $relativePath
        if ($UseLocalSource) {
            $localProfile = Join-Path $localSetupDirectory $relativePath
            if (-not (Test-Path -LiteralPath $localProfile -PathType Leaf)) {
                throw "Local source is incomplete; missing provider profile: $relativePath"
            }
            Copy-Item -LiteralPath $localProfile -Destination $destination
        }
        else {
            Invoke-WebRequest -Uri "$sourceBaseUri/$relativePath" -OutFile $destination -TimeoutSec 60 -MaximumRedirection 0
        }
        if ((Get-Item -LiteralPath $destination).Length -eq 0) { throw "The source returned an empty file: $relativePath" }
    }

    $module = Import-Module (Join-Path $downloadDirectory 'support/Epp.Setup.psm1') -PassThru -Force
    Invoke-EppSetup @arguments -AssetDirectory $downloadDirectory -SourceBaseUri $sourceBaseUri `
        -UseLocalSource:$UseLocalSource -LocalSourceDirectory $localSourceDirectory
}
finally {
    try {
        if ($module) { Remove-Module -ModuleInfo $module -ErrorAction Stop }
    }
    catch {
        Write-Warning "Could not unload the temporary EPP helper: $($_.Exception.Message)" -WarningAction Continue
    }
    try {
        if (Test-Path -LiteralPath $downloadDirectory) {
            Remove-Item -LiteralPath $downloadDirectory -Recurse -Force -ErrorAction Stop
        }
    }
    catch {
        Write-Warning "Could not remove temporary downloads at '$downloadDirectory': $($_.Exception.Message)" -WarningAction Continue
    }
}
