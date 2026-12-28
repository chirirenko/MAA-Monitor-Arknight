param(
  [string]$GuiLog = '',
  [string]$AsstLog = '',
  [string]$WatchAfter = '',
  [int]$PollSeconds = 15,
  [int]$ObservationSeconds = 60,
  [string]$ConfigFile = '',
  [string]$TakeoverClick = (Join-Path $PSScriptRoot 'takeover_click.ps1'),
  [string]$NotifyScript = (Join-Path $PSScriptRoot 'send_alert_mail.ps1'),
  [string]$SubjectFile = (Join-Path $PSScriptRoot 'maint_subject.txt'),
  [string]$BodyFile = (Join-Path $PSScriptRoot 'maint_body.txt'),
  [string]$ReportDir = ''
)

. (Join-Path $PSScriptRoot 'MAA监控配置.ps1')
. (Join-Path $PSScriptRoot 'MAA游戏助手.ps1')
$ConfigFile = Get-MonitorConfigPath -ConfigFile $ConfigFile
$cfg = Get-MonitorConfig -ConfigFile $ConfigFile
if (-not $GuiLog) { $GuiLog = [string]$cfg.GuiLog }
if (-not $AsstLog) { $AsstLog = [string]$cfg.AsstLog }
if (-not $ReportDir) { $ReportDir = [string]$cfg.Workspace }
if (-not $WatchAfter) { $WatchAfter = (Get-NextDailyTimeHHmm ([string]$cfg.MaintenanceRecoverTime)).ToString('yyyy-MM-dd HH:mm:ss') }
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

function Log([string]$msg) {
  Write-Output ("[" + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + "] " + $msg)
}

. (Join-Path $PSScriptRoot 'maa-network-schedule.ps1')
$watch = [datetime]::Parse($WatchAfter)
while ((Get-Date) -lt $watch) {
  Start-Sleep -Seconds 5
}
Log ("maintenance recovery watch started; watchAfter=" + $watch.ToString('yyyy-MM-dd HH:mm:ss'))

$lastGui = Get-ShareLen $GuiLog
$lastAsst = Get-ShareLen $AsstLog
$lastActivity = Get-Date

while ($true) {
  Start-Sleep -Seconds $PollSeconds
  if (Test-Path -LiteralPath $PauseFlag) {
    $lastGui = Get-ShareLen $GuiLog
    $lastAsst = Get-ShareLen $AsstLog
    $lastActivity = Get-Date
    continue
  }
  if (Test-NetworkCut -ConfigFile $ConfigFile) {
    $lastGui = Get-ShareLen $GuiLog
    $lastAsst = Get-ShareLen $AsstLog
    $lastActivity = Get-Date
    continue
  }
  try {
    $alf = Join-Path ([string]$cfg.StateDir) 'autostart.lock'
    if (Test-Path -LiteralPath $alf) {
      $apid = [int]((Get-Content -LiteralPath $alf -Raw -ErrorAction SilentlyContinue).Trim())
      if ($apid -gt 0 -and (Get-Process -Id $apid -ErrorAction SilentlyContinue)) {
        $lastGui = Get-ShareLen $GuiLog
        $lastAsst = Get-ShareLen $AsstLog
        $lastActivity = Get-Date
        continue
      }
    }
  } catch {}
  $g = Get-ShareLen $GuiLog
  $a = Get-ShareLen $AsstLog
  if ($g -ne $lastGui -or $a -ne $lastAsst) {
    $lastGui = $g; $lastAsst = $a; $lastActivity = Get-Date
    continue
  }
  $quiet = ((Get-Date) - $lastActivity).TotalSeconds
  Log ("no log activity for {0:F0}s (gui={1} asst={2})" -f $quiet, $g, $a)
  if ($quiet -ge $ObservationSeconds) {
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $reportPath = Join-Path $ReportDir ("report_maint_recover_" + $stamp + ".txt")
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("MAA maintenance recovery report - " + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
    [void]$sb.AppendLine("=== 报告注释 ===")
    [void]$sb.AppendLine("[注释] 本报告由维护后恢复监控生成：维护窗口结束后，MAA 日志长时间没有活动，用于确认 MAA 是否卡住或没有启动。")
    [void]$sb.AppendLine("[事件说明] " + (Get-MaaEventAnnotation -Type 'maint-recover' -Detail ''))
    [void]$sb.AppendLine(("No log activity for {0:F0}s after {1}; gui.log size={2}, asst.log size={3}" -f $quiet, $watch.ToString('yyyy-MM-dd HH:mm:ss'), $g, $a))
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("=== asst.log TAIL (last 8KB) ===")
    [void]$sb.AppendLine("[注释] 这一段是 asst.log 的末尾，用来看 MAA 最后执行到哪一步。")
    [void]$sb.AppendLine((Get-LogTail $AsstLog 8192))
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("=== gui.log TAIL (last 8KB) ===")
    [void]$sb.AppendLine("[注释] 这一段是 gui.log 的末尾，用来看任务队列和运行状态。")
    [void]$sb.AppendLine((Get-LogTail $GuiLog 8192))
    [System.IO.File]::WriteAllText($reportPath, $sb.ToString(), [System.Text.Encoding]::UTF8)
    Log ("REPORT: " + $reportPath)

    try {
      if (Test-Path -LiteralPath $NotifyScript) {
        & $NotifyScript -SubjectFile $SubjectFile -BodyFile $BodyFile -Attach $reportPath
      } else { Log ("NOTIFY SCRIPT MISSING: " + $NotifyScript) }
    } catch { Log ("EMAIL FAILED: " + $_.Exception.Message) }

    try {
      if (Test-Path -LiteralPath $TakeoverClick) {
        $p = Start-Process powershell -Verb RunAs -WindowStyle Hidden -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $TakeoverClick) -PassThru
        if ($p.WaitForExit(15000)) { Log ("click exit=" + $p.ExitCode) } else { Log 'click TIMEOUT' }
      } else { Log ("TAKEOVER CLICK SCRIPT MISSING: " + $TakeoverClick) }
    } catch { Log ("CLICK FAILED: " + $_.Exception.Message) }

    Start-Sleep -Seconds 3
    Log ("post-click gui size=" + (Get-ShareLen $GuiLog) + " asst size=" + (Get-ShareLen $AsstLog))
    exit 0
  }
}
