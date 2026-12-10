#Requires -Version 7.0
<#
.SYNOPSIS
    Installs or rotates the EPP encryption certificate in every regional Key Vault and Function App.
.DESCRIPTION
    Every region must hold the same private key, because Entra ID encrypts each request with the one
    certificate registered on the app registration and Front Door can route it to any region.

    import   Copy an already-registered certificate (for example, from a previous single-region
             deployment) into every regional vault and make it each Function's current key.
             The app registration is not changed.
    rotate   Create a new certificate version in the primary region's vault, copy it to the other
             vaults, stage it as each Function's NEXT key, verify every region can read it, and only
             then replace the encryption credential on the app registration. Both keys keep working.
    finalize After in-flight requests encrypted with the old key have drained, promote NEXT to the
             current key in every region.

    The private key leaves Key Vault only as a temporary PEM file on the runner, which is
    overwritten and deleted immediately after the import.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('import', 'rotate', 'finalize')][string] $Action,
    [string] $SourceKeyVault,
    [string] $SourceCertificate = 'phone-provider-encryption',
    [string] $SourceSubscriptionId,
    [string] $ConfigPath = (Join-Path $PSScriptRoot 'multi-region.json'),
    [string] $SubscriptionId = $env:AZURE_SUBSCRIPTION_ID,
    [string] $TenantId = $env:AZURE_TENANT_ID,
    [string] $ApplicationId = $env:EPP_APPLICATION_ID
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'scripts/EppMultiRegion.psm1') -Force

$context = Get-EppDeploymentContext -ConfigPath $ConfigPath -SubscriptionId $SubscriptionId -TenantId $TenantId -ApplicationId $ApplicationId
Connect-EppGitHubAzure -TenantId $context.TenantId -SubscriptionId $context.SubscriptionId

foreach ($region in $context.Regions) {
    if (-not (Test-EppFunctionExists -Context $context -Region $region)) {
        throw "$($region.Location): Function App '$($region.Names.functionApp)' does not exist. Run the deployment workflow first."
    }
}

function Get-EncryptionCredentials {
    param($Application)
    return @($Application['keyCredentials'] | Where-Object { $_ -and $_['usage'] -eq 'Encrypt' })
}

function Set-RegionKeys {
    <# Points every region's current or NEXT slot at its own vault's copy of the certificate. #>
    param([hashtable] $SecretIds, [string] $KeyId, [ValidateSet('current', 'next')][string] $Slot)

    $pemName = if ($Slot -eq 'current') { 'EPP_DECRYPTION_KEY_PEM' } else { 'EPP_DECRYPTION_KEY_PEM_NEXT' }
    $idName = if ($Slot -eq 'current') { 'EPP_ENCRYPTION_KEY_ID' } else { 'EPP_ENCRYPTION_KEY_ID_NEXT' }
    foreach ($region in $context.Regions) {
        $secretId = $SecretIds[$region.Location]
        $remove = if ($Slot -eq 'current') { @('EPP_DECRYPTION_KEY_PEM_NEXT', 'EPP_ENCRYPTION_KEY_ID_NEXT') } else { @() }
        $existing = Get-EppEncryptionSettings -Context $context -Region $region
        Set-EppAppSettings -Context $context -Region $region -Settings @{
            $pemName = "@Microsoft.KeyVault(SecretUri=$secretId)"
            $idName = $KeyId
        } -Remove @($remove | Where-Object { $existing.ContainsKey($_) })
        Wait-EppKeyVaultReference -Context $context -Region $region -SettingName $pemName -SecretId $secretId
    }
}

function Copy-ToRegions {
    <# Imports the PEM into every regional vault and returns each region's versioned secret ID. #>
    param([string] $PemPath, [string] $Thumbprint, [string] $SkipVault)

    $secretIds = @{}
    foreach ($region in $context.Regions) {
        if ($region.Names.keyVault -eq $SkipVault) { continue }
        $imported = Import-EppCertificatePem -VaultName $region.Names.keyVault -PemPath $PemPath -ExpectedThumbprint $Thumbprint
        $secretIds[$region.Location] = $imported.SecretId
    }
    return $secretIds
}

$application = Get-EppAppRegistration -Context $context

