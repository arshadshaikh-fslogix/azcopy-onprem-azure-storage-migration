<#
.SYNOPSIS
  Uploads a local or UNC folder to an Azure Blob container with AzCopy, using a time-bound SAS URL.
  Tuned for large transfers: parallelism, automatic retries, MD5 stored per file, final report.

.EXAMPLE
  .\azcopy-upload.ps1 -SourcePath "E:\FSLogix_Profiles"
  (the script asks for the container SAS URL with hidden input)

.EXAMPLE
  .\azcopy-upload.ps1 -SourcePath "E:\FSLogix_Profiles" -CapMbps 300 -Concurrency 32

.EXAMPLE
  .\azcopy-upload.ps1 -SourcePath "E:\FSLogix_Profiles" -DryRun
  Lists what would be uploaded. Nothing is transferred.

.NOTES
  - azcopy.exe must be in the SAME folder as this script, on PATH, or passed with -AzCopyPath.
  - Only outbound HTTPS (TCP 443) to <account>.blob.core.windows.net is required.
  - Safe to run again at any time: files already uploaded are skipped (--overwrite=false).
  - The SAS needs permissions r a c w (Read, Add, Create, Write). List and Delete are not needed.
  - The SAS token is never written to disk. A report is saved in the log folder.
#>

param(
    [string]$SourcePath,
    [string]$DestinationUrl,          # Container URL with SAS token. If omitted it is requested (hidden input)
    [string]$AzCopyPath,

    [int]$Concurrency = 64,           # parallel transfers (32 for ~100-500 Mbps, 64-128 for 1 Gbps+)
    [int]$BlockSizeMB = 16,           # block size (16-32 is good for large files such as VHDX)
    [int]$BufferGB    = 2,            # RAM used as buffer (lower it on servers with little memory)
    [int]$CapMbps     = 0,            # bandwidth cap in Mbps (0 = unlimited)
    [string]$ExcludePattern,          # AzCopy --exclude-pattern, e.g. "*.lock;*.tmp"
    [switch]$SkipMd5,                 # skip MD5 at the source (faster, but the download cannot validate it)
    [switch]$SkipInventory,           # do not count source files/size for the report
    [switch]$DryRun,                  # list what would be uploaded, transfer nothing

    [int]$MinSasHours = 2,            # warn when the SAS has less than this many hours left
    [int]$MaxRetries = 5,             # how many times the job is re-run if it ends with failures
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

# --- Source and destination ---
if (-not $SourcePath) { $SourcePath = Read-Host "Enter the full path of the folder to upload (example: E:\FSLogix_Profiles)" }
$SourcePath = $SourcePath.Trim('"').TrimEnd('\')
if (-not (Test-Path $SourcePath)) { throw "Source folder not found: $SourcePath" }

if (-not $DestinationUrl) {
    $secure = Read-Host "Paste the container SAS URL (nothing will appear on screen)" -AsSecureString
    $DestinationUrl = [System.Net.NetworkCredential]::new("", $secure).Password
}
if ($DestinationUrl -notmatch '^https://[^/]+\.blob\.core\.windows\.net/') {
    throw "The destination URL does not look valid. Paste the full container URL again, including the token after '?'."
}
$destDisplay = $DestinationUrl.Split('?')[0]   # the SAS token is never written anywhere
Test-SasWindow -Url $DestinationUrl -MinHours $MinSasHours

# --- Performance tuning ---
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
$env:AZCOPY_LOG_LOCATION      = $LogDir
$env:AZCOPY_JOB_PLAN_LOCATION = Join-Path $LogDir "plans"
$env:AZCOPY_CONCURRENCY_VALUE = "$Concurrency"
$env:AZCOPY_BUFFER_GB         = "$BufferGB"

$azArgs = @(
    "copy", (Join-Path $SourcePath "*"), $DestinationUrl,
    "--recursive",
    "--overwrite=false",
    "--block-size-mb", "$BlockSizeMB",
    "--log-level", "WARNING",
    "--output-level", "essential"
)
if (-not $SkipMd5) { $azArgs += "--put-md5" }
if ($CapMbps -gt 0) { $azArgs += @("--cap-mbps", "$CapMbps") }
if ($ExcludePattern) { $azArgs += @("--exclude-pattern", $ExcludePattern) }

Write-Host ""
Write-Host "Source:       $SourcePath"
Write-Host "Destination:  $destDisplay"
Write-Host "Concurrency:  $Concurrency | Block size: $BlockSizeMB MB | Speed cap: $(if ($CapMbps) { "$CapMbps Mbps" } else { 'none' }) | MD5: $(if ($SkipMd5) { 'off' } else { 'on' })"
Write-Host "Logs:         $LogDir"
Write-Host ""

if ($DryRun) {
    Write-Host "DRY RUN: AzCopy lists what it would upload. Nothing is transferred." -ForegroundColor Yellow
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

    # find the job this attempt created, then ask AzCopy for its summary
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
            Write-Host "Retrying in $RetryDelaySeconds seconds (files already uploaded will be skipped)..."
            Start-Sleep -Seconds $RetryDelaySeconds
            try { Test-SasWindow -Url $DestinationUrl -MinHours 0 }   # stop retrying if the SAS has expired
            catch { Write-Warning $_.Exception.Message; break }
        }
    }
}
$runEnd = Get-Date

