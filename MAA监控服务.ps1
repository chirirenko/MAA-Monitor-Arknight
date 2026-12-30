param(
  [string]$ConfigFile = ''
)
$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot 'MAA监控配置.ps1')
$ConfigFile = Get-MonitorConfigPath -ConfigFile $ConfigFile
$cfg = Get-MonitorConfig -ConfigFile $ConfigFile
$script:mailReadiness = Get-MailConfigReadiness -ConfigFile (Get-MonitorMailConfigPath -Config $cfg)
$script:childFailures = @{}
. (Join-Path $PSScriptRoot 'maa-network-schedule.ps1')
$Workspace = $cfg.Workspace
$StateDir = $cfg.StateDir
$LogDir = Join-Path $StateDir 'logs'
foreach ($d in @($StateDir, $LogDir)) {
  if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}
$SvcLog = Join-Path $StateDir 'service.log'
$EventsFile = Join-Path $StateDir 'events.jsonl'
$HeartbeatFile = Join-Path $StateDir 'heartbeat.json'
$LockFile = Join-Path $StateDir 'service.lock'
$StopFlag = Join-Path $StateDir 'stop.flag'
$PauseFlag = Join-Path $StateDir 'paused.flag'
$MaxLevelFlag = Join-Path $StateDir 'max-level.flag'
$RepeatStateFile = Join-Path $StateDir 'repeat-error-state.json'
$ProgressPattern = '第\s*\d+\s*层|开始战斗[:：]|战斗完成|战斗失败|事件[:：]|已选择[:：]|识别到\s*\d+\s*个选项|已开始探索|肉鸽结算|节点[:：]|关卡[:：]|预见[:：]|获得收藏品|已放弃本次探索|探索结束|完成任务[:：](?!\s*自动肉鸽)'

