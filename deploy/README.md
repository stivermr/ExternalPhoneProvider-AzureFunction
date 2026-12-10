# Multi-region deployment with GitHub Actions

[Multi-region resiliency](../docs/MULTI-REGION-RESILIENCY.md) | [Setup](../setup/docs/README.md)

Two manually triggered workflows deploy and maintain an EPP endpoint in several Azure regions
behind one Azure Front Door endpoint. GitHub signs in to Azure with OpenID Connect (OIDC), so no
client secret is stored in GitHub.

| Workflow | What it does |
| --- | --- |
| **Deploy multi-region** ([deploy-multiregion.yml](../.github/workflows/deploy-multiregion.yml)) | Tests and packages the Function. Deploys Front Door and every region in [multi-region.json](multi-region.json), then publishes the package. Registers the Front Door identifier URI and Easy Auth audience, and adds outbound OAuth federation for each region. |
| **Manage encryption certificate** ([encryption-certificate.yml](../.github/workflows/encryption-certificate.yml)) | `import`, `rotate`, or `finalize` the encryption certificate in every regional Key Vault and Function App. |

Both workflows run in the `production` GitHub environment and share one concurrency group, so
they never run at the same time.

## What gets deployed

| Resource | Details |
| --- | --- |
| Front Door Standard | Profile, endpoint, origin group with `HEAD /api/health/ready` probes, one origin per region, and a route for `/api/SendOtp` and the readiness path. No caching and no origin authentication, so the caller's `Authorization` header reaches Easy Auth. |
| Regional Function Apps | One per region from the same [resources.bicep](../setup/infra/resources.bicep) that guided setup uses, with setup's naming scheme. Each region has its own plan, storage, Key Vault, Application Insights, and outbound identity. |
| Access restrictions | Each Function accepts traffic only from the `AzureFrontDoor.Backend` service tag with your profile's `X-Azure-FDID` header. Everything else is denied. |
| Easy Auth | Same issuer and caller allowlist as setup. `/api/health/ready` is excluded so probes work. With v1 tokens, the Front Door identifier URI is added to allowed audiences. |
| App registration | `api://<front-door-host>/<client-id>` is appended to **Application ID URIs**. Existing URIs are kept. |

Redeploying is safe. The workflow reads each region's encryption settings first and passes them
back to the template, so a redeploy never removes the certificate configuration. Easy Auth
audiences and excluded paths are part of the template, so they don't drift.

## One-time setup

1. **Complete guided setup for the app registration once.** The workflows reuse the endpoint app
   registration that setup created (Microsoft caller role, provider tenant allowlist, and so on).
   They don't create or reconfigure those settings.
2. **Create the deployment identity.** Sign in with `az login` as a user who can assign
   subscription roles and grant Microsoft Graph application permissions (Privileged Role
   Administrator or Global Administrator). Then run:

   ```powershell
   ./deploy/Initialize-EppGitHubDeployment.ps1 `
       -SubscriptionId <subscription-id> -TenantId <tenant-id> `
       -ApplicationId <endpoint-app-client-id> `
       -Repository <owner>/<repo> `
       -SourceKeyVaultName <existing-vault-with-the-registered-certificate>
   ```

   The script creates the `epp-github-deployment` app registration and grants:

   | Grant | Why |
   | --- | --- |
   | Federated credential for `repo:<owner>/<repo>:environment:production` | Only jobs in the protected environment can sign in. |
   | Contributor and Role Based Access Control Administrator on the subscription | The templates create resources and role assignments for each Function's identity. |
   | Graph `Application.ReadWrite.OwnedBy`, plus owner of the endpoint app registration | Changes identifier URIs, the encryption certificate, and federated credentials on that app only. |
   | Key Vault Certificate User and Secrets User on `-SourceKeyVaultName` (optional) | Lets `import` copy the currently registered certificate. |

