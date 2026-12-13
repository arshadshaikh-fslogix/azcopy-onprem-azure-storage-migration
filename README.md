# On-prem to Azure Blob: User Profile Migration (AzCopy)

Move a large set of user profiles (about **750 GB**, FSLogix VHD/VHDX containers and profile folders) from an on-premises file server into the Azure Blob container **`profiles-backup`**, using AzCopy and a **time-bound, least-privilege SAS token**. Transfers are resumable, integrity-checked and fully reported.

```mermaid
flowchart LR
    A[On-prem file server<br/>profile share ~750 GB] -- "AzCopy upload<br/>HTTPS 443 only<br/>upload SAS (racw, expires)" --> B[(Azure Blob<br/>container profiles-backup)]
    B -- "AzCopy download (optional restore)<br/>download SAS (rl, expires)" --> C[Destination server]
    D[New-MigrationSas.ps1<br/>user delegation SAS<br/>Entra ID signed] -. issues .-> A
    D -. issues .-> C
```

## What you get

| Script | Purpose |
|---|---|
| [`scripts/New-MigrationSas.ps1`](scripts/New-MigrationSas.ps1) | Creates a **user delegation SAS** (signed with Entra ID, no account key) with fixed permissions per purpose, an expiry, HTTPS only and an optional IP lock |
| [`scripts/Test-MigrationPrereqs.ps1`](scripts/Test-MigrationPrereqs.ps1) | Pre-flight: AzCopy, port 443, SAS permissions/expiry/IP lock, source size, disk space, **time estimate vs SAS lifetime** |
| [`scripts/azcopy-upload.ps1`](scripts/azcopy-upload.ps1) | Uploads the source folder: parallel, retries, MD5 stored per file, skips files already uploaded, report |
| [`scripts/azcopy-download.ps1`](scripts/azcopy-download.ps1) | Downloads the container (restore or verification copy): MD5 validated, Azure-vs-local count and size check, report |

Both transfer scripts refuse an expired SAS, warn when it is about to expire, support `-DryRun`, never write the SAS token to disk, and can be re-run at any time.

## Time-bound SAS design

| | Upload SAS (source server) | Download SAS (destination server) |
|---|---|---|
| Permissions | `r a c w` (no List, no Delete) | `r l` |
| Signed by | Entra ID (user delegation key) | Entra ID (user delegation key) |
| Protocol | HTTPS only | HTTPS only |
| IP restriction | Public IP of the on-prem server | Public IP of the destination server |
| Scope | Single container `profiles-backup` | Single container `profiles-backup` |
| Expiry | Estimated duration x 1.5, typically 24 to 72 h (max 168 h) | Same rule |
| Required role for the signer | Storage Blob Data Contributor | Storage Blob Data Reader |

A SAS stops working at its expiry; nothing needs to be revoked when the window closes. See [docs/AZURE-SETUP.md](docs/AZURE-SETUP.md).

> **Container name:** Azure container names allow only lowercase letters, digits and hyphens, so the container is `profiles-backup` (an underscore, as in `profiles_backup`, is rejected by Azure).

## Quick start

```powershell
# 1. Azure side: sign in and create a time-bound upload SAS (see docs/AZURE-SETUP.md for account setup)
Connect-AzAccount
.\scripts\New-MigrationSas.ps1 -Account <storageaccount> -Purpose Upload -ValidHours 48 -AllowedIp <on-prem public IP> -CopyToClipboard

# 2. On-prem server: put azcopy.exe next to the scripts, then run the pre-flight
.\scripts\Test-MigrationPrereqs.ps1 -Mode Upload -Path "E:\FSLogix_Profiles" -LinkMbps 500 -AskForUrl

# 3. Preview, then upload (the SAS is requested with hidden input)
.\scripts\azcopy-upload.ps1 -SourcePath "E:\FSLogix_Profiles" -DryRun
.\scripts\azcopy-upload.ps1 -SourcePath "E:\FSLogix_Profiles" -CapMbps 300
```

Full step-by-step, checklists and validation: **[docs/RUNBOOK.md](docs/RUNBOOK.md)**.

## Time estimate for 750 GB

Decimal 750 GB at about 85 percent link efficiency. Upload and download are separate legs; use the slower end of each.

| Link speed | Effective | Upload | Download |
|---|---|---|---|
| 100 Mbps | ~85 Mbps | ~19.6 h | ~19.6 h |
| 300 Mbps (capped) | ~255 Mbps | ~6.5 h | ~6.5 h |
| 500 Mbps | ~425 Mbps | ~3.9 h | ~3.9 h |
| 1 Gbps | ~850 Mbps | ~2 h | ~2 h |

Reference measurement from a test: 10 files of 1 GB (10 GB) uploaded from an Azure VM in 1 min 40 s, about 855 Mbps, 0 failures. That is a best case (large files, inside Azure). Millions of small files can double the time because the limit becomes operations per second, not bandwidth. Profile VHD/VHDX containers are large files, which suits AzCopy. `Test-MigrationPrereqs.ps1` computes the estimate for your link and compares it with the SAS lifetime.

## Profile-specific cautions

- **Copy when profiles are not in use.** A VHD/VHDX that is attached to a live session can change while it is read, producing an inconsistent backup copy. Schedule the upload for a window when users are signed out, or exclude active profiles.
- **Re-runs skip files that already exist** (`--overwrite=false`). That makes resuming safe, but a profile that changed after it was uploaded is not refreshed. For a one-time migration this is what you want; for refreshes, upload to a new container or prefix.
- **MD5 is stored at upload and verified at download.** Keep it on for profile data; `-SkipMd5` / `-SkipMd5Check` are there only for speed when integrity is checked another way.
- **Network:** outbound HTTPS 443 to `<account>.blob.core.windows.net` only. Request an SSL inspection bypass for the storage endpoint, or large transfers slow down or break.

## Security

- Use user delegation SAS tokens, short-lived and IP-restricted; never reuse the upload token for download.
- The scripts never write the SAS to a file, log or report (only the URL without the token is shown).
- Never paste a SAS into tickets, chats or e-mail; hand it over through a secrets manager. Clear the clipboard after use.
- Keep the storage account network-restricted for the whole transfer; delete the account (or container) once the data is validated at the destination.
- Do not commit `azcopy.exe`, logs, job plans or reports. The `.gitignore` excludes them.

## Repository layout

```
scripts/   New-MigrationSas.ps1, Test-MigrationPrereqs.ps1, azcopy-upload.ps1, azcopy-download.ps1
docs/      RUNBOOK.md, AZURE-SETUP.md, TROUBLESHOOTING.md
```

## Requirements

Windows Server or Windows 10/11 with Windows PowerShell 5.1+, AzCopy v10 ([download](https://aka.ms/downloadazcopy-v10-windows)), outbound TCP 443, free disk space of data plus 10 percent for downloads. `New-MigrationSas.ps1` also needs the `Az.Storage` module.

## License

MIT, see [LICENSE](LICENSE).
