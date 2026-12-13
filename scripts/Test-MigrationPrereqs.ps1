<#
.SYNOPSIS
  Pre-flight check before a large AzCopy transfer: AzCopy, network, disk, data size, time estimate and SAS lifetime.

.DESCRIPTION
  Reports PASS / WARN / FAIL for each check and estimates the transfer time so you can confirm the
  time-bound SAS will outlive the transfer (with a safety margin).

  Upload mode   : -Path is the source folder. Its file count and size are measured.
  Download mode : -Path is the destination folder. Free space is compared with -ExpectedGB.

.PARAMETER Mode
  Upload or Download.

.PARAMETER Path
  Source folder (Upload) or destination folder (Download).

.PARAMETER Url
  Container SAS URL (optional). Without it the network and SAS checks are skipped.
  If omitted and -AskForUrl is set, it is requested with hidden input.

.PARAMETER LinkMbps
  Real usable link speed in Mbps (the slower of the two ends). Default 1000.

.PARAMETER Efficiency
  Fraction of the link AzCopy realistically uses. Default 0.85.

.PARAMETER ExpectedGB
  Expected data size for Download mode (decimal GB). Default 750.

.PARAMETER SafetyMargin
  The SAS should outlive the estimate by this factor. Default 1.5 (50 percent).

.EXAMPLE
  .\Test-MigrationPrereqs.ps1 -Mode Upload -Path "E:\FSLogix_Profiles" -LinkMbps 500 -AskForUrl

.EXAMPLE
  .\Test-MigrationPrereqs.ps1 -Mode Download -Path "E:\restore" -ExpectedGB 750 -LinkMbps 1000
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Upload', 'Download')][string]$Mode,
    [Parameter(Mandatory)][string]$Path,
    [string]$Url,
    [switch]$AskForUrl,
    [string]$AzCopyPath,
    [double]$LinkMbps = 1000,
    [ValidateRange(0.1, 1.0)][double]$Efficiency = 0.85,
    [double]$ExpectedGB = 750,
    [double]$SafetyMargin = 1.5,
    [switch]$SkipInventory
)

$ErrorActionPreference = 'Stop'
$checks = New-Object System.Collections.Generic.List[object]
function Add-Check([string]$Name, [string]$Status, [string]$Detail) {
    $checks.Add([pscustomobject]@{ Check = $Name; Status = $Status; Detail = $Detail })
    $color = switch ($Status) { 'PASS' { 'Green' } 'WARN' { 'Yellow' } 'FAIL' { 'Red' } default { 'Cyan' } }
    Write-Host ("[{0}] {1} - {2}" -f $Status, $Name, $Detail) -ForegroundColor $color
}
function Format-Span([TimeSpan]$t) { "{0:00}:{1:00}:{2:00}" -f [int][math]::Floor($t.TotalHours), $t.Minutes, $t.Seconds }

$scriptDir = $PSScriptRoot; if (-not $scriptDir) { $scriptDir = (Get-Location).Path }

# 1. AzCopy
if (-not $AzCopyPath) {
    $l = Join-Path $scriptDir 'azcopy.exe'
    if (Test-Path $l) { $AzCopyPath = $l } elseif (Get-Command azcopy -ErrorAction SilentlyContinue) { $AzCopyPath = (Get-Command azcopy).Source }
}
if ($AzCopyPath -and (Test-Path $AzCopyPath)) {
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $ver = (& $AzCopyPath --version 2>&1 | Out-String).Trim() } catch { $ver = $_.Exception.Message } finally { $ErrorActionPreference = $prev }
    Add-Check 'AzCopy' 'PASS' ($ver.Split("`n")[0].Trim())
} else { Add-Check 'AzCopy' 'FAIL' 'azcopy.exe not found (same folder as the scripts, PATH, or -AzCopyPath).' }

