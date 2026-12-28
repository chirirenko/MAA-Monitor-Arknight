param(
  [string]$GuiLog = '',
  [string]$PatternsFile = (Join-Path $PSScriptRoot 'maa_watch_patterns.txt'),
  [string]$ErrorPatternsFile = (Join-Path $PSScriptRoot 'maa_watch_error_patterns.txt'),
  [int]$PollSeconds = 5,
  [string]$ConfigFile = '',
  [string]$IgnoreWindowStart = '',
  [string]$IgnoreWindowEnd = '',
  [string]$NotifyScript = (Join-Path $PSScriptRoot 'send_alert_mail.ps1'),
  [string]$SubjectFile = (Join-Path $PSScriptRoot 'watch_subject.txt'),
  [string]$BodyFile = (Join-Path $PSScriptRoot 'watch_body.txt'),
  [string]$ReportDir = ''
)

. (Join-Path $PSScriptRoot 'MAA监控配置.ps1')
. (Join-Path $PSScriptRoot 'maa-network-schedule.ps1')
. (Join-Path $PSScriptRoot 'MAA游戏助手.ps1')
$ConfigFile = Get-MonitorConfigPath -ConfigFile $ConfigFile
$cfg = Get-MonitorConfig -ConfigFile $ConfigFile
$stateDirForPause = [string]$cfg.StateDir
if (-not $stateDirForPause) { $stateDirForPause = Join-Path $PSScriptRoot 'maa-monitor-state' }
$PauseFlag = Join-Path $stateDirForPause 'paused.flag'
$MaxLevelFlag = Join-Path $stateDirForPause 'max-level.flag'
if (-not $GuiLog) { $GuiLog = [string]$cfg.GuiLog }
if (-not $ReportDir) { $ReportDir = [string]$cfg.Workspace }
if (-not $IgnoreWindowStart) { $IgnoreWindowStart = [string]$cfg.MaintenanceStart }
if (-not $IgnoreWindowEnd) { $IgnoreWindowEnd = [string]$cfg.MaintenanceEnd }
$patterns = @(Get-Content -LiteralPath $PatternsFile -Encoding UTF8 | Where-Object { $_ -and $_.Trim() -ne '' })
if ($patterns.Count -eq 0) { Write-Output 'NO PATTERNS LOADED'; exit 1 }
$errorPatterns = @()
if (Test-Path -LiteralPath $ErrorPatternsFile) {
  $errorPatterns = @(Get-Content -LiteralPath $ErrorPatternsFile -Encoding UTF8 | Where-Object { $_ -and $_.Trim() -ne '' })
}

function ConvertTo-TimeOfDay([string]$s) {
  if ($s -match '^\d{1,2}:\d{2}$') { return [TimeSpan]::Parse($s, [Globalization.CultureInfo]::InvariantCulture) }
  return [datetime]::Parse($s).TimeOfDay
}
$ignoreStartTime = ConvertTo-TimeOfDay $IgnoreWindowStart
$ignoreEndTime = ConvertTo-TimeOfDay $IgnoreWindowEnd