function Write-SvcLog([string]$m) {
  try { Add-Content -LiteralPath $SvcLog -Value ('[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m) -Encoding UTF8 } catch {}
}

function Add-Event {
  param([string]$Type, [string]$Detail, [string]$Report = '', [string]$Action = '')
  $o = [ordered]@{ time = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); type = $Type; detail = $Detail; report = $Report; action = $Action }
  $line = ($o | ConvertTo-Json -Compress)
  try { Add-Content -LiteralPath $EventsFile -Value $line -Encoding UTF8 } catch {}
  Write-SvcLog ('EVENT ' + $line)
}

function Get-ShareTail([string]$path, [int]$maxBytes = 300000) {
  try {
    $fs = [System.IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
    try {
      $len = $fs.Length
      $start = [Math]::Max(0, $len - $maxBytes)
      [void]$fs.Seek($start, 'Begin')
      $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
      $t = $sr.ReadToEnd(); $sr.Dispose()
      return $t
    } finally { $fs.Dispose() }
  } catch { return '' }
}

function Get-ShareLen([string]$path) {
  try {
    $fs = [System.IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
    try { return [long]$fs.Length } finally { $fs.Dispose() }
  } catch { return [long]-1 }
}

function Get-MaaGuiState {
  $t = Get-ShareTail $cfg.GuiLog 300000
  if (-not $t) { return 'unknown' }
  $ms = [regex]::Matches($t, 'Idle: (true|false) to (true|false)')
  if ($ms.Count -gt 0) {
    $last = $ms[$ms.Count - 1]
    if ($last.Groups[2].Value -eq 'true') { return 'idle' } else { return 'running' }
  }
  if ($t -match '正在运行中') { return 'running' }
  return 'unknown'
}

function Get-NextMaintenance {
  $parts = ([string]$cfg.MaintenanceRecoverTime).Split(':')
  $now = Get-Date
  $target = Get-Date -Year $now.Year -Month $now.Month -Day $now.Day -Hour ([int]$parts[0]) -Minute ([int]$parts[1]) -Second 0
  if ($target -le $now.AddSeconds(5)) { $target = $target.AddDays(1) }
  return $target.ToString('yyyy-MM-dd HH:mm:ss')
}

function Get-NewestReport([string]$Pattern, [datetime]$Since) {
  try {
    $files = @(Get-ChildItem -LiteralPath $Workspace -Filter $Pattern -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $Since.AddSeconds(-2) } | Sort-Object LastWriteTime)
    if ($files.Count -gt 0) { return $files[$files.Count - 1].FullName }
  } catch {}
  return ''
}

function Get-ChildRestartDelay {
  param([int]$ConsecutiveFailures, [int]$BaseSeconds = 2, [int]$MaxSeconds = 60)
  if ($ConsecutiveFailures -lt 1) { return 0 }
  if ($BaseSeconds -lt 1) { $BaseSeconds = 1 }
  if ($MaxSeconds -lt $BaseSeconds) { $MaxSeconds = $BaseSeconds }
  $exponent = [Math]::Min($ConsecutiveFailures - 1, 20)
  $delay = [Math]::Min([double]$MaxSeconds, [double]$BaseSeconds * [Math]::Pow(2, $exponent))
  return [int][Math]::Ceiling($delay)
}

function Get-ChildBackoffPlan {
  param([double]$RunSeconds, [int]$PreviousFailures, [int]$StableSeconds = 60, [int]$BaseSeconds = 2, [int]$MaxSeconds = 60)
  if ($RunSeconds -ge $StableSeconds) { $PreviousFailures = 0 }
  if ($PreviousFailures -lt 0) { $PreviousFailures = 0 }
  $failures = $PreviousFailures + 1
  $delay = Get-ChildRestartDelay -ConsecutiveFailures $failures -BaseSeconds $BaseSeconds -MaxSeconds $MaxSeconds
  return [pscustomobject]@{
    FailureCount = $failures
    DelaySeconds = $delay
    State = 'backoff'
    Action = ('retry-in-' + $delay + 's')
  }
}

$childDefs = [ordered]@{
  'event'  = @{ Script = (Join-Path $PSScriptRoot 'MAA事件监控.ps1'); ReportPattern = 'report_maa_watch_*.txt'; EventType = 'maa-event'; AutoRecover = $true }
  'stall'  = @{ Script = (Join-Path $PSScriptRoot 'MAA停滞监控.ps1'); ReportPattern = 'report_stall_watch_*.txt'; EventType = 'maa-stall'; AutoRecover = $true }
  'inbox'  = @{ Script = (Join-Path $PSScriptRoot 'MAA邮件应答.ps1'); ReportPattern = ''; EventType = 'inbox-mail'; AutoRecover = $false }
  'maint'  = @{ Script = (Join-Path $PSScriptRoot 'MAA维护后恢复监控.ps1'); ReportPattern = 'report_maint_recover_*.txt'; EventType = 'maint-recover'; AutoRecover = $false }
  'deploy' = @{ Script = (Join-Path $PSScriptRoot 'MAA部署卡住监控.ps1'); ReportPattern = ''; EventType = 'deploy-exit'; AutoRecover = $false }
  'net'    = @{ Script = (Join-Path $PSScriptRoot 'MAA网络状态监控.ps1'); ReportPattern = ''; EventType = 'net-exit'; AutoRecover = $false }
}

function Start-Monitor([string]$Name) {
  $def = $childDefs[$Name]
  $log = Join-Path $LogDir ($Name + '.log')
  $err = Join-Path $LogDir ($Name + '.err.log')
  if ($Name -eq 'inbox' -and -not [bool]$script:mailReadiness.Available) {
    return [pscustomobject]@{
      Name = $Name; Proc = $null; StartTime = $null; Log = $log; Err = $err; Def = $def
      RetryAt = $null; Disabled = $true; DisabledReason = [string]$script:mailReadiness.Message
      State = 'disabled'; FailureCount = 0
    }
  }
  $failureCount = 0
  try { if ($script:childFailures.ContainsKey($Name)) { $failureCount = [int]$script:childFailures[$Name] } } catch {}
  $psArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $def.Script)
  switch ($Name) {
    'event'  { $psArgs += @('-ConfigFile', $ConfigFile, '-IgnoreWindowStart', $cfg.MaintenanceStart, '-IgnoreWindowEnd', $cfg.MaintenanceEnd, '-ReportDir', $Workspace) }
    'stall'  { $psArgs += @('-ConfigFile', $ConfigFile, '-StallMinutes', [string]$cfg.MonitorStallMinutes, '-ReportDir', $Workspace) }
    'maint'  { $psArgs += @('-ConfigFile', $ConfigFile, '-WatchAfter', (Get-NextMaintenance), '-ReportDir', $Workspace) }
    'deploy' { $psArgs += @('-ConfigFile', $ConfigFile, '-ReportDir', $Workspace) }
    'net'    { $psArgs += @('-ConfigFile', $ConfigFile) }
  }
  try {
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $psArgs -WindowStyle Hidden -PassThru -RedirectStandardOutput $log -RedirectStandardError $err
    # 重定向的 Start-Process 必须在退出前缓存 Handle，否则之后读取 ExitCode 会得到空值。
    try { $null = $p.Handle } catch {}
    Write-SvcLog ('started monitor ' + $Name + ' pid=' + $p.Id)
    return [pscustomobject]@{ Name = $Name; Proc = $p; StartTime = (Get-Date); Log = $log; Err = $err; Def = $def; RetryAt = $null; Disabled = $false; DisabledReason = ''; State = 'running'; FailureCount = $failureCount }
  } catch {
    Write-SvcLog ('failed to start ' + $Name + ': ' + $_.Exception.Message)
    return [pscustomobject]@{ Name = $Name; Proc = $null; StartTime = (Get-Date); Log = $log; Err = $err; Def = $def; RetryAt = (Get-Date).AddSeconds(10); Disabled = $false; DisabledReason = ''; State = 'backoff'; FailureCount = $failureCount }
  }
}

$script:recoverProc = $null
$script:pendingRecovery = $null
$wasNetCut = Test-NetworkCut -ConfigFile $ConfigFile

function Test-InMaintenance {
  try {
    $now = Get-Date
    $tod = $now.TimeOfDay
    $ms = [TimeSpan]::ParseExact([string]$cfg.MaintenanceStart, 'hh\:mm', [Globalization.CultureInfo]::InvariantCulture)
    $me = [TimeSpan]::ParseExact([string]$cfg.MaintenanceEnd, 'hh\:mm', [Globalization.CultureInfo]::InvariantCulture)
    if ($ms -le $me) { return ($tod -ge $ms -and $tod -lt $me) }
    return ($tod -ge $ms -or $tod -lt $me)
  } catch { return $false }
}

function Test-AutoStartRunning {
  try {
    $lf = Join-Path $StateDir 'autostart.lock'
    if (-not (Test-Path -LiteralPath $lf)) { return $false }
    $apid = [int]((Get-Content -LiteralPath $lf -Raw -ErrorAction SilentlyContinue).Trim())
    if ($apid -le 0) { return $false }
    return [bool](Get-Process -Id $apid -ErrorAction SilentlyContinue)
  } catch { return $false }
}

function Save-RepeatState {
  try {
    $o = [ordered]@{ count = [int]$script:repeatErrors; lastProgressAt = [string]$script:lastProgressAt }
    [System.IO.File]::WriteAllText($RepeatStateFile, ($o | ConvertTo-Json -Compress), [System.Text.Encoding]::UTF8)
  } catch {}
}

function Update-ProgressGauge {
  try {
    if (-not (Test-Path -LiteralPath $cfg.GuiLog)) { return }
    $fs = [System.IO.File]::Open($cfg.GuiLog, 'Open', 'Read', 'ReadWrite')
    try {
      $len = [long]$fs.Length
      if ($script:progressPos -lt 0 -or $script:progressPos -gt $len) { $script:progressPos = $len; return }
      if ($len -eq $script:progressPos) { return }
      [void]$fs.Seek($script:progressPos, 'Begin')
      $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
      $t = $sr.ReadToEnd(); $sr.Dispose()
      $script:progressPos = $len
    } finally { $fs.Dispose() }
    if (-not $t) { return }
    foreach ($line in ($t -split "`r?`n")) {
      if ($line -match $ProgressPattern) {
        $script:lastProgressAt = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        if ($script:repeatErrors -ne 0) {
          Write-SvcLog ('progress detected; reset repeat-error count=' + $script:repeatErrors + ' line=' + $line)
          $script:repeatErrors = 0
          Save-RepeatState
        }
        break
      }
    }
  } catch { Write-SvcLog ('progress gauge error: ' + $_.Exception.Message) }
}

function Register-RepeatError([string]$Type) {
  if ($Type -notin @('maa-event','maa-stall-short','maa-idle','maa-missing','maa-hung')) { return }
  $script:repeatErrors++
  Save-RepeatState
  $thr = 3
  try { if ($cfg.PSObject.Properties.Name -contains 'RepeatedErrorL3Threshold' -and $null -ne $cfg.RepeatedErrorL3Threshold) { $thr = [int]$cfg.RepeatedErrorL3Threshold } } catch {}
  if ($thr -lt 2) { $thr = 2 }
  Write-SvcLog ('repeated no-progress event count=' + $script:repeatErrors + '/' + $thr + ' lastProgress=' + [string]$script:lastProgressAt)
}

function Request-Recovery([string]$Type, [string]$Report = '', [int]$Force = 0, [switch]$NoRepeatCount) {
  if (Test-Path -LiteralPath $MaxLevelFlag) {
    Add-Event $Type 'suppressed by max-level.flag' $Report 'max-level-standby'
    return
  }
  if (Test-Path -LiteralPath $PauseFlag) {
    Add-Event $Type 'suppressed by paused.flag' $Report 'paused'
    return
  }
  if (Test-AutoStartRunning) {
    Add-Event $Type 'suppressed by autostart' $Report 'autostart'
    return
  }
  if (Test-InMaintenance) {
    Add-Event $Type 'suppressed by maintenance window' $Report 'maintenance'
    return
  }
  if (Test-NetworkCut -ConfigFile $ConfigFile) {
    Add-Event $Type 'suppressed by network cut window' $Report 'network-cut'
    return
  }
  if (-not $NoRepeatCount -and $Type -in @('maa-event','maa-stall-short','maa-idle','maa-missing','maa-hung')) {
    Register-RepeatError $Type
    $thr = 3
    try { if ($cfg.PSObject.Properties.Name -contains 'RepeatedErrorL3Threshold' -and $null -ne $cfg.RepeatedErrorL3Threshold) { $thr = [int]$cfg.RepeatedErrorL3Threshold } } catch {}
    if ($thr -lt 2) { $thr = 2 }
    if ($script:repeatErrors -ge $thr) {
      $Type = 'maa-repeat-error'
      $Force = 3
      Add-Event 'repeat-error-l3' ('no progress across ' + $script:repeatErrors + ' consecutive maa-events; escalating to L3') $Report 'l3'
      # 触发 L3 后清零本轮计数，避免恢复期间排队的事件立刻再次触发 L3。
      $script:repeatErrors = 0
      Save-RepeatState
    }
  }
  $running = $false
  if ($script:recoverProc) { try { $running = -not $script:recoverProc.HasExited } catch { $running = $false } }
  $existingWorker = Get-RecoveryWorkerLease -StateDir $StateDir
  if ($running -or $existingWorker) {
    $script:pendingRecovery = @{ type = $Type; report = $Report; force = $Force }
    Add-Event $Type ('queued while recovery running' + $(if (-not $running -and $existingWorker) { ' workerPid=' + $existingWorker.Pid } else { '' })) $Report 'queued'
    return
  }
  # 用户暂停/取消可能留下 recovery.cancel；新一轮必须显式清掉，否则 worker 会立即自取消。
  Clear-RecoveryCancelSignal -StateDir $StateDir
  if (Test-Path -LiteralPath $PauseFlag) {
    Add-Event $Type 'suppressed by paused.flag' $Report 'paused'
    return
  }
  $psArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PSScriptRoot 'MAA自动接管.ps1'), '-Trigger', $Type, '-ConfigFile', $ConfigFile)
  if ($Report) { $psArgs += @('-ReportFile', $Report) }
  if ($Force -gt 0) { $psArgs += @('-ForceLevel', [string]$Force) }
  $outLog = Join-Path $LogDir ('recover-' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '.log')
  $errLog = Join-Path $LogDir 'recover.err.log'
  try {
    $script:recoverProc = Start-Process -FilePath 'powershell.exe' -ArgumentList $psArgs -WindowStyle Hidden -PassThru -RedirectStandardOutput $outLog -RedirectStandardError $errLog
    # 保留原生句柄，确保恢复进程退出后可读取真实退出码。
    try { $null = $script:recoverProc.Handle } catch {}
    Add-Event 'auto-recover-start' ('trigger=' + $Type + ' forceLevel=' + $Force + ' report=' + $Report) $Report 'started'
  } catch {
    Add-Event 'auto-recover-start' ('failed: ' + $_.Exception.Message) $Report 'error'
  }
}