# 2. SAS URL
if (-not $Url -and $AskForUrl) {
    $sec = Read-Host 'Paste the container SAS URL (hidden)' -AsSecureString
    $Url = [System.Net.NetworkCredential]::new('', $sec).Password
}
$expiry = $null
if ($Url) {
    if ($Url -notmatch '^https://([^/]+\.blob\.core\.windows\.net)/([^/?]+)') {
        Add-Check 'SAS URL' 'FAIL' 'Not a valid https://<account>.blob.core.windows.net/<container>?<sas> URL.'
    } else {
        $hostName = $Matches[1]; $container = $Matches[2]
        Add-Check 'Container name' 'PASS' $container
        try {
            $ok = Test-NetConnection -ComputerName $hostName -Port 443 -InformationLevel Quiet -WarningAction SilentlyContinue
            if ($ok) { Add-Check 'Outbound HTTPS (443)' 'PASS' $hostName } else { Add-Check 'Outbound HTTPS (443)' 'FAIL' "Cannot reach ${hostName}:443 (firewall, DNS or proxy)." }
        } catch { Add-Check 'Outbound HTTPS (443)' 'WARN' $_.Exception.Message }

        $q = @{}
        foreach ($p in ([uri]$Url).Query.TrimStart('?').Split('&')) { $kv = $p.Split('=', 2); if ($kv.Count -eq 2) { $q[$kv[0]] = [uri]::UnescapeDataString($kv[1]) } }
        $perm = $q['sp']
        $need = if ($Mode -eq 'Upload') { 'racw' } else { 'rl' }
        if ($perm) {
            $missing = @($need.ToCharArray() | Where-Object { $perm -notmatch [regex]::Escape($_) })
            $extra = @($perm.ToCharArray() | Where-Object { $need -notmatch [regex]::Escape($_) })
            if ($missing.Count) { Add-Check 'SAS permissions' 'FAIL' "sp=$perm is missing: $($missing -join ' ') (needs $need)." }
            elseif ($extra.Count) { Add-Check 'SAS permissions' 'WARN' "sp=$perm has more than needed ($need). Extra: $($extra -join ' ')." }
            else { Add-Check 'SAS permissions' 'PASS' "sp=$perm" }
        } else { Add-Check 'SAS permissions' 'WARN' 'No sp= found (stored access policy?). Cannot verify.' }
        if ($q['spr'] -and $q['spr'] -ne 'https') { Add-Check 'SAS protocol' 'WARN' "spr=$($q['spr']); HTTPS only is recommended." }
        $e = [datetimeoffset]::MinValue
        if ($q['se'] -and [datetimeoffset]::TryParse($q['se'], [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$e)) { $expiry = $e }
        else { Add-Check 'SAS expiry' 'WARN' 'No readable se= in the URL.' }
        if ($q['sip']) { Add-Check 'SAS IP restriction' 'PASS' "sip=$($q['sip'])" } else { Add-Check 'SAS IP restriction' 'WARN' 'Not restricted to an IP range.' }
        if ($q['skoid'] -or $q['sktid']) { Add-Check 'SAS type' 'PASS' 'User delegation SAS (signed with Entra ID).' } else { Add-Check 'SAS type' 'WARN' 'Looks like an account-key or policy SAS. A user delegation SAS is recommended.' }
    }
}

# 3. Path and size
[double]$bytes = 0
if ($Mode -eq 'Upload') {
    if (-not (Test-Path $Path)) { Add-Check 'Source folder' 'FAIL' "Not found: $Path" }
    elseif ($SkipInventory) { Add-Check 'Source inventory' 'WARN' 'Skipped. Using -ExpectedGB for the estimate.'; $bytes = $ExpectedGB * 1e9 }
    else {
        Write-Host 'Measuring the source folder (can take minutes on large trees)...'
        $m = Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum
        $bytes = [double]$m.Sum
        Add-Check 'Source inventory' 'PASS' ("{0:N0} files, {1:N1} GB" -f $m.Count, ($bytes / 1e9))
    }
} else {
    $bytes = $ExpectedGB * 1e9
    $root = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($Path))
    $drive = if ($root -match '^[A-Za-z]:\\') { Get-PSDrive -Name $root.Substring(0, 1) -ErrorAction SilentlyContinue } else { $null }
    if ($drive) {
        $freeGB = $drive.Free / 1e9
        $needGB = $ExpectedGB * 1.1
        if ($freeGB -ge $needGB) { Add-Check 'Free disk space' 'PASS' ("{0:N0} GB free, {1:N0} GB needed (data + 10 percent)" -f $freeGB, $needGB) }
        else { Add-Check 'Free disk space' 'FAIL' ("{0:N0} GB free, {1:N0} GB needed (data + 10 percent)" -f $freeGB, $needGB) }
    } else { Add-Check 'Free disk space' 'WARN' "Cannot read the drive for $Path" }
    if ((Test-Path $Path) -and (Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue | Select-Object -First 1)) {
        Add-Check 'Destination folder' 'WARN' 'Not empty. The final Azure-vs-local count will include existing files.'
    }
}

# 4. Time estimate vs SAS lifetime
if ($bytes -gt 0) {
    $effMbps = $LinkMbps * $Efficiency
    $secs = $bytes * 8 / ($effMbps * 1e6)
    $eta = [TimeSpan]::FromSeconds($secs)
    Add-Check 'Transfer estimate' 'PASS' ("{0:N1} GB at ~{1:N0} Mbps effective = about {2} (hh:mm:ss). Many small files can double this." -f ($bytes / 1e9), $effMbps, (Format-Span $eta))
    if ($expiry) {
        $left = $expiry - [datetimeoffset]::UtcNow
        $required = [TimeSpan]::FromSeconds($secs * $SafetyMargin)
        if ($left.TotalSeconds -le 0) { Add-Check 'SAS lifetime' 'FAIL' 'The SAS has already expired.' }
        elseif ($left -lt $required) { Add-Check 'SAS lifetime' 'FAIL' ("{0} left, but estimate x {1} margin = {2}. Request a longer-lived SAS." -f (Format-Span $left), $SafetyMargin, (Format-Span $required)) }
        else { Add-Check 'SAS lifetime' 'PASS' ("{0} left, estimate x {1} margin = {2}." -f (Format-Span $left), $SafetyMargin, (Format-Span $required)) }
    }
}

Write-Host ''
$fail = @($checks | Where-Object Status -eq 'FAIL').Count
$warn = @($checks | Where-Object Status -eq 'WARN').Count
if ($fail) { Write-Host "RESULT: NOT READY ($fail failed, $warn warning(s))." -ForegroundColor Red; exit 1 }
elseif ($warn) { Write-Host "RESULT: READY WITH WARNINGS ($warn)." -ForegroundColor Yellow; exit 0 }
else { Write-Host 'RESULT: READY.' -ForegroundColor Green; exit 0 }
