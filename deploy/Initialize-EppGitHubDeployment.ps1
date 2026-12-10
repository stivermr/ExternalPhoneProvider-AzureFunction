#Requires -Version 7.0
<#
.SYNOPSIS
    One-time setup of the identity GitHub Actions uses to deploy EPP. Run it yourself with az login.
.DESCRIPTION
    Creates (or reuses) an app registration and service principal for GitHub Actions and:
      - trusts GitHub OIDC tokens from one repository environment (no client secret);
      - grants Contributor and Role Based Access Control Administrator on the subscription
        (the templates create resources and role assignments for each Function's identity);
      - grants Microsoft Graph Application.ReadWrite.OwnedBy and adds the identity as an owner of
        the EPP endpoint app registration, so it can change that app's identifier URIs,
        encryption certificate, and federated credentials, and no other app;
      - optionally grants read access to an existing Key Vault for the certificate 'import' action.

    Granting a Graph application permission requires Privileged Role Administrator or
    Global Administrator. Assigning subscription roles requires Owner or User Access Administrator.
.EXAMPLE
    ./deploy/Initialize-EppGitHubDeployment.ps1 -SubscriptionId <sub> -TenantId <tenant> `
        -ApplicationId <endpoint-app-client-id> -Repository owner/ExternalPhoneProvider-AzureFunction `
        -SourceKeyVaultName smseus2-epp-kv-3a3235b0
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $SubscriptionId,
    [Parameter(Mandatory)][string] $TenantId,
    [Parameter(Mandatory)][string] $ApplicationId,
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$')][string] $Repository,
    [string] $Environment = 'production',
    [string] $DisplayName = 'epp-github-deployment',
    [string] $SourceKeyVaultName,
    [string] $SourceKeyVaultResourceGroup,
    [switch] $SetGitHubVariables
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'scripts/EppMultiRegion.psm1') -Force

$graphAppId = '00000003-0000-0000-c000-000000000000'
$applicationReadWriteOwnedBy = '18a4783c-866b-4cc7-a460-3d5e5662c884'

Invoke-EppCli account set --subscription $SubscriptionId | Out-Null
if ((Invoke-EppCli account show --query tenantId --output tsv) -ne $TenantId) { throw 'Sign in to the target tenant with az login first.' }

# 1. App registration and service principal for GitHub Actions.
$existing = @(Invoke-EppCliJson ad app list --display-name $DisplayName --query '[].{id:id,appId:appId}')
if ($existing.Count -gt 1) { throw "More than one app registration is named '$DisplayName'. Pass a unique -DisplayName." }
$deployApp = if ($existing.Count) { $existing[0] } else { Invoke-EppCliJson ad app create --display-name $DisplayName --sign-in-audience AzureADMyOrg --query '{id:id,appId:appId}' }
Write-Host "Deployment app registration: $DisplayName ($($deployApp['appId']))"
$principalId = Invoke-EppCli ad sp list --filter "appId eq '$($deployApp['appId'])'" --query '[0].id' --output tsv
if (-not $principalId) { $principalId = Invoke-EppCli ad sp create --id $deployApp['appId'] --query id --output tsv }