# --- Final report ---
Write-Host ""
Write-Host "Building the report..."

$inventory = $null
if (-not $SkipInventory) {
    Write-Host "Counting files in the source folder (this can take a few minutes on large folders)..."
    $m = Get-ChildItem -LiteralPath $SourcePath -Recurse -File -Force -ErrorAction SilentlyContinue |
        Measure-Object -Property Length -Sum
    $inventory = [pscustomobject]@{ Files = [int64]$m.Count; Bytes = [int64]$m.Sum }
}

$totCompleted = Sum-Prop $attempts "Completed"
$totFailed    = Sum-Prop $attempts "Failed"
$totBytes     = Sum-Prop $attempts "Bytes"
$xferSeconds  = ($attempts | ForEach-Object { ($_.End - $_.Start).TotalSeconds } | Measure-Object -Sum).Sum
$lastAttempt  = $attempts[-1]
$finalOk      = $success -and (($null -eq $lastAttempt.Failed) -or ($lastAttempt.Failed -eq 0))
$avgMbps      = if ($totBytes -and $xferSeconds -gt 0) { [math]::Round($totBytes * 8 / 1e6 / $xferSeconds, 1) } else { $null }

$azVersion = Invoke-AzCopyText @("--version")
$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$reportPath = Join-Path $LogDir "upload-report-$stamp.txt"

$r = New-Object System.Collections.Generic.List[string]
$r.Add("AZCOPY UPLOAD REPORT")
$r.Add("====================")
$r.Add("Generated:        $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')")
$r.Add("Computer / user:  $([Environment]::MachineName) \ $env:USERNAME")
$r.Add("AzCopy:           $azVersion")
$r.Add("Source folder:    $SourcePath")
$r.Add("Destination:      $destDisplay  (SAS token is never recorded)")
$r.Add("Settings:         concurrency $Concurrency, block $BlockSizeMB MB, speed cap $(if ($CapMbps) { "$CapMbps Mbps" } else { 'none' }), MD5 $(if ($SkipMd5) { 'off' } else { 'on' })")
$r.Add("")
$r.Add("RESULT:           $(if ($finalOk) { 'SUCCESS' } else { 'FAILED / INCOMPLETE - see details below' })")
$r.Add("Started:          $($runStart.ToString('yyyy-MM-dd HH:mm:ss'))")
$r.Add("Finished:         $($runEnd.ToString('yyyy-MM-dd HH:mm:ss'))")
$r.Add("Total elapsed:    $(Format-Span ($runEnd - $runStart))  (transfer time $(Format-Span ([TimeSpan]::FromSeconds($xferSeconds))))")
$r.Add("Attempts used:    $($attempts.Count) of $MaxRetries")
if ($inventory) { $r.Add("Source inventory: $($inventory.Files) files, $(Format-Size $inventory.Bytes) ($($inventory.Bytes) bytes)") }
if ($null -ne $totCompleted) { $r.Add("Files uploaded in this run (all attempts): $totCompleted") }
if ($null -ne $totFailed)    { $r.Add("Files failed in the last attempt:          $($lastAttempt.Failed)") }
if ($null -ne $totBytes)     { $r.Add("Data uploaded in this run: $(Format-Size $totBytes)") }
if ($avgMbps)                { $r.Add("Average speed (estimate):  $avgMbps Mbps") }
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
    Write-Host "Report saved to: $reportPath"
    Write-Host "Keep this report as the transfer record and share it with the receiving team."
    exit 0
}
else {
    Write-Host "FAILED after $($attempts.Count) attempt(s)." -ForegroundColor Red
    Write-Host "Report saved to: $reportPath"
    Write-Host "Keep the report and the logs from: $LogDir"
    exit 1
}
