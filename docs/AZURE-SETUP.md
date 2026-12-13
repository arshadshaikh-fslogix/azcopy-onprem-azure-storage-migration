# Azure setup: storage account, container, roles and SAS

Do this once per migration, before the transfer window.

## 1. Storage account (security baseline)

| Setting | Value |
|---|---|
| Type / redundancy | Standard, StorageV2, LRS (temporary copy). Region close to source and destination |
| Hierarchical namespace | Off |
| Secure transfer (HTTPS) | Required, minimum TLS 1.2 |
| Blob anonymous access | Disabled; container access level Private |
| Shared key access | Can be disabled when using user delegation SAS (recommended) |
| Networking | Enabled from selected networks: allow only the on-prem server's public IP and the destination server's IP |
| Encryption at rest | Microsoft-managed keys (default); CMK only if required |
| Auditing | Diagnostic settings (read/write logs) to a Log Analytics workspace |

```powershell
# Azure CLI example (replace the placeholders)
az group create -n rg-profile-migration -l <region>
az storage account create -n <account> -g rg-profile-migration -l <region> `
  --sku Standard_LRS --kind StorageV2 --min-tls-version TLS1_2 `
  --https-only true --allow-blob-public-access false --default-action Deny
az storage account network-rule add --account-name <account> -g rg-profile-migration --ip-address <on-prem public IP>
az storage container create --account-name <account> --name profiles-backup --auth-mode login
```

Container names: lowercase letters, digits and hyphens, 3 to 63 characters. `profiles_backup` is **not** valid; use `profiles-backup`.

## 2. Required role (most common cause of 403)

With a user delegation SAS the effective permission is the **intersection** of the SAS permissions and the Azure RBAC permissions of the identity that signed it. That identity needs a **data** role on the account or container:

| Token | Role needed by the signer |
|---|---|
| Upload SAS | Storage Blob Data Contributor (or higher) |
| Download SAS | Storage Blob Data Reader (or higher) |

Owner and Contributor are management roles and do **not** grant data access. Role assignments take 5 to 10 minutes to propagate; generate the SAS only after that.

```powershell
az role assignment create --assignee <user principal name> --role "Storage Blob Data Contributor" `
  --scope $(az storage account show -n <account> -g rg-profile-migration --query id -o tsv)
```

Symptom of a missing role: every file fails with `403 AuthorizationPermissionMismatch`, even on the first request.

## 3. Create the time-bound SAS

```powershell
Connect-AzAccount
.\scripts\New-MigrationSas.ps1 -Account <account> -Purpose Upload   -ValidHours 48 -AllowedIp <on-prem public IP> -CopyToClipboard
.\scripts\New-MigrationSas.ps1 -Account <account> -Purpose Download -ValidHours 48 -AllowedIp <destination public IP> -CopyToClipboard
```

Choose `-ValidHours` as the estimated transfer time x 1.5 (see the table in the README). A user delegation SAS can live at most 7 days.

Equivalent Azure CLI command:

```powershell
az storage container generate-sas --account-name <account> --name profiles-backup `
  --permissions racw --expiry 2026-12-20T10:00Z --https-only --ip <ip> `
  --auth-mode login --as-user -o tsv
```

Append the output to `https://<account>.blob.core.windows.net/profiles-backup?`.

## 4. After the migration

1. Keep the upload and download reports as the transfer record.
2. Let both SAS tokens expire. If a user delegation key was created for this transfer, revoke it.
3. Delete the temporary storage account, or at least the container, once the data is confirmed complete.
4. Remove `azcopy.exe`, the scripts and the `azcopy-logs` folder from the source server if no leftovers are wanted (keep the reports).
5. Make sure no SAS URL was pasted into tickets, chats or shell history.
