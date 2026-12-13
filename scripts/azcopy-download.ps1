<#
.SYNOPSIS
  Downloads an Azure Blob container to a local folder with AzCopy, using a time-bound SAS URL.
  Tuned for large transfers: parallelism, automatic retries, MD5 validation, Azure-vs-local check, report.

.EXAMPLE
  .\azcopy-download.ps1 -DestinationPath "E:\restore"

.EXAMPLE
  .\azcopy-download.ps1 -DestinationPath "E:\restore" -Concurrency 128 -CapMbps 500

.EXAMPLE
  .\azcopy-download.ps1 -DestinationPath "E:\restore" -DryRun
  Lists what would be downloaded. Nothing is transferred.

.NOTES
  - azcopy.exe must be in the SAME folder as this script, on PATH, or passed with -AzCopyPath.
  - Files are saved under <DestinationPath>\<container-name>\...
  - Only outbound HTTPS (TCP 443) to <account>.blob.core.windows.net is required.
  - Safe to run again at any time: files already downloaded are skipped.
  - Use a SAS with Read + List (r l). List is needed for the final Azure-vs-local count and size check.
  - Use an EMPTY destination folder so the final comparison is accurate.
  - The SAS token is never written to disk. A report is saved in the log folder.
#>

param(
    [Parameter(Mandatory = $true)]
    [string]$DestinationPath,

    [string]$SourceUrl,               # Container URL with SAS. If omitted it is requested (hidden input)
    [string]$AzCopyPath,

    [int]$Concurrency = 64,
    [int]$BufferGB    = 2,
    [int]$CapMbps     = 0,            # bandwidth cap in Mbps (0 = unlimited)
    [switch]$SkipMd5Check,            # do not validate MD5 on download (faster, less safe)
    [switch]$SkipVerify,              # skip the final Azure-vs-local count and size check
    [switch]$DryRun,                  # list what would be downloaded, transfer nothing

    [int]$MinSasHours = 2,            # warn when the SAS has less than this many hours left
    [int]$MaxRetries = 5,
    [int]$RetryDelaySeconds = 60,
    [string]$LogDir                   # default: azcopy-logs folder next to the script
)

$ErrorActionPreference = "Stop"

# Script folder (works even when $PSScriptRoot is empty)
$ScriptDir = $PSScriptRoot
if (-not $ScriptDir -and $MyInvocation.MyCommand.Path) { $ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $ScriptDir) { $ScriptDir = (Get-Location).Path }
if (-not $LogDir) { $LogDir = Join-Path $ScriptDir "azcopy-logs" }

# ---------- helpers ----------
function Format-Size([double]$b) {
    if ($b -ge 1TB) { return ("{0:N2} TB" -f ($b / 1TB)) }
    if ($b -ge 1GB) { return ("{0:N2} GB" -f ($b / 1GB)) }
    if ($b -ge 1MB) { return ("{0:N2} MB" -f ($b / 1MB)) }
    return ("{0:N0} bytes" -f $b)
}
function Format-Span([TimeSpan]$t) {
    return ("{0:00}:{1:00}:{2:00}" -f [int][math]::Floor($t.TotalHours), $t.Minutes, $t.Seconds)
}
function Get-Num([string]$text, [string]$pattern) {
    if ($text -match $pattern) { return [int64]$Matches[1] }
    return $null
}
function Invoke-AzCopyText([string[]]$CmdArgs) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try { return ((& $script:AzCopyPath @CmdArgs 2>&1 | Out-String).Trim()) }
    catch { return "(could not run azcopy: $($_.Exception.Message))" }
    finally { $ErrorActionPreference = $old }
}
function Sum-Prop($items, [string]$prop) {
    $vals = @($items | Where-Object { $null -ne $_.$prop } | ForEach-Object { $_.$prop })
    if ($vals.Count -eq 0) { return $null }
    return ($vals | Measure-Object -Sum).Sum
}
# Reads the start (st) and expiry (se) of a SAS URL and refuses to run with an expired token.
function Test-SasWindow([string]$Url, [int]$MinHours) {
    $pairs = ([uri]$Url).Query.TrimStart('?').Split('&')
    $v = @{}
    foreach ($p in $pairs) { $kv = $p.Split('=', 2); if ($kv.Count -eq 2) { $v[$kv[0]] = [uri]::UnescapeDataString($kv[1]) } }
    $style = [Globalization.DateTimeStyles]::AssumeUniversal
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $now = [datetimeoffset]::UtcNow
    if ($v['st']) {
        $st = [datetimeoffset]::MinValue
        if ([datetimeoffset]::TryParse($v['st'], $inv, $style, [ref]$st) -and $st -gt $now) {
            Write-Warning ("The SAS is not valid yet (starts {0:u}). Requests fail with 403 until then." -f $st.UtcDateTime)
        }
    }
    if (-not $v['se']) { Write-Warning "No expiry (se=) found in the SAS; its lifetime cannot be checked."; return }
    $exp = [datetimeoffset]::MinValue
    if (-not [datetimeoffset]::TryParse($v['se'], $inv, $style, [ref]$exp)) { Write-Warning "Could not read the SAS expiry '$($v['se'])'."; return }
    $left = $exp - $now
    if ($left.TotalSeconds -le 0) { throw ("The SAS token expired at {0:u}. Ask for a new one." -f $exp.UtcDateTime) }
    Write-Host ("SAS expires:  {0:u}  ({1} remaining)" -f $exp.UtcDateTime, (Format-Span $left))
    if ($left.TotalHours -lt $MinHours) {
        Write-Warning "Less than $MinHours hour(s) left on the SAS. A long transfer may be cut off; request a longer-lived token."
    }
}