switch ($Action) {
    'import' {
        if (-not $SourceKeyVault) { throw 'import requires -SourceKeyVault (the vault holding the registered certificate).' }
        $sourceSubscription = if ($SourceSubscriptionId) { $SourceSubscriptionId } else { $context.SubscriptionId }
        $source = Get-EppVaultCertificate -VaultName $SourceKeyVault -Name $SourceCertificate -SubscriptionId $sourceSubscription
        if (-not $source) { throw "Certificate '$SourceCertificate' was not found in '$SourceKeyVault', or the deployment identity cannot read it." }
        $der = [Convert]::ToBase64String($source.Certificate.RawData)
        $registered = @(Get-EncryptionCredentials -Application $application | Where-Object { $_['key'] -ceq $der })
        if ($registered.Count -ne 1) {
            throw "Certificate $($source.Thumbprint) is not the app registration's encryption certificate. Use 'rotate' to register a new one."
        }
        $keyId = [string]$registered[0]['keyId']
        $pem = Export-EppCertificatePem -SecretId $source.SecretId -SubscriptionId $sourceSubscription
        try { $secretIds = Copy-ToRegions -PemPath $pem -Thumbprint $source.Thumbprint }
        finally { Remove-EppTemporaryPem -Path $pem }
        Set-RegionKeys -SecretIds $secretIds -KeyId $keyId -Slot current
        Write-EppSummary -Lines @('## Encryption certificate imported', '',
            "- Thumbprint: ``$($source.Thumbprint)``", "- Key ID: ``$keyId``",
            "- Regions: $(@($context.Regions.Location) -join ', ')", '', 'The app registration was not changed.')
    }

    'rotate' {
        foreach ($region in $context.Regions) {
            if ((Get-EppEncryptionSettings -Context $context -Region $region).ContainsKey('EPP_DECRYPTION_KEY_PEM_NEXT')) {
                throw "$($region.Location) already has a staged NEXT key. Run 'finalize' to complete the previous rotation first."
            }
        }
        $otherCredentials = @($application['keyCredentials'] | Where-Object { $_ -and $_['usage'] -ne 'Encrypt' })
        if (@($otherCredentials | Where-Object { -not $_['key'] }).Count) {
            throw 'A non-encryption credential on the app registration is unreadable and could not be preserved. No changes were made.'
        }

        $primary = $context.Regions | Where-Object Primary
        $policyPath = Get-EppCertificatePolicyPath
        try {
            Write-Host "Creating a new certificate version in $($primary.Names.keyVault)..."
            Invoke-EppCli keyvault certificate create --vault-name $primary.Names.keyVault --name $CertificateName `
                --policy "@$policyPath" --output none | Out-Null
        }
        finally { Remove-Item -LiteralPath $policyPath -Force -ErrorAction SilentlyContinue }
        $issued = Get-EppVaultCertificate -VaultName $primary.Names.keyVault
        $secretIds = @{ $primary.Location = $issued.SecretId }
        $pem = Export-EppCertificatePem -SecretId $issued.SecretId
        try { $secretIds += Copy-ToRegions -PemPath $pem -Thumbprint $issued.Thumbprint -SkipVault $primary.Names.keyVault }
        finally { Remove-EppTemporaryPem -Path $pem }

        # Stage the new key everywhere and prove each region can read it before Entra ID uses it.
        $keyId = [Guid]::NewGuid().ToString()
        Set-RegionKeys -SecretIds $secretIds -KeyId $keyId -Slot next

        $certificate = $issued.Certificate
        $newCredential = [ordered]@{
            keyId = $keyId; type = 'AsymmetricX509Cert'; usage = 'Encrypt'; displayName = $certificate.Subject
            key = [Convert]::ToBase64String($certificate.RawData)
            customKeyIdentifier = [Convert]::ToBase64String($certificate.GetCertHash())
            startDateTime = $certificate.NotBefore.ToUniversalTime().ToString('o')
            endDateTime = $certificate.NotAfter.ToUniversalTime().ToString('o')
        }
        $preserved = foreach ($credential in $otherCredentials) {
            $copy = [ordered]@{}
            foreach ($field in @('keyId', 'type', 'usage', 'displayName', 'key', 'customKeyIdentifier', 'startDateTime', 'endDateTime')) {
                $copy[$field] = $credential[$field]
            }
            $copy
        }
        Invoke-EppGraphPatch -ApplicationObjectId $application['id'] -Body @{ keyCredentials = @(@($preserved) + $newCredential) }
        $after = Get-EppAppRegistration -Context $context
        $encrypt = @(Get-EncryptionCredentials -Application $after)
        if ($encrypt.Count -ne 1 -or $encrypt[0]['keyId'] -ne $keyId) { throw 'App registration readback does not show the new encryption credential. Inspect it before continuing.' }

        Write-EppSummary -Lines @('## Encryption certificate rotated', '',
            "- New thumbprint: ``$($issued.Thumbprint)`` (expires $($certificate.NotAfter.ToString('u')))",
            "- New key ID: ``$keyId``",
            '- Every region decrypts with both the previous and the new key.', '',
            "**Next:** after in-flight requests drain (wait at least an hour), run the workflow with ``finalize``.")
    }

    'finalize' {
        $encrypt = @(Get-EncryptionCredentials -Application $application)
        if ($encrypt.Count -ne 1) { throw 'The app registration must have exactly one encryption credential before finalizing.' }
        $registeredKeyId = [string]$encrypt[0]['keyId']
        $promoted = 0
        foreach ($region in $context.Regions) {
            $settings = Get-EppEncryptionSettings -Context $context -Region $region
            if (-not $settings.ContainsKey('EPP_DECRYPTION_KEY_PEM_NEXT')) {
                if ($settings['EPP_ENCRYPTION_KEY_ID'] -ne $registeredKeyId) {
                    throw "$($region.Location) has no staged key and its current key ID does not match the app registration."
                }
                Write-Host "$($region.Location): nothing to finalize."
                continue
            }
            if ($settings['EPP_ENCRYPTION_KEY_ID_NEXT'] -ne $registeredKeyId) {
                throw "$($region.Location): the staged key is not the registered one. Rotation did not complete; nothing was promoted."
            }
            $reference = $settings['EPP_DECRYPTION_KEY_PEM_NEXT']
            $secretId = $reference -replace '^@Microsoft\.KeyVault\(SecretUri=(.+)\)$', '$1'
            Set-EppAppSettings -Context $context -Region $region -Settings @{
                EPP_DECRYPTION_KEY_PEM = $reference; EPP_ENCRYPTION_KEY_ID = $registeredKeyId
            } -Remove @('EPP_DECRYPTION_KEY_PEM_NEXT', 'EPP_ENCRYPTION_KEY_ID_NEXT')
            Wait-EppKeyVaultReference -Context $context -Region $region -SettingName 'EPP_DECRYPTION_KEY_PEM' -SecretId $secretId
            $promoted++
        }
        Write-EppSummary -Lines @('## Encryption certificate finalized', '',
            "- Registered key ID: ``$registeredKeyId``", "- Regions promoted: $promoted of $($context.Regions.Count)", '',
            'Older certificate versions remain in each vault. Disable them once you no longer need a rollback.')
    }
}
