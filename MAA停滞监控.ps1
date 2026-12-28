param(
  [string]$GuiLog = '',
  [string]$AsstLog = '',
  [int]$StallMinutes = 0,
  [int]$PollSeconds = 30,
  [string]$ConfigFile = '',
  [string]$NotifyScript = (Join-Path $PSScriptRoot 'send_alert_mail.ps1'),
  [string]$SubjectFile = (Join-Path $PSScriptRoot 'stall_subject.txt'),
  [string]$BodyFile = (Join-Path $PSScriptRoot 'stall_body.txt'),
  [string]$ReportDir = ''
)

. (Join-Path $PSScriptRoot 'MAA监控配置.ps1')
. (Join-Path $PSScriptRoot 'MAA游戏助手.ps1')
$ConfigFile = Get-MonitorConfigPath -ConfigFile $ConfigFile
$cfg = Get-MonitorConfig -ConfigFile $ConfigFile
if (-not $GuiLog) { $GuiLog = [string]$cfg.GuiLog }
if (-not $AsstLog) { $AsstLog = [string]$cfg.AsstLog }
if (-not $ReportDir) { $ReportDir = [string]$cfg.Workspace }
if ($StallMinutes -le 0) { $StallMinutes = [int]$cfg.MonitorStallMinutes }
$stateDirForPause = [string]$cfg.StateDir
if (-not $stateDirForPause) { $stateDirForPause = Join-Path $PSScriptRoot 'maa-monitor-state' }
$PauseFlag = Join-Path $stateDirForPause 'paused.flag'

function Get-ShareLen([string]$p) {
  try {
    $fs = [System.IO.File]::Open($p, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try { return [long]$fs.Length } finally { $fs.Dispose() }
  } catch { return [long]-1 }
}

function Get-LogTail([string]$p, [int]$maxBytes) {
  try {
    $fs = [System.IO.File]::Open($p, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
      $len = $fs.Length
      $start = [Math]::Max(0, $len - $maxBytes)
      $fs.Seek($start, [System.IO.SeekOrigin]::Begin) | Out-Null
      $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
      return $sr.ReadToEnd()
    } finally { $fs.Dispose() }
  } catch { return '' }
}

function Get-MaaRunState {
  $tail = Get-LogTail $GuiLog 300000
  if (-not $tail) { return 'unknown' }
  $ms = [regex]::Matches($tail, 'Idle: (true to false|false to true)')
  if ($ms.Count -eq 0) { return 'unknown' }
  if ($ms[$ms.Count - 1].Groups[1].Value -eq 'true to false') { return 'running' }
  return 'idle'
}

. (Join-Path $PSScriptRoot 'maa-network-schedule.ps1')
$lastLen = Get-ShareLen $AsstLog
$lastChange = Get-Date
$lastState = ''
while ($true) {
  Start-Sleep -Seconds $PollSeconds
  if (Test-Path -LiteralPath $PauseFlag) {
    $lastLen = Get-ShareLen $AsstLog
    $lastChange = Get-Date
    $lastState = ''
    continue
  }
  if (Test-NetworkCut -ConfigFile $ConfigFile) {
    $lastLen = Get-ShareLen $AsstLog
    $lastChange = Get-Date
    continue
  }
  $state = Get-MaaRunState
  if ($state -ne $lastState) {
    Write-Output ("[{0}] maa state: {1}" -f (Get-Date -Format 'HH:mm:ss'), $state)
    $lastState = $state
  }
  $len = Get-ShareLen $AsstLog
  if ($len -lt 0) { continue }
  if ($len -ne $lastLen) {
    $lastLen = $len
    $lastChange = Get-Date
    continue
  }
  if ($state -eq 'idle' -or $state -eq 'unknown') {
    $lastChange = Get-Date
    continue
  }
  $quiet = ((Get-Date) - $lastChange).TotalMinutes
  if ($quiet -ge $StallMinutes) {
    $msg = ("=== STALL TRIGGER {0} === asst.log unchanged for {1:F1} min while MAA state={2}; size={3}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $quiet, $state, $len)
    Write-Output $msg
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $reportPath = Join-Path $ReportDir ("report_stall_watch_" + $stamp + ".txt")
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("MAA stall report - " + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
    [void]$sb.AppendLine("=== 报告注释 ===")
    [void]$sb.AppendLine("[注释] 本报告由停滞监控生成：MAA 在运行状态下 asst.log 长时间没有更新，疑似卡死或无响应。")
    [void]$sb.AppendLine("[事件说明] " + (Get-MaaEventAnnotation -Type 'maa-stall' -Detail $msg))
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine($msg)
    [void]$sb.AppendLine("asst.log: " + $AsstLog + "  gui.log: " + $GuiLog)
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("=== asst.log TAIL ===")
    [void]$sb.AppendLine("[注释] 这一段是 asst.log 的末尾，用来看 MAA 最后执行到哪一步。")
    [void]$sb.AppendLine((Get-LogTail $AsstLog 16384))
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("=== gui.log TAIL ===")
    [void]$sb.AppendLine("[注释] 这一段是 gui.log 的末尾，用来看任务队列和运行状态。")
    [void]$sb.AppendLine((Get-LogTail $GuiLog 8192))
    [System.IO.File]::WriteAllText($reportPath, $sb.ToString(), [System.Text.Encoding]::UTF8)
    Write-Output ("REPORT: " + $reportPath)
    try {
      if (Test-Path -LiteralPath $NotifyScript) {
        & $NotifyScript -SubjectFile $SubjectFile -BodyFile $BodyFile -Attach $reportPath
      } else { Write-Output ("NOTIFY SCRIPT MISSING: " + $NotifyScript) }
    } catch { Write-Output ("EMAIL FAILED: " + $_.Exception.Message) }
    exit 0
  }
}