# --- Locate AzCopy ---
if (-not $AzCopyPath) {
    $local = Join-Path $ScriptDir "azcopy.exe"
    if (Test-Path $local) { $AzCopyPath = $local }
    elseif (Get-Command azcopy -ErrorAction SilentlyContinue) { $AzCopyPath = (Get-Command azcopy).Source }
    else { throw "azcopy.exe not found. Place it in the same folder as this script or add it to PATH." }
}

$DestinationPath = $DestinationPath.Trim('"').TrimEnd('\')
New-Item -ItemType Directory -Force -Path $DestinationPath | Out-Null

if (-not $SourceUrl) {
    $secure = Read-Host "Paste the container SAS URL (nothing will appear on screen)" -AsSecureString
    $SourceUrl = [System.Net.NetworkCredential]::new("", $secure).Password
}
if ($SourceUrl -notmatch '^https://[^/]+\.blob\.core\.windows\.net/') {
    throw "The source URL does not look valid. Paste the full container URL again, including the token after '?'."
}
$srcDisplay = $SourceUrl.Split('?')[0]      # the SAS token is never written anywhere
$segments   = ([uri]$SourceUrl).AbsolutePath.Trim('/').Split('/')
$leaf       = $segments[-1]                  # folder AzCopy creates locally (the container name)
$localRoot  = Join-Path $DestinationPath $leaf
Test-SasWindow -Url $SourceUrl -MinHours $MinSasHours

# --- Performance tuning ---
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
$env:AZCOPY_LOG_LOCATION      = $LogDir
$env:AZCOPY_JOB_PLAN_LOCATION = Join-Path $LogDir "plans"
$env:AZCOPY_CONCURRENCY_VALUE = "$Concurrency"
$env:AZCOPY_BUFFER_GB         = "$BufferGB"

$azArgs = @(
    "copy", $SourceUrl, $DestinationPath,
    "--recursive",
    "--overwrite=false",
    "--preserve-last-modified-time",
    "--log-level", "WARNING",
    "--output-level", "essential"
)
if (-not $SkipMd5Check) { $azArgs += @("--check-md5", "FailIfDifferent") }
if ($CapMbps -gt 0)     { $azArgs += @("--cap-mbps", "$CapMbps") }

Write-Host ""
Write-Host "Source:       $srcDisplay"
Write-Host "Destination:  $DestinationPath"
Write-Host "Concurrency:  $Concurrency | Speed cap: $(if ($CapMbps) { "$CapMbps Mbps" } else { 'none' }) | MD5 check: $(-not $SkipMd5Check)"
Write-Host "Logs:         $LogDir"
Write-Host ""

if ($DryRun) {
    Write-Host "DRY RUN: AzCopy lists what it would download. Nothing is transferred." -ForegroundColor Yellow
    $dryArgs = $azArgs + "--dry-run"
    & $AzCopyPath @dryArgs
    exit $LASTEXITCODE
}

# --- Run with retries ---
$runStart = Get-Date
$success = $false
$attempts = @()
for ($attempt = 1; $attempt -le $MaxRetries -and -not $success; $attempt++) {
    Write-Host "=== Attempt $attempt of $MaxRetries ($(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')) ==="

    $before = @(Get-ChildItem -Path $LogDir -Filter "*.log" -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
    $t0 = Get-Date
    & $AzCopyPath @azArgs
    $code = $LASTEXITCODE
    $t1 = Get-Date

    $newLog = Get-ChildItem -Path $LogDir -Filter "*.log" -ErrorAction SilentlyContinue |
        Where-Object { $before -notcontains $_.Name -and $_.Name -notlike "*scanning*" } |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    $jobId = if ($newLog) { $newLog.BaseName } else { $null }
    $summary = ""
    $failedList = ""
    if ($jobId) {
        $summary = Invoke-AzCopyText @("jobs", "show", $jobId)
        if ($code -ne 0) {
            $failedList = Invoke-AzCopyText @("jobs", "show", $jobId, "--with-status=Failed")
        }
    }

    $attempts += [pscustomobject]@{
        N         = $attempt
        Start     = $t0
        End       = $t1
        Exit      = $code
        JobId     = $jobId
        Completed = Get-Num $summary '(?i)Number of (?:File )?Transfers Completed:\s*(\d+)'
        Failed    = Get-Num $summary '(?i)Number of (?:File )?Transfers Failed:\s*(\d+)'
        Skipped   = Get-Num $summary '(?i)Number of (?:File )?Transfers Skipped:\s*(\d+)'
        Bytes     = Get-Num $summary '(?i)Total Number Of Bytes Transferred:\s*(\d+)'
        Summary   = $summary
        FailedTxt = $failedList
    }

    if ($code -eq 0) { $success = $true }
    else {
        Write-Warning "AzCopy exited with code $code."
        if ($attempt -lt $MaxRetries) {
            Write-Host "Retrying in $RetryDelaySeconds seconds (files already downloaded will be skipped)..."
            Start-Sleep -Seconds $RetryDelaySeconds
            try { Test-SasWindow -Url $SourceUrl -MinHours 0 }   # stop retrying if the SAS has expired
            catch { Write-Warning $_.Exception.Message; break }
        }
    }
}
$runEnd = Get-Date

# --- Final check: Azure vs local ---
Write-Host ""
Write-Host "Building the report..."

$remote = $null
$local  = $null
$verifyNote = ""
if (-not $SkipVerify) {
    Write-Host "Counting files in Azure (needs List permission on the SAS)..."
    $tallyRaw = Invoke-AzCopyText @("list", $SourceUrl, "--running-tally", "--machine-readable")
    $tallyTail = (($tallyRaw -split "`r?`n") | Select-Object -Last 8) -join "`r`n"
    $rFiles = Get-Num $tallyTail '(?im)File count:\s*(\d+)\s*$'
    $rBytes = Get-Num $tallyTail '(?im)Total file size:\s*(\d+)\s*$'
    if ($null -ne $rFiles -and $null -ne $rBytes) { $remote = [pscustomobject]@{ Files = $rFiles; Bytes = $rBytes } }
    else { $verifyNote = "Could not read the Azure count (SAS without List permission?). Output:`r`n$tallyTail" }

    Write-Host "Counting local files in $localRoot ..."
    if (Test-Path $localRoot) {
        $m = Get-ChildItem -LiteralPath $localRoot -Recurse -File -Force -ErrorAction SilentlyContinue |
            Measure-Object -Property Length -Sum
        $local = [pscustomobject]@{ Files = [int64]$m.Count; Bytes = [int64]$m.Sum }
    }
    else { $verifyNote += "`r`nLocal folder not found: $localRoot" }
}
$verifyOk = ($remote -and $local -and $remote.Files -eq $local.Files -and $remote.Bytes -eq $local.Bytes)

$totCompleted = Sum-Prop $attempts "Completed"
$totBytes     = Sum-Prop $attempts "Bytes"
$xferSeconds  = ($attempts | ForEach-Object { ($_.End - $_.Start).TotalSeconds } | Measure-Object -Sum).Sum
$lastAttempt  = $attempts[-1]
$finalOk      = $success -and (($null -eq $lastAttempt.Failed) -or ($lastAttempt.Failed -eq 0))
$avgMbps      = if ($totBytes -and $xferSeconds -gt 0) { [math]::Round($totBytes * 8 / 1e6 / $xferSeconds, 1) } else { $null }

$azVersion = Invoke-AzCopyText @("--version")
$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$reportPath = Join-Path $LogDir "download-report-$stamp.txt"

$r = New-Object System.Collections.Generic.List[string]
$r.Add("AZCOPY DOWNLOAD REPORT")
$r.Add("======================")
$r.Add("Generated:        $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')")
$r.Add("Computer / user:  $([Environment]::MachineName) \ $env:USERNAME")
$r.Add("AzCopy:           $azVersion")
$r.Add("Source:           $srcDisplay  (SAS token is never recorded)")
$r.Add("Destination:      $DestinationPath")
$r.Add("Settings:         concurrency $Concurrency, speed cap $(if ($CapMbps) { "$CapMbps Mbps" } else { 'none' }), MD5 $(if ($SkipMd5Check) { 'off' } else { 'on (FailIfDifferent)' })")
$r.Add("")
$r.Add("RESULT:           $(if ($finalOk) { 'SUCCESS' } else { 'FAILED / INCOMPLETE - see details below' })")
$r.Add("Started:          $($runStart.ToString('yyyy-MM-dd HH:mm:ss'))")
$r.Add("Finished:         $($runEnd.ToString('yyyy-MM-dd HH:mm:ss'))")
$r.Add("Total elapsed:    $(Format-Span ($runEnd - $runStart))  (transfer time $(Format-Span ([TimeSpan]::FromSeconds($xferSeconds))))")
$r.Add("Attempts used:    $($attempts.Count) of $MaxRetries")
if ($null -ne $totCompleted) { $r.Add("Files downloaded in this run: $totCompleted") }
if ($null -ne $lastAttempt.Failed) { $r.Add("Files failed in the last attempt: $($lastAttempt.Failed)") }
if ($null -ne $totBytes) { $r.Add("Data downloaded in this run: $(Format-Size $totBytes)") }
if ($avgMbps) { $r.Add("Average speed (estimate): $avgMbps Mbps") }
$r.Add("")
$r.Add("AZURE vs LOCAL CHECK")
$r.Add("--------------------")
if ($SkipVerify) { $r.Add("Check disabled (-SkipVerify).") }
else {
    if ($remote) { $r.Add("Azure ($leaf): $($remote.Files) files, $(Format-Size $remote.Bytes) ($($remote.Bytes) bytes)") }
    if ($local)  { $r.Add("Local ($localRoot): $($local.Files) files, $(Format-Size $local.Bytes) ($($local.Bytes) bytes)") }
    if ($remote -and $local) {
        $r.Add("Status: $(if ($verifyOk) { 'OK - counts and sizes match' } else { 'MISMATCH - investigate (extra files already in the local folder also cause a difference)' })")
    }
    if ($verifyNote) { $r.Add($verifyNote) }
}
$r.Add("")
$r.Add("ATTEMPTS")
$r.Add("--------")
foreach ($a in $attempts) {
    $r.Add(("#{0}  {1} -> {2}  exit={3}  completed={4}  failed={5}  skipped={6}  bytes={7}" -f `
        $a.N, $a.Start.ToString('HH:mm:ss'), $a.End.ToString('HH:mm:ss'), $a.Exit, $a.Completed, $a.Failed, $a.Skipped, $a.Bytes))
    $r.Add("    job id: $($a.JobId)")
}
$r.Add("")
$r.Add("AZCOPY JOB SUMMARIES (raw)")
$r.Add("--------------------------")
foreach ($a in $attempts) {
    $r.Add("--- Attempt $($a.N) ---")
    $r.Add($a.Summary)
}
$failedBlocks = @($attempts | Where-Object { $_.FailedTxt })
if ($failedBlocks.Count -gt 0) {
    $r.Add("")
    $r.Add("FAILED FILES (first 200 lines per attempt)")
    $r.Add("------------------------------------------")
    foreach ($a in $failedBlocks) {
        $r.Add("--- Attempt $($a.N) ---")
        $r.Add((($a.FailedTxt -split "`r?`n") | Select-Object -First 200) -join "`r`n")
    }
}
Set-Content -Path $reportPath -Value ($r -join "`r`n") -Encoding UTF8

# --- Final message ---
$elapsed = $runEnd - $runStart
Write-Host ""
if ($finalOk) {
    Write-Host ("COMPLETED successfully in {0}." -f (Format-Span $elapsed)) -ForegroundColor Green
    if ($remote -and $local) {
        if ($verifyOk) { Write-Host "Azure vs local check: OK ($($local.Files) files, $(Format-Size $local.Bytes))." -ForegroundColor Green }
        else { Write-Host "WARNING: counts/sizes differ between Azure and local. See the report." -ForegroundColor Yellow }
    }
    Write-Host "Report: $reportPath"
    exit 0
}
else {
    Write-Host "DID NOT COMPLETE after $($attempts.Count) attempt(s)." -ForegroundColor Red
    Write-Host "Report: $reportPath"
    Write-Host "Logs: $LogDir"
    exit 1
}