function Stop-RecoveryWorker {
  param([int]$GraceMs = 12000, [string]$Reason = 'service-stop')
  $lease = Get-RecoveryWorkerLease -StateDir $StateDir
  $wrapper = $script:recoverProc
  $wasRunning = [bool]($lease -or ($wrapper -and -not $wrapper.HasExited))
  if (-not $wasRunning) { return [pscustomobject]@{ Ok = $true; WasRunning = $false; ForceKilled = $false; ResidualPids = @(); Message = '没有运行中的恢复进程' } }
  [void](Set-RecoveryCancelSignal -StateDir $StateDir -Reason $Reason)
  $deadline = (Get-Date).AddMilliseconds($GraceMs)
  while ((Get-Date) -lt $deadline) {
    $wrapAlive = $false
    if ($wrapper) { try { $wrapAlive = -not $wrapper.HasExited } catch {} }
    $lease = Get-RecoveryWorkerLease -StateDir $StateDir
    if (-not $wrapAlive -and -not $lease) {
      $script:recoverProc = $null
      Write-SvcLog ('recovery worker stopped cooperatively reason=' + $Reason)
      return [pscustomobject]@{ Ok = $true; WasRunning = $true; ForceKilled = $false; ResidualPids = @(); Message = '恢复进程已协作取消并退出' }
    }
    Start-Sleep -Milliseconds 200
  }
  # 对真正不响应取消的进程才兜底强杀；强杀包装进程也会使 worker 的 launcher 检查失败而自取消。
  $forceKilled = $false
  if ($wrapper) {
    try { if (-not $wrapper.HasExited) { Stop-Process -Id $wrapper.Id -Force -ErrorAction Stop; $forceKilled = $true } } catch {}
  }
  $lease = Get-RecoveryWorkerLease -StateDir $StateDir
  if ($lease) {
    try { Stop-Process -Id $lease.Pid -Force -ErrorAction Stop; $forceKilled = $true } catch {}
  }
  $deadline2 = (Get-Date).AddSeconds(4)
  while ((Get-Date) -lt $deadline2) {
    $wrapAlive = $false
    if ($wrapper) { try { $wrapAlive = -not $wrapper.HasExited } catch {} }
    $lease = Get-RecoveryWorkerLease -StateDir $StateDir
    if (-not $wrapAlive -and -not $lease) { break }
    Start-Sleep -Milliseconds 150
  }
  $still = @()
  if ($wrapper) { try { if (-not $wrapper.HasExited) { $still += $wrapper.Id } } catch {} }
  $lease = Get-RecoveryWorkerLease -StateDir $StateDir
  if ($lease) { $still += $lease.Pid }
  $still = @($still | Select-Object -Unique)
  if ($still.Count -eq 0) {
    $script:recoverProc = $null
    Write-SvcLog ('recovery worker stopped after force-kill reason=' + $Reason)
    return [pscustomobject]@{ Ok = $true; WasRunning = $true; ForceKilled = $true; ResidualPids = @(); Message = '恢复进程未响应协作取消，已强制结束并确认退出' }
  }
  $msg = '恢复进程未能确认退出，残留 PID: ' + ($still -join ',')
  Write-SvcLog $msg
  return [pscustomobject]@{ Ok = $false; WasRunning = $true; ForceKilled = $forceKilled; ResidualPids = @($still); Message = $msg }
}

