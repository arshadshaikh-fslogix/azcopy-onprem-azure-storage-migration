# Runbook: migrating ~750 GB of profiles to `profiles-backup`

| | |
|---|---|
| **Source** | On-prem file server, profile share (e.g. `E:\FSLogix_Profiles`) |
| **Target** | Azure Blob container `profiles-backup` (private, network-restricted) |
| **Method** | AzCopy over HTTPS 443, time-bound user delegation SAS |
| **Safe to resume** | Yes: re-running skips files already transferred |

## Roles

| Role | Does |
|---|---|
| Azure admin | Creates the account and container, assigns data roles, issues the SAS tokens |
| Source operator | Runs the pre-flight and the upload on the on-prem server |
| Destination operator (optional) | Runs the download on the destination server |

## Phase 0: Plan

- [ ] Agree the transfer window (profiles not in use; see README cautions)
- [ ] Confirm the usable link speed of the slower end; set `-CapMbps` to about 60 to 70 percent of it during business hours
- [ ] Note the public IP of the source server (and of the destination server for a download)
- [ ] Storage account and container ready ([AZURE-SETUP.md](AZURE-SETUP.md)); data roles assigned and propagated

## Phase 1: Prepare the source server

1. Create a working folder, e.g. `C:\AzCopyUpload`, and copy `azcopy.exe` ([download](https://aka.ms/downloadazcopy-v10-windows), unzip) and the four scripts into it.
2. Open PowerShell (administrator is not required, but the account must be able to read every profile).
3. Prevent sleep during the transfer (Settings > System > Power > Never).
4. Test the network path: `Test-NetConnection <account>.blob.core.windows.net -Port 443`.

## Phase 2: Issue the upload SAS (Azure admin)

```powershell
Connect-AzAccount
.\scripts\New-MigrationSas.ps1 -Account <account> -Purpose Upload -ValidHours 48 -AllowedIp <source public IP> -CopyToClipboard
```

Deliver the URL through a secrets manager, never a ticket or chat. Choose `-ValidHours` from the estimate (README table) x 1.5.

## Phase 3: Pre-flight (source operator)

```powershell
cd C:\AzCopyUpload
.\Test-MigrationPrereqs.ps1 -Mode Upload -Path "E:\FSLogix_Profiles" -LinkMbps 500 -AskForUrl
```

Proceed only on `READY` (or `READY WITH WARNINGS` that you accept). Typical blockers: port 443 blocked, SAS missing `r a c w`, SAS lifetime shorter than the estimate x 1.5.

## Phase 4: Upload

```powershell
# Optional: preview what would be uploaded
powershell -ExecutionPolicy Bypass -File .\azcopy-upload.ps1 -SourcePath "E:\FSLogix_Profiles" -DryRun

# Real run (SAS is requested with hidden input)
powershell -ExecutionPolicy Bypass -File .\azcopy-upload.ps1 -SourcePath "E:\FSLogix_Profiles" -CapMbps 300
```

- Keep the window open. Progress prints every few seconds; connection drops are retried (up to 5 attempts).
- Pause with `Ctrl+C`; resume by running the same command again.
- Done when you see the green `COMPLETED successfully` and a report in `azcopy-logs\upload-report-<date>.txt`.

Useful options: `-Concurrency 32` (slower links), `-ExcludePattern "*.lock;*.tmp"`, `-BlockSizeMB 32`, `-LogDir D:\Logs`.

## Phase 5: Validate

- [ ] Report says `SUCCESS`, `Files failed in the last attempt: 0`
- [ ] `Source inventory` (files, bytes) in the report matches the profile share
- [ ] In the portal (or `az storage blob list`) the container `profiles-backup` shows the expected object count and size
- [ ] Optional full check: run the download to an empty folder; the report must say `OK - counts and sizes match` and MD5 validation passes

## Phase 6 (optional): Download or restore

```powershell
# Azure admin: issue a download SAS (r l) for the destination server's IP
.\scripts\New-MigrationSas.ps1 -Account <account> -Purpose Download -ValidHours 48 -AllowedIp <destination public IP> -CopyToClipboard

# Destination operator
.\Test-MigrationPrereqs.ps1 -Mode Download -Path "E:\restore" -ExpectedGB 750 -LinkMbps 1000 -AskForUrl
.\azcopy-download.ps1 -DestinationPath "E:\restore"
```

Files land in `<DestinationPath>\profiles-backup\...`. Use an **empty** destination folder so the Azure-vs-local comparison is accurate.

## Phase 7: Close out

Follow [AZURE-SETUP.md, section 4](AZURE-SETUP.md): keep reports, let SAS tokens expire, delete the temporary account or container after confirmation, remove leftovers, and check that no SAS was pasted anywhere.

## Reading the report

| Field | Meaning |
|---|---|
| `RESULT` | `SUCCESS` only when AzCopy exited cleanly and the last attempt had 0 failed transfers |
| Started / Finished / Attempts | Duration and number of retries needed |
| Files / data transferred, average speed | Totals for this run (skipped files are not counted as transferred); speed is an estimate |
| Azure vs local check (download) | `OK` means count and total bytes match; `MISMATCH` means investigate |
| Raw job summaries, failed files | Per-attempt AzCopy summary and the first 200 failed files |

See [TROUBLESHOOTING.md](TROUBLESHOOTING.md) for errors.
