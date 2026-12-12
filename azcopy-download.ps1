<#
.SYNOPSIS
  Baixa o conteudo de um container do Azure Blob Storage para uma pasta local usando AzCopy.
  Otimizado para velocidade, com retry automatico, validacao de MD5, log e relatorio final.

.EXAMPLE
  .\azcopy-download.ps1 -DestinationPath "E:\dados"

.EXAMPLE
  .\azcopy-download.ps1 -DestinationPath "E:\dados" -Concurrency 128 -CapMbps 500

.NOTES
  - azcopy.exe deve estar na MESMA pasta deste script (ou use -AzCopyPath).
  - Os arquivos ficam em <DestinationPath>\<nome-do-container>\...
  - Precisa apenas de saida HTTPS (TCP 443) para <conta>.blob.core.windows.net.
  - Pode rodar de novo a qualquer momento: arquivos ja baixados sao pulados.
  - Use uma URL com SAS de LEITURA/LISTA (permissoes r + l). A permissao de lista
    e necessaria para a conferencia final (contagem e tamanho no Azure vs. local).
  - O relatorio (download-report-<data>.txt) e salvo na pasta de logs ao final.
#>

param(
    [Parameter(Mandatory = $true)]
    [string]$DestinationPath,

    [string]$SourceUrl,               # URL do container com SAS. Se omitida, sera pedida (entrada oculta)
    [string]$AzCopyPath,

    [int]$Concurrency = 64,
    [int]$BufferGB    = 2,
    [int]$CapMbps     = 0,            # limite de banda em Mbps (0 = sem limite)
    [switch]$SkipMd5Check,            # nao valida MD5 no download (mais rapido, menos seguro)
    [switch]$SkipVerify,              # nao faz a conferencia final de contagem/tamanho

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

# ---------- funcoes auxiliares ----------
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
    catch { return "(nao foi possivel executar o azcopy: $($_.Exception.Message))" }
    finally { $ErrorActionPreference = $old }
}
function Sum-Prop($items, [string]$prop) {
    $vals = @($items | Where-Object { $null -ne $_.$prop } | ForEach-Object { $_.$prop })
    if ($vals.Count -eq 0) { return $null }
    return ($vals | Measure-Object -Sum).Sum
}

# --- Localiza o AzCopy ---
if (-not $AzCopyPath) {
    $local = Join-Path $ScriptDir "azcopy.exe"
    if (Test-Path $local) { $AzCopyPath = $local }
    elseif (Get-Command azcopy -ErrorAction SilentlyContinue) { $AzCopyPath = (Get-Command azcopy).Source }
    else { throw "azcopy.exe nao encontrado. Coloque-o na mesma pasta deste script." }
}

$DestinationPath = $DestinationPath.Trim('"').TrimEnd('\')
New-Item -ItemType Directory -Force -Path $DestinationPath | Out-Null

if (-not $SourceUrl) {
    $secure = Read-Host "Cole a URL do container com o token (SAS)" -AsSecureString
    $SourceUrl = [System.Net.NetworkCredential]::new("", $secure).Password
}
if ($SourceUrl -notmatch '^https://[^/]+\.blob\.core\.windows\.net/') {
    throw "A URL de origem nao parece valida."
}
$srcDisplay = $SourceUrl.Split('?')[0]      # o token SAS nunca e gravado em arquivo
$segments   = ([uri]$SourceUrl).AbsolutePath.Trim('/').Split('/')
$leaf       = $segments[-1]                  # pasta criada localmente pelo AzCopy
$localRoot  = Join-Path $DestinationPath $leaf

# --- Ajustes de desempenho ---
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
Write-Host "Destino:      $DestinationPath"
Write-Host "Paralelismo:  $Concurrency | Limite: $(if ($CapMbps) { "$CapMbps Mbps" } else { 'sem limite' }) | Valida MD5: $(-not $SkipMd5Check)"
Write-Host "Logs:         $LogDir"
Write-Host ""

# --- Execucao com retry ---
$runStart = Get-Date
$success = $false
$attempts = @()
for ($attempt = 1; $attempt -le $MaxRetries -and -not $success; $attempt++) {
    Write-Host "=== Tentativa $attempt de $MaxRetries ($(Get-Date -Format 'dd/MM/yyyy HH:mm:ss')) ==="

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
        Write-Warning "AzCopy terminou com codigo $code."
        if ($attempt -lt $MaxRetries) {
            Write-Host "Nova tentativa em $RetryDelaySeconds s (arquivos ja baixados serao pulados)..."
            Start-Sleep -Seconds $RetryDelaySeconds
        }
    }
}
$runEnd = Get-Date

# --- Conferencia final: Azure x local ---
Write-Host ""
Write-Host "Gerando relatorio..."