function Handle-ChildExit([pscustomobject]$Child, [string]$Name) {
  $def = $Child.Def
  $exitCode = -999
  try {
    if ($Child.Proc) {
      [void]$Child.Proc.WaitForExit(1000)
      $code = $Child.Proc.ExitCode
      if ($null -ne $code) { $exitCode = [int]$code }
    }
  } catch {}
  $report = ''
  if ($def.ReportPattern) { $report = Get-NewestReport $def.ReportPattern $Child.StartTime }
  $triggered = $false
  $detail = ''
  if ($Name -eq 'inbox') {
    $txt = ''
    try { $txt = Get-Content -LiteralPath $Child.Log -Raw -Encoding UTF8 -ErrorAction SilentlyContinue } catch {}
    if ($txt -match '=== MAIL TRIGGER') {
      $triggered = $true
      $detail = (($txt -split "`r?`n") | Where-Object { $_ -match 'NEW MAIL|from=|subject=|date=' } | Select-Object -Last 6) -join ' | '
    }
  } elseif ($report) {
    $triggered = $true
  }
  if ($triggered) {
    if ($detail) { Add-Event $def.EventType ($Name + ' exit=' + $exitCode + ' ' + $detail) $report '' }
    else { Add-Event $def.EventType ($Name + ' exit=' + $exitCode + ' triggered') $report '' }
    if ($def.AutoRecover) { Request-Recovery $def.EventType $report 0 }
  }
  return [pscustomobject]@{ Triggered = $triggered; ExitCode = $exitCode; Report = $report; Detail = $detail }
}

# ---- single instance lock ----
if (Test-Path -LiteralPath $LockFile) {
  $oldPid = 0
  try { $oldPid = [int](((Get-Content -LiteralPath $LockFile -Raw -ErrorAction SilentlyContinue).Trim() -split '\s+')[0]) } catch {}
  if ($oldPid -gt 0) {
    $p = Get-Process -Id $oldPid -ErrorAction SilentlyContinue
    if ($p) {
      $ci = $null
      try { $ci = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $oldPid) -ErrorAction SilentlyContinue } catch {}
      if ($ci -and $ci.CommandLine -match 'MAA监控服务') {
        Write-SvcLog ('service already running pid=' + $oldPid + '; new instance exits')
        exit 0
      }
    }
  }
  Remove-Item -LiteralPath $LockFile -Force -ErrorAction SilentlyContinue
}
if (Test-Path -LiteralPath $StopFlag) { Remove-Item -LiteralPath $StopFlag -Force -ErrorAction SilentlyContinue }
[System.IO.File]::WriteAllText($LockFile, [string]$PID, [System.Text.Encoding]::UTF8)
Write-SvcLog ('service started pid=' + $PID)
Add-Event 'service-start' ('pid=' + $PID) '' ''

