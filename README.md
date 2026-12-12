# On-premises to Azure Storage Migration

Private project repository for repeatable AzCopy transfer workflows from on-premises storage to Azure Blob Storage, Azure Files, and back to local storage.

## Included

- `azcopy-upload.ps1` uploads a local folder to an Azure Blob container. It supports concurrency, block-size and bandwidth tuning, retries, optional source MD5 calculation, AzCopy job summaries, and a source inventory in the final report.
- `azcopy-download.ps1` downloads a Blob container to a local destination. It supports concurrency and bandwidth tuning, retry/resume behavior, MD5 validation, and an optional Azure-to-local file-count and size check.
- `docs/` contains the supplied client upload and hosting-team download guides.

## Run

Run from PowerShell with AzCopy available on `PATH` or beside the script. The scripts request missing paths and URLs interactively; the SAS URL prompt is hidden.

```powershell
.\azcopy-upload.ps1 -SourcePath 'D:\Data'
.\azcopy-download.ps1 -DestinationPath 'E:\AzureData'
```

Review the report and AzCopy job logs after a transfer. For large transfers, choose concurrency, block size, buffer, and bandwidth settings based on the source host, network, and storage limits. The defaults are starting points, not universal sizing recommendations.

## Access and secret handling

- Use short-lived, least-privilege SAS URLs for the exact source or destination scope and permissions required by the transfer. If the environment supports Entra ID authentication for the chosen workflow, prefer identity-based authorization.
- Never commit SAS URLs, account keys, AzCopy job-plan files, transfer logs, or reports containing environment details. The scripts strip query strings from their displayed source/destination paths; keep generated logs local and review them before sharing.
- Do not place `azcopy.exe` in source control. Install AzCopy from Microsoft's official distribution.

## Replication scope

Azure Blob object replication rules replicate supported block blobs between source and destination **Blob containers** asynchronously. They do not replicate Azure Files shares. This project uses AzCopy for file-share transfer workflows; use the Azure Files redundancy or a separate share-copy strategy when a secondary file-share copy is needed.

References: [Blob object replication](https://learn.microsoft.com/azure/storage/blobs/object-replication-overview) · [Transfer data to or from Azure Files by using AzCopy](https://learn.microsoft.com/azure/storage/common/storage-use-azcopy-files)