3. **Create the GitHub environment.** In **Settings > Environments**, create `production`, add
   required reviewers, and limit it to the `main` branch. Add the variables the script prints:
   `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID`, and `EPP_APPLICATION_ID`.
   With the GitHub CLI signed in, `-SetGitHubVariables` sets them for you.
4. **Edit [multi-region.json](multi-region.json).** Set `provider` (`infobip`, `soprano`, or
   `telesign`), the endpoint route, the hosting plan, and any `providerEnvironment` values.
   Review the region prefixes and Front Door names. Exactly one region is `primary`; it issues new
   certificates during rotation.

## First deployment

1. Run **Deploy multi-region**. The run summary shows the Front Door endpoint URL and reports
   that no encryption certificate is configured yet.
2. Run **Manage encryption certificate** with `import`. Set `source_key_vault` to the vault of
   your existing deployment, for example `smseus2-epp-kv-3a3235b0`. This copies the certificate
   that is already registered on the app into both regional vaults. The app registration doesn't
   change, so your current endpoint keeps working.
   For a new app registration with no certificate yet, use `rotate` instead.
3. Wait for both origins to show **healthy** in Front Door. In the Microsoft Entra admin center,
   set the authentication method's endpoint URL to the new Front Door URL in evaluation mode.
   Validate it, then move traffic as described in
   [Activate the endpoint](../setup/docs/README.md#activate-the-endpoint).
4. Retire the previous deployment and its Front Door profile once nothing points to them.

## Rotate the encryption certificate

Run **Manage encryption certificate** twice:

1. `rotate` creates a new certificate version in the primary region's vault and copies it to the
   other vaults. It stages the certificate as `EPP_DECRYPTION_KEY_PEM_NEXT` in every Function and
   confirms that each Function can read it. Only then does it replace the encryption credential on
   the app registration. From that point, every region decrypts requests encrypted with either the
   old or the new certificate.
2. `finalize`, run an hour or more later, makes the new certificate the current key in every region
   and removes the staged slot. It refuses to run unless the staged key is the one registered on
   the app.

The private key moves between vaults as a temporary PEM file on the GitHub runner. The file is
overwritten and deleted right after import, and it's never written to logs or artifacts. Older
certificate versions stay in each vault; disable them once you no longer need a rollback.

Certificates are valid for 12 months, and Key Vault emails the vault's certificate contacts 30
days before expiry. Add contacts with `az keyvault certificate contact add`.

## Run locally

Both scripts also run from your own `az login` session:

```powershell
$env:AZURE_SUBSCRIPTION_ID = '<subscription-id>'
$env:AZURE_TENANT_ID = '<tenant-id>'
$env:EPP_APPLICATION_ID = '<endpoint-app-client-id>'
./package-javascript.ps1 -OutputPath ./artifacts/local.zip
./deploy/Deploy-EppMultiRegion.ps1 -PackagePath ./artifacts/local.zip
./deploy/Update-EppEncryptionCertificate.ps1 -Action import -SourceKeyVault <vault>
```

## Troubleshooting

| Symptom | Check |
| --- | --- |
| Sign-in log shows `AudienceBindingFailed` | The Front Door identifier URI is missing from the app registration. Rerun the deployment workflow and check the run summary. |
| `401` through Front Door | With v1 tokens, the Front Door URI must be in each Function's allowed audiences. The template sets it; confirm the workflow finished. |
| `403` from a Function | Requests must come through your Front Door profile. Direct calls to `*.azurewebsites.net` are blocked by design. |
| Origins unhealthy | Each region needs a usable encryption key; run `import` or `rotate`. Then check that `/api/health/ready` returns `200`. |
| `Authorization_RequestDenied` from Graph | The deployment identity must own the endpoint app registration and have admin-consented `Application.ReadWrite.OwnedBy`. Rerun the bootstrap script. |
| Blob upload or role errors on the first run | New role assignments can take a few minutes to apply. The workflow retries; if it still fails, run it again. |