# 上一次服务被强杀/异常退出时可能留下提升后的恢复 worker。先协作取消并确认它退出，
# 再清除旧 cancel，避免新服务与旧 worker 同时操作 MAA/模拟器。
$priorLease = Get-RecoveryWorkerLease -StateDir $StateDir
if ($priorLease) {
  Write-SvcLog ('found recovery worker from previous service pid=' + $priorLease.Pid + '; cancelling before startup')
  $priorStop = Stop-RecoveryWorker -GraceMs 12000 -Reason 'service-startup-cleanup'
  Write-SvcLog ('startup recovery cleanup: ' + $priorStop.Message)
  if (-not $priorStop.Ok) {
    Remove-Item -LiteralPath $LockFile -Force -ErrorAction SilentlyContinue
    exit 1
  }
}
Clear-RecoveryCancelSignal -StateDir $StateDir

# 启动时条件：处于断网时段 且 机器实际无网络 -> 关闭 MAA/MuMu 并睡眠，到联网时段自动唤醒并启动
try {
  $planScript = Join-Path $PSScriptRoot 'MAA网络计划.ps1'
  if (Test-Path -LiteralPath $planScript) {
    $sp = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File',$planScript,'-Mode','StartupSleep','-ConfigFile',$ConfigFile) -WindowStyle Hidden -PassThru
    [void]$sp.WaitForExit(900000)
    Write-SvcLog ('startup offline-sleep check finished exit=' + $sp.ExitCode)
  }
} catch { Write-SvcLog ('startup offline-sleep check error: ' + $_.Exception.Message) }