# 2. Trust GitHub OIDC tokens issued to the protected environment only.
$subject = "repo:${Repository}:environment:$Environment"
$credentials = @(Invoke-EppCliJson ad app federated-credential list --id $deployApp['id'])
if (-not @($credentials | Where-Object { $_['subject'] -ceq $subject -and $_['issuer'] -ceq 'https://token.actions.githubusercontent.com' }).Count) {
    $path = Join-Path ([IO.Path]::GetTempPath()) "epp-github-fic-$([Guid]::NewGuid().ToString('N')).json"
    try {
        @{ name = "github-$Environment"; issuer = 'https://token.actions.githubusercontent.com'; subject = $subject; audiences = @('api://AzureADTokenExchange') } |
            ConvertTo-Json | Set-Content -LiteralPath $path -Encoding utf8NoBOM
        Invoke-EppCli ad app federated-credential create --id $deployApp['id'] --parameters "@$path" --output none | Out-Null
    }
    finally { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
}
Write-Host "Trusted GitHub subject: $subject"

# 3. Subscription roles.
function Add-Role {
    param([string] $Role, [string] $Scope)
    $count = Invoke-EppCli role assignment list --assignee $principalId --role $Role --scope $Scope --query 'length(@)' --output tsv
    if ([int]$count -eq 0) {
        Invoke-EppRetry -Description "Assigning $Role" -Attempts 6 -DelaySeconds 15 -Operation {
            Invoke-EppCli role assignment create --assignee-object-id $principalId --assignee-principal-type ServicePrincipal `
                --role $Role --scope $Scope --output none | Out-Null
        }
    }
    Write-Host "Role: $Role on $Scope"
}
$subscriptionScope = "/subscriptions/$SubscriptionId"
Add-Role -Role 'Contributor' -Scope $subscriptionScope
Add-Role -Role 'Role Based Access Control Administrator' -Scope $subscriptionScope

# 4. Graph: manage only applications this identity owns, and own the EPP endpoint app.
$graphPrincipalId = Invoke-EppCli ad sp list --filter "appId eq '$graphAppId'" --query '[0].id' --output tsv
$assignments = (Invoke-EppCliJson rest --method get --url "https://graph.microsoft.com/v1.0/servicePrincipals/$principalId/appRoleAssignments")['value']
if (-not @($assignments | Where-Object { $_['appRoleId'] -eq $applicationReadWriteOwnedBy -and $_['resourceId'] -eq $graphPrincipalId }).Count) {
    $path = Join-Path ([IO.Path]::GetTempPath()) "epp-graph-role-$([Guid]::NewGuid().ToString('N')).json"
    try {
        @{ principalId = $principalId; resourceId = $graphPrincipalId; appRoleId = $applicationReadWriteOwnedBy } |
            ConvertTo-Json | Set-Content -LiteralPath $path -Encoding utf8NoBOM
        Invoke-EppCli rest --method post --url "https://graph.microsoft.com/v1.0/servicePrincipals/$principalId/appRoleAssignments" `
            --headers 'Content-Type=application/json' --body "@$path" --output none | Out-Null
    }
    finally { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
}
Write-Host 'Graph permission: Application.ReadWrite.OwnedBy (admin consent granted)'
$endpointApp = Invoke-EppCliJson ad app show --id $ApplicationId --query '{id:id,displayName:displayName}'
$owners = @(Invoke-EppCliJson ad app owner list --id $endpointApp['id'] --query '[].id')
if ($owners -notcontains $principalId) {
    Invoke-EppCli ad app owner add --id $endpointApp['id'] --owner-object-id $principalId --output none | Out-Null
}
Write-Host "Owner of endpoint app registration: $($endpointApp['displayName']) ($ApplicationId)"

# 5. Optional read access to an existing certificate for the 'import' action.
if ($SourceKeyVaultName) {
    $vaultArguments = @('keyvault', 'show', '--name', $SourceKeyVaultName, '--query', 'id', '--output', 'tsv')
    if ($SourceKeyVaultResourceGroup) { $vaultArguments += @('--resource-group', $SourceKeyVaultResourceGroup) }
    $vaultId = Invoke-EppCli @vaultArguments
    Add-Role -Role 'Key Vault Certificate User' -Scope $vaultId
    Add-Role -Role 'Key Vault Secrets User' -Scope $vaultId
}

$variables = [ordered]@{
    AZURE_CLIENT_ID = $deployApp['appId']; AZURE_TENANT_ID = $TenantId
    AZURE_SUBSCRIPTION_ID = $SubscriptionId; EPP_APPLICATION_ID = $ApplicationId
}
if ($SetGitHubVariables) {
    foreach ($entry in $variables.GetEnumerator()) {
        & gh variable set $entry.Key --env $Environment --repo $Repository --body $entry.Value
        if ($LASTEXITCODE -ne 0) { throw "gh variable set $($entry.Key) failed." }
    }
    Write-Host "GitHub variables set on the '$Environment' environment."
}
else {
    Write-Host "`nAdd these variables to the '$Environment' environment in GitHub (Settings > Environments):"
    foreach ($entry in $variables.GetEnumerator()) { Write-Host "  $($entry.Key) = $($entry.Value)" }
}
Write-Host "`nRole assignments and Graph consent can take a few minutes to apply before the first workflow run."