$remote = $null
$local  = $null
$verifyNote = ""
if (-not $SkipVerify) {
    Write-Host "Contando arquivos no Azure (requer permissao de lista na SAS)..."
    $tallyRaw = Invoke-AzCopyText @("list", $SourceUrl, "--running-tally", "--machine-readable")
    $tallyTail = (($tallyRaw -split "`r?`n") | Select-Object -Last 8) -join "`r`n"
    $rFiles = Get-Num $tallyTail '(?im)File count:\s*(\d+)\s*$'
    $rBytes = Get-Num $tallyTail '(?im)Total file size:\s*(\d+)\s*$'
    if ($null -ne $rFiles -and $null -ne $rBytes) { $remote = [pscustomobject]@{ Files = $rFiles; Bytes = $rBytes } }
    else { $verifyNote = "Nao foi possivel ler a contagem do Azure (SAS sem permissao de lista?). Saida:`r`n$tallyTail" }

    Write-Host "Contando arquivos locais em $localRoot ..."
    if (Test-Path $localRoot) {
        $m = Get-ChildItem -LiteralPath $localRoot -Recurse -File -Force -ErrorAction SilentlyContinue |
            Measure-Object -Property Length -Sum
        $local = [pscustomobject]@{ Files = [int64]$m.Count; Bytes = [int64]$m.Sum }
    }
    else { $verifyNote += "`r`nPasta local nao encontrada: $localRoot" }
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
$r.Add("RELATORIO DE DOWNLOAD (AZCOPY)")
$r.Add("==============================")
$r.Add("Gerado em:          $(Get-Date -Format 'dd/MM/yyyy HH:mm:ss')")
$r.Add("Computador/usuario: $([Environment]::MachineName) \ $env:USERNAME")
$r.Add("AzCopy:             $azVersion")
$r.Add("Origem:             $srcDisplay  (token SAS nunca e gravado)")
$r.Add("Destino:            $DestinationPath")
$r.Add("Configuracao:       paralelismo $Concurrency, limite $(if ($CapMbps) { "$CapMbps Mbps" } else { 'sem limite' }), MD5 $(if ($SkipMd5Check) { 'desligado' } else { 'ligado (FailIfDifferent)' })")
$r.Add("")
$r.Add("RESULTADO:          $(if ($finalOk) { 'SUCESSO' } else { 'FALHA / INCOMPLETO - veja detalhes abaixo' })")
$r.Add("Inicio:             $($runStart.ToString('dd/MM/yyyy HH:mm:ss'))")
$r.Add("Fim:                $($runEnd.ToString('dd/MM/yyyy HH:mm:ss'))")
$r.Add("Tempo total:        $(Format-Span ($runEnd - $runStart))  (tempo de transferencia $(Format-Span ([TimeSpan]::FromSeconds($xferSeconds))))")
$r.Add("Tentativas:         $($attempts.Count) de $MaxRetries")
if ($null -ne $totCompleted) { $r.Add("Arquivos baixados nesta execucao: $totCompleted") }
if ($null -ne $lastAttempt.Failed) { $r.Add("Arquivos com falha na ultima tentativa: $($lastAttempt.Failed)") }
if ($null -ne $totBytes) { $r.Add("Dados baixados nesta execucao: $(Format-Size $totBytes)") }
if ($avgMbps) { $r.Add("Velocidade media (estimativa): $avgMbps Mbps") }
$r.Add("")
$r.Add("CONFERENCIA AZURE x LOCAL")
$r.Add("-------------------------")
if ($SkipVerify) { $r.Add("Conferencia desativada (-SkipVerify).") }
else {
    if ($remote) { $r.Add("Azure ($leaf): $($remote.Files) arquivos, $(Format-Size $remote.Bytes) ($($remote.Bytes) bytes)") }
    if ($local)  { $r.Add("Local ($localRoot): $($local.Files) arquivos, $(Format-Size $local.Bytes) ($($local.Bytes) bytes)") }
    if ($remote -and $local) {
        $r.Add("Status: $(if ($verifyOk) { 'OK - contagem e tamanho conferem' } else { 'DIVERGENTE - investigar (arquivos extras na pasta local tambem causam diferenca)' })")
    }
    if ($verifyNote) { $r.Add($verifyNote) }
}
$r.Add("")
$r.Add("TENTATIVAS")
$r.Add("----------")
foreach ($a in $attempts) {
    $r.Add(("#{0}  {1} -> {2}  exit={3}  concluidos={4}  falhas={5}  pulados={6}  bytes={7}" -f `
        $a.N, $a.Start.ToString('HH:mm:ss'), $a.End.ToString('HH:mm:ss'), $a.Exit, $a.Completed, $a.Failed, $a.Skipped, $a.Bytes))
    $r.Add("    job id: $($a.JobId)")
}
$r.Add("")
$r.Add("RESUMOS DO AZCOPY (bruto)")
$r.Add("-------------------------")
foreach ($a in $attempts) {
    $r.Add("--- Tentativa $($a.N) ---")
    $r.Add($a.Summary)
}
$failedBlocks = @($attempts | Where-Object { $_.FailedTxt })
if ($failedBlocks.Count -gt 0) {
    $r.Add("")
    $r.Add("ARQUIVOS COM FALHA (primeiras 200 linhas por tentativa)")
    $r.Add("-----------------------------------------------------")
    foreach ($a in $failedBlocks) {
        $r.Add("--- Tentativa $($a.N) ---")
        $r.Add((($a.FailedTxt -split "`r?`n") | Select-Object -First 200) -join "`r`n")
    }
}
Set-Content -Path $reportPath -Value ($r -join "`r`n") -Encoding UTF8

# --- Mensagem final ---
$elapsed = $runEnd - $runStart
Write-Host ""
if ($finalOk) {
    Write-Host ("CONCLUIDO com sucesso em {0}." -f (Format-Span $elapsed)) -ForegroundColor Green
    if ($remote -and $local) {
        if ($verifyOk) { Write-Host "Conferencia Azure x local: OK ($($local.Files) arquivos, $(Format-Size $local.Bytes))." -ForegroundColor Green }
        else { Write-Host "ATENCAO: contagem/tamanho divergem entre Azure e local. Veja o relatorio." -ForegroundColor Yellow }
    }
    Write-Host "Relatorio: $reportPath"
    exit 0
}
else {
    Write-Host "NAO concluiu apos $($attempts.Count) tentativa(s)." -ForegroundColor Red
    Write-Host "Relatorio: $reportPath"
    Write-Host "Logs: $LogDir"
    exit 1
}