$initMaxStandby = Test-Path -LiteralPath $MaxLevelFlag
if ($initMaxStandby -and -not (Test-Path -LiteralPath $PauseFlag)) {
  try { [System.IO.File]::WriteAllText($PauseFlag, ('max-level ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' (startup)'), [System.Text.Encoding]::UTF8) } catch {}
}
$children = @{}
foreach ($n in @($childDefs.Keys)) {
  if ($initMaxStandby -and $n -ne 'inbox') { $children[$n] = $null }
  else { $children[$n] = Start-Monitor $n }
}
$script:maxStandby = $initMaxStandby
if ($children['inbox'] -and $children['inbox'].Disabled) {
  $disabledDetail = '未启动邮件应答：' + [string]$script:mailReadiness.Message + '；其它监控照常运行。保存邮箱设置后点“保存并重启服务”即可启用。'
  Add-Event 'inbox-disabled' $disabledDetail '' 'disabled'
  Write-SvcLog ('inbox responder disabled: ' + [string]$script:mailReadiness.Reason + ' - ' + [string]$script:mailReadiness.Message)
}

$idleSince = $null
$missingSince = $null
$hungSince = $null
$stallSince = Get-Date
$lastAsstLen = Get-ShareLen $cfg.AsstLog
$lastMaaState = 'unknown'
$lastMaaAlive = $false
$lastCheck = [datetime]::MinValue
$lastHb = [datetime]::MinValue
$lastCleanup = [datetime]::MinValue
$script:repeatErrors = 0
$script:lastProgressAt = ''
try {
  if (Test-Path -LiteralPath $RepeatStateFile) {
    $rs = Get-Content -LiteralPath $RepeatStateFile -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -ne $rs -and $null -ne $rs.count) { $script:repeatErrors = [int]$rs.count }
    if ($null -ne $rs -and $rs.lastProgressAt) { $script:lastProgressAt = [string]$rs.lastProgressAt }
  }
} catch {}
$script:progressPos = Get-ShareLen $cfg.GuiLog
if ($script:progressPos -lt 0) { $script:progressPos = 0 }
Write-SvcLog ('repeat-error state loaded count=' + $script:repeatErrors + ' lastProgress=' + $script:lastProgressAt)

function Write-Heartbeat {
  $map = [ordered]@{}
  foreach ($n in @($childDefs.Keys)) {
    $c = $children[$n]
    $alive = $false; $pn = 0; $disabled = $false; $state = 'missing'; $nextRetry = ''
    if ($c) {
      try { $disabled = [bool]$c.Disabled } catch {}
      if ($c.Proc) {
        try {
          $alive = -not $c.Proc.HasExited
          if ($alive) { $pn = [int]$c.Proc.Id }
        } catch {}
      }
      if ($disabled) { $state = 'disabled' }
      elseif ($alive) { $state = 'running' }
      elseif ($c.RetryAt) {
        $state = 'backoff'
        try { $nextRetry = $c.RetryAt.ToString('yyyy-MM-dd HH:mm:ss') } catch {}
      } else { $state = 'exited' }
    } elseif ($script:maxStandby -and $n -ne 'inbox') { $state = 'standby' }
    $map[$n] = [ordered]@{ pid = $pn; alive = $alive; state = $state; disabled = $disabled; nextRetry = $nextRetry }
  }
  $recAlive = $false
  if ($script:recoverProc) { try { $recAlive = -not $script:recoverProc.HasExited } catch {} }
  $workerLease = Get-RecoveryWorkerLease -StateDir $StateDir
  $workerPid = 0
  if ($workerLease) { $workerPid = [int]$workerLease.Pid }
  $hb = [ordered]@{
    time = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    pid = $PID
    paused = (Test-Path -LiteralPath $PauseFlag)
    recoveryRunning = [bool]($recAlive -or $workerLease)
    recoveryWrapperPid = $(if ($script:recoverProc) { [int]$script:recoverProc.Id } else { 0 })
    recoveryWorkerPid = $workerPid
    children = $map
    mailConfigured = [bool]$script:mailReadiness.Available
    mailMessage = [string]$script:mailReadiness.Message
    maaState = $lastMaaState
    maaAlive = $lastMaaAlive
    networkMode = (Get-NetworkConfig -ConfigFile $ConfigFile).Mode
    networkCut = (Test-NetworkCut -ConfigFile $ConfigFile)
    autostartRunning = (Test-AutoStartRunning)
    maxLevelStandby = $script:maxStandby
  }
  try { [System.IO.File]::WriteAllText($HeartbeatFile, ($hb | ConvertTo-Json -Depth 5), [System.Text.Encoding]::UTF8) } catch {}
}

while ($true) {
  if (Test-Path -LiteralPath $StopFlag) { Write-SvcLog 'stop.flag detected'; break }
  Update-ProgressGauge

  $maxNow = Test-Path -LiteralPath $MaxLevelFlag
  if ($maxNow -and -not $script:maxStandby) {
    $script:maxStandby = $true
    if (-not (Test-Path -LiteralPath $PauseFlag)) {
      try { [System.IO.File]::WriteAllText($PauseFlag, ('max-level ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')), [System.Text.Encoding]::UTF8) } catch {}
    }
    Add-Event 'max-level-standby' 'max-level stop detected; auto recovery and non-inbox monitors stopped; inbox remains' '' 'standby'
    if ($script:recoverProc -or (Get-RecoveryWorkerLease -StateDir $StateDir)) {
      $maxStop = Stop-RecoveryWorker -GraceMs 12000 -Reason 'max-level-standby'
      Write-SvcLog ('max-level recovery stop: ' + $maxStop.Message)
      if ($maxStop.Ok) { $script:recoverProc = $null }
    }
    $script:pendingRecovery = $null
    foreach ($n in @($childDefs.Keys)) {
      if ($n -eq 'inbox') { continue }
      $mc = $children[$n]
      if ($mc -and $mc.Proc) {
        try { if (-not $mc.Proc.HasExited) { Stop-Process -Id $mc.Proc.Id -Force -ErrorAction SilentlyContinue } } catch {}
      }
      $children[$n] = $null
    }
    $idleSince = $null; $missingSince = $null; $hungSince = $null; $stallSince = Get-Date
    $lastAsstLen = Get-ShareLen $cfg.AsstLog
    Write-SvcLog 'entered max-level standby; only inbox monitor remains'
  } elseif (-not $maxNow -and $script:maxStandby) {
    $script:maxStandby = $false
    if (Test-Path -LiteralPath $PauseFlag) {
      $pc = ''
      try { $pc = [System.IO.File]::ReadAllText($PauseFlag) } catch {}
      if ($pc -match 'max-level') { Remove-Item -LiteralPath $PauseFlag -Force -ErrorAction SilentlyContinue }
    }
    Add-Event 'max-level-resume' 'max-level.flag removed; monitors resuming' '' 'resume'
    $stallSince = Get-Date
    $lastAsstLen = Get-ShareLen $cfg.AsstLog
    Write-SvcLog 'left max-level standby; resuming monitors'
  }

  foreach ($n in @($childDefs.Keys)) {
    if ($script:maxStandby -and $n -ne 'inbox') {
      $c0 = $children[$n]
      if ($c0 -and $c0.Proc) {
        try { if (-not $c0.Proc.HasExited) { Stop-Process -Id $c0.Proc.Id -Force -ErrorAction SilentlyContinue } } catch {}
      }
      $children[$n] = $null
      continue
    }
    $c = $children[$n]
    if ($null -eq $c) { $children[$n] = Start-Monitor $n; continue }
    if ([bool]$c.Disabled) { continue }
    if ($c.RetryAt) {
      if ((Get-Date) -ge $c.RetryAt) { $children[$n] = Start-Monitor $n }
      continue
    }
    $ex = $false
    try { $ex = $c.Proc.HasExited } catch { $ex = $true }
    if ($ex) {
      $exitInfo = Handle-ChildExit $c $n
      if ($n -eq 'inbox' -and $exitInfo.ExitCode -eq 20) {
        $c.Disabled = $true
        $c.DisabledReason = '邮箱配置不可用，邮件应答已禁用'
        $c.State = 'disabled'
        $c.RetryAt = $null
        $children[$n] = $c
        Add-Event 'inbox-disabled' ('邮件应答未启动：邮箱配置缺失或无效（退出码 20）；其它监控照常运行。请保存邮箱设置并重启服务。') '' 'disabled'
        Write-SvcLog 'inbox responder exited with configuration-unavailable code 20; disabled until service restart'
        continue
      }
      if ($exitInfo.Triggered) {
        $script:childFailures[$n] = 0
        if ($n -ne 'inbox' -and ((Test-Path -LiteralPath $MaxLevelFlag) -or $script:maxStandby)) {
          $children[$n] = $null
        } else {
          $children[$n] = Start-Monitor $n
        }
      } else {
        $now = Get-Date
        $ranSeconds = 0
        try { if ($c.StartTime) { $ranSeconds = [Math]::Max(0, ($now - [datetime]$c.StartTime).TotalSeconds) } } catch {}
        $plan = Get-ChildBackoffPlan -RunSeconds $ranSeconds -PreviousFailures ([int]$script:childFailures[$n])
        $failures = [int]$plan.FailureCount
        $delay = [int]$plan.DelaySeconds
        $script:childFailures[$n] = $failures
        $c.RetryAt = $now.AddSeconds($delay)
        $c.State = [string]$plan.State
        $c.FailureCount = $failures
        $children[$n] = $c
        $action = [string]$plan.Action
        Add-Event ($n + '-exit') ('exit code ' + $exitInfo.ExitCode + ' without report; ran=' + [int]$ranSeconds + 's; consecutiveFailures=' + $failures + '; nextRetry=' + $delay + 's') '' $action
        Write-SvcLog ('monitor ' + $n + ' exited unexpectedly code=' + $exitInfo.ExitCode + '; restart in ' + $delay + 's (consecutiveFailures=' + $failures + ')')
      }
    }
  }

  # recovery process status
  if ($script:recoverProc) {
    $rex = $false
    try { $rex = $script:recoverProc.HasExited } catch { $rex = $true }
    $liveLease = Get-RecoveryWorkerLease -StateDir $StateDir
    # 包装进程退出后仍可能有余下收尾的提升 worker（或服务曾异常丢跟踪）。
    # 租约存在时保持 running，既不启动第二个恢复，也不提前清空跟踪。
    if ($rex -and $liveLease) {
      if (-not $script:warnedWrapperGone) {
        $script:warnedWrapperGone = $true
        Write-SvcLog ('recovery wrapper exited pid=' + $script:recoverProc.Id + ' but worker still alive pid=' + $liveLease.Pid)
      }
    } elseif ($rex) {
      $script:warnedWrapperGone = $false
      $code = -1
      try { $code = $script:recoverProc.ExitCode } catch {}
      $wrapperStarted = $null
      try { $wrapperStarted = $script:recoverProc.StartTime } catch {}
      $lastOk = $false
      $lastErr = ''
      try {
        $lf = Join-Path $StateDir 'last-recover.json'
        if (Test-Path -LiteralPath $lf) {
          $resultWritten = (Get-Item -LiteralPath $lf).LastWriteTime
          if (-not $wrapperStarted -or $resultWritten -ge $wrapperStarted.AddSeconds(-1)) {
            $lo = Get-Content -LiteralPath $lf -Raw -Encoding UTF8 | ConvertFrom-Json
            $lastOk = [bool]$lo.success
            $lastErr = [string]$lo.error
          } else { $lastErr = 'stale-result' }
        }
      } catch { $lastErr = 'result-read-error' }
      Add-Event 'auto-recover-end' ('exit=' + $code + ' success=' + $lastOk + ' error=' + $lastErr) '' 'done'
      $script:recoverProc = $null
      $idleSince = $null; $missingSince = $null; $hungSince = $null
      $stallSince = Get-Date
      $lastAsstLen = Get-ShareLen $cfg.AsstLog
      if ($script:pendingRecovery) {
        $pr = $script:pendingRecovery
        if (($lastOk -or $lastErr -eq 'cancelled' -or $lastErr -eq 'paused') -and $pr.type -ne 'maa-repeat-error') { $script:pendingRecovery = $null }
        else {
          $script:pendingRecovery = $null
          Start-Sleep -Seconds 3
          Request-Recovery $pr.type $pr.report $pr.force -NoRepeatCount
        }
      }
    }
  }

  if (((Get-Date) - $lastCheck).TotalSeconds -ge [double]$cfg.CheckIntervalSeconds) {
    $lastCheck = Get-Date
    $now = Get-Date
    $tod = $now.TimeOfDay
    $ms = [TimeSpan]::ParseExact([string]$cfg.MaintenanceStart, 'hh\:mm', [Globalization.CultureInfo]::InvariantCulture)
    $me = [TimeSpan]::ParseExact([string]$cfg.MaintenanceEnd, 'hh\:mm', [Globalization.CultureInfo]::InvariantCulture)
    $isMaint = $false
    if ($ms -le $me) { if ($tod -ge $ms -and $tod -lt $me) { $isMaint = $true } }
    else { if ($tod -ge $ms -or $tod -lt $me) { $isMaint = $true } }
    $paused = Test-Path -LiteralPath $PauseFlag
    $inNetCut = Test-NetworkCut -ConfigFile $ConfigFile
    $autoRunning = Test-AutoStartRunning

    $maaList = @(Get-Process -Name $cfg.MaaProcessName -ErrorAction SilentlyContinue)
    $maaAlive = ($maaList.Count -gt 0)
    $maaResponding = $true
    if ($maaAlive) {
      try { $maaResponding = [bool]($maaList | Select-Object -First 1).Responding } catch { $maaResponding = $true }
    }
    $lastMaaAlive = $maaAlive
    $guiState = Get-MaaGuiState
    $lastMaaState = $guiState

    # max-level standby: if MAA is manually running again, leave standby and resume monitoring
    if ($script:maxStandby -and $maxNow -and $maaAlive -and $guiState -eq 'running') {
      Remove-Item -LiteralPath $MaxLevelFlag -Force -ErrorAction SilentlyContinue
      if (Test-Path -LiteralPath $PauseFlag) {
        $pc0 = ''
        try { $pc0 = [System.IO.File]::ReadAllText($PauseFlag) } catch {}
        if ($pc0 -match 'max-level') { Remove-Item -LiteralPath $PauseFlag -Force -ErrorAction SilentlyContinue }
      }
      $script:maxStandby = $false
      $maxNow = $false
      $paused = Test-Path -LiteralPath $PauseFlag
      $idleSince = $null; $missingSince = $null; $hungSince = $null; $stallSince = $now
      $lastAsstLen = Get-ShareLen $cfg.AsstLog
      Add-Event 'max-level-manual-resume' 'MAA running again; left max-level standby and monitors resuming' '' 'resume'
      Write-SvcLog 'manual MAA run detected; left max-level standby'
    }

    if ($paused -or $inNetCut -or $autoRunning -or $script:maxStandby) {
      $idleSince = $null; $missingSince = $null; $hungSince = $null; $stallSince = $now
    } else {
      # missing MAA
      if (-not $maaAlive) {
        if (-not $missingSince) { $missingSince = $now }
        if (($now - $missingSince).TotalSeconds -ge [double]$cfg.MissingMaaSeconds -and -not $isMaint) {
          Request-Recovery 'maa-missing' '' 1
          $missingSince = $now
        }
      } else { $missingSince = $null }

      # hung MAA
      if ($maaAlive -and -not $maaResponding) {
        if (-not $hungSince) { $hungSince = $now }
        if (($now - $hungSince).TotalSeconds -ge [double]$cfg.MaaHungSeconds -and -not $isMaint) {
          Request-Recovery 'maa-hung' '' 3
          $hungSince = $now
        }
      } else { $hungSince = $null }

      # idle MAA
      if ($maaAlive -and $guiState -eq 'idle' -and -not $isMaint) {
        if (-not $idleSince) { $idleSince = $now }
        if (($now - $idleSince).TotalSeconds -ge [double]$cfg.IdleAutoRecoverSeconds) {
          Request-Recovery 'maa-idle' '' 0
          $idleSince = $now
        }
      } else { $idleSince = $null }

      # asst.log stalled while running
      $asstLen = Get-ShareLen $cfg.AsstLog
      if ($maaAlive -and $guiState -eq 'running' -and -not $isMaint) {
        if ($asstLen -ne $lastAsstLen) { $lastAsstLen = $asstLen; $stallSince = $now }
        elseif (-not $stallSince) { $stallSince = $now }
        if (($now - $stallSince).TotalMinutes -ge [double]$cfg.StallAsstMinutes) {
          Request-Recovery 'maa-stall-short' '' 2
          $stallSince = $now
        }
      } else {
        $lastAsstLen = $asstLen
        $stallSince = $now
      }
    }


    # 断网时段开始：询问是否睡眠电脑（到联网时段自动唤醒）
    if ($inNetCut -and -not $wasNetCut -and -not $paused) {
      try {
        $netCfgNow = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $sleepAsk = $true
        if ($netCfgNow.PSObject.Properties.Name -contains 'NetworkSleepAsk' -and $null -ne $netCfgNow.NetworkSleepAsk) { $sleepAsk = [bool]$netCfgNow.NetworkSleepAsk }
        if ($sleepAsk) {
          $cutWin = Get-NetworkCutWindow -ConfigFile $ConfigFile -Now $now
          if ($cutWin) {
            $promptFile = Join-Path $StateDir 'net-cut-prompted.txt'
            $key = $cutWin.Start.ToString('yyyy-MM-dd HH:mm')
            $prevKey = ''
            if (Test-Path -LiteralPath $promptFile) { try { $prevKey = (Get-Content -LiteralPath $promptFile -Raw -Encoding UTF8).Trim() } catch {} }
            if ($prevKey -ne $key) {
              $planScript = Join-Path $PSScriptRoot 'MAA网络计划.ps1'
              $pp = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File',$planScript,'-Mode','CutStart') -WindowStyle Hidden -PassThru
              [System.IO.File]::WriteAllText($promptFile, $key, [System.Text.Encoding]::UTF8)
              Add-Event 'net-sleep-prompt' ('cut window ' + $key + ' prompt pid=' + $pp.Id) '' 'prompt'
            }
          }
        }
      } catch { Write-SvcLog ('net sleep prompt error: ' + $_.Exception.Message) }
    }
    if (-not $inNetCut -and $wasNetCut) {
      try { Remove-Item -LiteralPath (Join-Path $StateDir 'net-cut-prompted.txt') -Force -ErrorAction SilentlyContinue } catch {}
    }
    $wasNetCut = $inNetCut

    if (((Get-Date) - $lastCleanup).TotalMinutes -ge 60) {
      $lastCleanup = Get-Date
      try { Invoke-MonitorCleanup -ConfigFile $ConfigFile } catch { Write-SvcLog ('cleanup error: ' + $_.Exception.Message) }
    }
  }

  if (((Get-Date) - $lastHb).TotalSeconds -ge 5) { $lastHb = Get-Date; Write-Heartbeat }
  Start-Sleep -Milliseconds 1000
}

Write-SvcLog 'stopping monitor children'
foreach ($n in @($childDefs.Keys)) {
  $c = $children[$n]
  if ($c -and $c.Proc) {
    try { if (-not $c.Proc.HasExited) { Stop-Process -Id $c.Proc.Id -Force -ErrorAction SilentlyContinue } } catch {}
  }
}
if ($script:recoverProc) {
  $endStop = Stop-RecoveryWorker -GraceMs 12000 -Reason 'service-stop'
  Write-SvcLog ('service-stop recovery: ' + $endStop.Message)
} else {
  # 即使服务没有记录到包装进程，也不能遗漏旧版或异常情况遗留的 worker 租约。
  if (Get-RecoveryWorkerLease -StateDir $StateDir) {
    $endStop = Stop-RecoveryWorker -GraceMs 12000 -Reason 'service-stop'
    Write-SvcLog ('service-stop orphan recovery: ' + $endStop.Message)
  }
}
foreach ($n in @($childDefs.Keys)) {
  $stoppedChild = $children[$n]
  if ($stoppedChild -and $stoppedChild.Proc) {
    try { if (-not $stoppedChild.Proc.HasExited) { [void]$stoppedChild.Proc.WaitForExit(2000) } } catch {}
    try { if (-not $stoppedChild.Proc.HasExited) { Write-SvcLog ('child still present after stop: ' + $n + ' pid=' + $stoppedChild.Proc.Id) } } catch {}
  }
}
Add-Event 'service-stop' ('pid=' + $PID) '' ''
Remove-Item -LiteralPath $StopFlag -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $LockFile -Force -ErrorAction SilentlyContinue
exit 0