function Read-NewText([string]$path, [ref]$pos) {
  if (-not (Test-Path -LiteralPath $path)) { return '' }
  $len = (Get-Item -LiteralPath $path).Length
  if ($len -lt $pos.Value) { $pos.Value = [long]0 }
  if ($len -eq $pos.Value) { return '' }
  $fs = [System.IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
  try {
    $fs.Seek($pos.Value, 'Begin') | Out-Null
    $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
    $text = $sr.ReadToEnd()
    $pos.Value = [long]$fs.Position
    $sr.Dispose()
  } finally {
    $fs.Dispose()
  }
  return $text
}

$pos = [long]0
if (Test-Path -LiteralPath $GuiLog) { $pos = [long](Get-Item -LiteralPath $GuiLog).Length }

while ($true) {
  Start-Sleep -Seconds $PollSeconds
  $new = Read-NewText $GuiLog ([ref]$pos)
  if ([string]::IsNullOrWhiteSpace($new)) { continue }
  if (Test-Path -LiteralPath $PauseFlag) { continue }
  if (Test-NetworkCut -ConfigFile $ConfigFile) { continue }
  $now = Get-Date
  $inIgnore = ($now.TimeOfDay -ge $ignoreStartTime) -and ($now.TimeOfDay -lt $ignoreEndTime)
  $hits = @()
  foreach ($line in ($new -split "`r?`n")) {
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    $matched = $false
    foreach ($pat in $patterns) {
      if ($line -match $pat) { $matched = $true; break }
    }
    if (-not $matched) { continue }
    if ($inIgnore) {
      $isErr = $false
      foreach ($ep in $errorPatterns) { if ($line -match $ep) { $isErr = $true; break } }
      if ($isErr) { continue }
    }
    $hits += $line
  }
  if ($hits.Count -gt 0) {
    Write-Output "=== TRIGGER $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') ==="
    $hits | ForEach-Object { Write-Output $_ }
    Start-Sleep -Seconds 3
    $after = Read-NewText $GuiLog ([ref]$pos)
    if ($after) { Write-Output '=== FOLLOW-UP ==='; Write-Output $after }

    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $reportPath = Join-Path $ReportDir ("report_maa_watch_" + $stamp + ".txt")
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("MAA watch report - " + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
    [void]$sb.AppendLine("gui.log: " + $GuiLog)
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("=== TRIGGER LINES ===")
    [void]$sb.AppendLine("[注释] 这一段是触发本次监控的 MAA gui.log 原始行；每行下方的注释解释该行含义，无法解释时写「未知事件」。")
    [void]$sb.AppendLine("[事件说明] " + (Get-MaaEventAnnotation -Type 'maa-event' -Detail '' -Lines $hits))
    foreach ($h in $hits) { [void]$sb.AppendLine($h); [void]$sb.AppendLine("  注释：" + (Get-MaaLogLineAnnotation -Line $h)) }
    if ($after) { [void]$sb.AppendLine(""); [void]$sb.AppendLine("=== FOLLOW-UP ==="); [void]$sb.AppendLine("[注释] 这一段是触发后立即新增的日志，通常显示 MAA 停止任务、报错汇总或 MAA 自带通知。"); [void]$sb.AppendLine($after) }
    try {
      [void]$sb.AppendLine(""); [void]$sb.AppendLine("=== gui.log TAIL (last 40 lines) ===")
      [void]$sb.AppendLine("[注释] 这一段是触发时 gui.log 的最后 40 行，用于还原事件发生前后的任务执行顺序。")
      $fs = [System.IO.File]::Open($GuiLog, 'Open', 'Read', 'ReadWrite')
      try {
        $start = [Math]::Max(0, $fs.Length - 16384)
        [void]$fs.Seek($start, 'Begin')
        $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
        $tail = $sr.ReadToEnd(); $sr.Dispose()
        $lines = @($tail -split "`r?`n")
        $lines | Select-Object -Last 40 | ForEach-Object { [void]$sb.AppendLine($_) }
      } finally { $fs.Dispose() }
    } catch { [void]$sb.AppendLine("failed to read gui.log tail: " + $_.Exception.Message) }
    $mailSubjectFile = $SubjectFile
    $mailBodyFile = $BodyFile
    $maxInfo = $null
    try { $maxInfo = Get-MaaMaxLevelEvidence -Cfg $cfg -WindowMinutes 20 } catch { $maxInfo = $null }
    if ($maxInfo -and $maxInfo.MaxLevel) {
      $mlStamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
      [void]$sb.AppendLine("")
      [void]$sb.AppendLine("=== MAX LEVEL STOP DETECTED ===")
      [void]$sb.AppendLine("[注释] 这一段是 asst.log 中的满级证据：MAA 自动肉鸽因当前主题等级达到上限而停止，而不是普通任务出错。")
      [void]$sb.AppendLine("原因: " + $maxInfo.Reason + "（asst.log " + $maxInfo.Cutoff + " 之后）")
      foreach ($mlLine in $maxInfo.Lines) { [void]$sb.AppendLine($mlLine) }
      [void]$sb.AppendLine("")
      [void]$sb.AppendLine("=== 处理 ===")
      [void]$sb.AppendLine("[注释] 这一段是监控采取的动作：进入满级待机、发邮件通知用户，只保留邮件应答。")
      [void]$sb.AppendLine("检测到自动肉鸽因等级满级停止：写 max-level.flag + paused.flag，服务进入满级待机（仅保留邮件应答，停止自动接管和其它监控）。")
      try { foreach ($cl in (Get-MaaRoguelikeConfigReport -Cfg $cfg)) { [void]$sb.AppendLine([string]$cl) } } catch {}
      [System.IO.File]::WriteAllText($reportPath, $sb.ToString(), [System.Text.Encoding]::UTF8)
      try { [System.IO.File]::WriteAllText($MaxLevelFlag, ('max-level ' + $mlStamp), [System.Text.Encoding]::UTF8) } catch {}
      try { [System.IO.File]::WriteAllText($PauseFlag, ('max-level ' + $mlStamp), [System.Text.Encoding]::UTF8) } catch {}
      $ms = Join-Path $stateDirForPause 'maxlevel_subject.txt'
      $mb = Join-Path $stateDirForPause 'maxlevel_body.txt'
      [System.IO.File]::WriteAllText($ms, '【MAA监控】自动肉鸽因等级满级停止，已转入满级待机', [System.Text.Encoding]::UTF8)
      $bb = New-Object System.Text.StringBuilder
      [void]$bb.AppendLine('监控检测到 MAA 自动肉鸽已因“肉鸽等级满级”停止。')
      [void]$bb.AppendLine('已停止自动接管和除邮件应答外的监控子进程，不会自动重启 MAA；仅保留邮件应答。')
      [void]$bb.AppendLine('')
      [void]$bb.AppendLine('时间：' + $mlStamp)
      [void]$bb.AppendLine('原因：' + $maxInfo.Reason)
      [void]$bb.AppendLine('证据：')
      foreach ($mlLine in $maxInfo.Lines) { [void]$bb.AppendLine('  ' + $mlLine) }
      [void]$bb.AppendLine('')
      try { foreach ($cl in (Get-MaaRoguelikeConfigReport -Cfg $cfg)) { [void]$bb.AppendLine([string]$cl) } } catch {}
      [void]$bb.AppendLine('')
      [void]$bb.AppendLine('如需切换肉鸽主题和开局分队并继续挂机，请回复本邮件（标题或正文）：')
      [void]$bb.AppendLine('  改配置 主题=萨米 分队=远程战术分队')
      [void]$bb.AppendLine('可选主题：傀影、水月、萨米、萨卡兹、界园、黑流树海（或古堡笔记/生态谱系/科考记录/假说辑录/游园纪念/源流堆栈）')
      [void]$bb.AppendLine('发送后监控会停止 MAA、备份并修改 MAA 配置，然后清除待机标记并恢复自动监控和接管。')
      [void]$bb.AppendLine('')
      [void]$bb.AppendLine('—— MAA 自动监控')
      [System.IO.File]::WriteAllText($mb, $bb.ToString(), [System.Text.Encoding]::UTF8)
      $mailSubjectFile = $ms
      $mailBodyFile = $mb
    } else {
      [System.IO.File]::WriteAllText($reportPath, $sb.ToString(), [System.Text.Encoding]::UTF8)
    }
    Write-Output ("REPORT: " + $reportPath)
    try {
      if (Test-Path -LiteralPath $NotifyScript) {
        & $NotifyScript -SubjectFile $mailSubjectFile -BodyFile $mailBodyFile -Attach $reportPath
      } else { Write-Output ("NOTIFY SCRIPT MISSING: " + $NotifyScript) }
    } catch { Write-Output ("EMAIL FAILED: " + $_.Exception.Message) }
    exit 0
  }
}
