<#
.SYNOPSIS
  Creates a time-bound, least-privilege user delegation SAS URL for the migration container.

.DESCRIPTION
  Signs the SAS with your Entra ID identity (no storage account key). Permissions are fixed per purpose:
    Upload   : r a c w   (Read, Add, Create, Write)   no List, no Delete
    Download : r l       (Read, List)
  The token is HTTPS-only, starts a few minutes in the past (clock skew) and expires after -ValidHours.
  A user delegation SAS can live at most 7 days (168 hours).

  The signing identity needs a data role on the account or container:
    Upload SAS   -> Storage Blob Data Contributor (or higher)
    Download SAS -> Storage Blob Data Reader (or higher)
  Owner / Contributor are management roles and do NOT grant blob data access (symptom: 403 AuthorizationPermissionMismatch).

.PARAMETER Account
  Storage account name.

.PARAMETER Container
  Container name. Default: profiles-backup (container names allow lowercase letters, digits and hyphens only; no underscores).

.PARAMETER Purpose
  Upload or Download.

.PARAMETER ValidHours
  Lifetime of the token. Default 72. Use the estimated transfer time plus a safety margin.

.PARAMETER AllowedIp
  Optional public IP or range (a.b.c.d or a.b.c.d-e.f.g.h) that may use the SAS. Strongly recommended.

.PARAMETER CopyToClipboard
  Copy the URL to the clipboard instead of printing it.

.EXAMPLE
  Connect-AzAccount
  .\New-MigrationSas.ps1 -Account stprofmigr01 -Purpose Upload -ValidHours 48 -AllowedIp 203.0.113.10 -CopyToClipboard

.NOTES
  Requires the Az.Storage module and a prior Connect-AzAccount. Treat the output like a password:
  never paste it into tickets, chats, e-mail or shell history. Deliver it through a secrets manager.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[a-z0-9]{3,24}$')]
    [string]$Account,

    [ValidatePattern('^[a-z0-9](?:[a-z0-9]|-(?=[a-z0-9])){1,61}[a-z0-9]$')]
    [string]$Container = 'profiles-backup',

    [Parameter(Mandatory)]
    [ValidateSet('Upload', 'Download')]
    [string]$Purpose,

    [ValidateRange(1, 168)]
    [int]$ValidHours = 72,

    [string]$AllowedIp,

    [ValidateRange(0, 30)]
    [int]$StartOffsetMinutes = 5,

    [switch]$CopyToClipboard
)

$ErrorActionPreference = 'Stop'

if (-not (Get-Module -ListAvailable -Name Az.Storage)) { throw "The Az.Storage module is required: Install-Module Az.Storage -Scope CurrentUser" }
Import-Module Az.Storage -ErrorAction Stop
if (-not (Get-AzContext)) { throw "Not signed in to Azure. Run Connect-AzAccount first." }

$permission = if ($Purpose -eq 'Upload') { 'racw' } else { 'rl' }
$start  = (Get-Date).ToUniversalTime().AddMinutes(-$StartOffsetMinutes)
$expiry = (Get-Date).ToUniversalTime().AddHours($ValidHours)

# OAuth context => the cmdlet signs with a user delegation key (no account key involved)
$ctx = New-AzStorageContext -StorageAccountName $Account -UseConnectedAccount

$params = @{
    Context    = $ctx
    Name       = $Container
    Permission = $permission
    StartTime  = $start
    ExpiryTime = $expiry
    Protocol   = 'HttpsOnly'
}
if ($AllowedIp) { $params.IPAddressOrRange = $AllowedIp }

$sas = (New-AzStorageContainerSASToken @params).TrimStart('?')
$url = "https://$Account.blob.core.windows.net/${Container}?$sas"

Write-Host ""
Write-Host "SAS created" -ForegroundColor Green
Write-Host ("  Purpose     : {0} ({1})" -f $Purpose, $permission)
Write-Host ("  Container   : {0}/{1}" -f $Account, $Container)
Write-Host ("  Valid from  : {0:u}" -f $start)
Write-Host ("  Expires     : {0:u}  ({1} h)" -f $expiry, $ValidHours)
Write-Host ("  Allowed IP  : {0}" -f $(if ($AllowedIp) { $AllowedIp } else { 'any (not restricted)' }))
if (-not $AllowedIp) { Write-Warning "No -AllowedIp given: anyone holding the URL can use it until it expires." }

if ($CopyToClipboard) {
    Set-Clipboard -Value $url
    Write-Host "`nThe SAS URL is on the clipboard. Paste it into the transfer script's hidden prompt, then clear the clipboard." -ForegroundColor Yellow
}
else {
    Write-Host "`nSAS URL (treat like a password):" -ForegroundColor Yellow
    Write-Host $url
}
