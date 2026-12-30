param(
  [Parameter(Position = 0)][string]$Command = 'status',
  [Parameter(Position = 1)][string]$Arg1 = '',
  [switch]$Json,
  [string]$ConfigFile = ''
)
$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot 'MAA监控配置.ps1')
$ConfigFile = Get-MonitorConfigPath -ConfigFile $ConfigFile
if (-not (Test-Path -LiteralPath $ConfigFile)) { Write-Output ('config not found: ' + $ConfigFile); exit 1 }
$cfg = Get-MonitorConfig -ConfigFile $ConfigFile
. (Join-Path $PSScriptRoot 'maa-network-schedule.ps1')
. (Join-Path $PSScriptRoot 'MAA游戏助手.ps1')
$Workspace = $cfg.Workspace
$StateDir = $cfg.StateDir
$LockFile = Join-Path $StateDir 'service.lock'
$HeartbeatFile = Join-Path $StateDir 'heartbeat.json'
$StopFlag = Join-Path $StateDir 'stop.flag'
$PauseFlag = Join-Path $StateDir 'paused.flag'
$EventsFile = Join-Path $StateDir 'events.jsonl'
$ShotDir = Join-Path $StateDir 'screenshots'
$LogDir = Join-Path $StateDir 'logs'
$PowerShellExe = Join-Path $PSHOME 'powershell.exe'
if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }

function Get-ServicePid {
  if (-not (Test-Path -LiteralPath $LockFile)) { return 0 }
  $txt = ''
  try { $txt = [string](Get-Content -LiteralPath $LockFile -Raw -ErrorAction SilentlyContinue) } catch {}
  if (-not $txt) { return 0 }
  $n = 0
  try { $n = [int]($txt.Trim() -split '\s+')[0] } catch { return 0 }
  $p = Get-Process -Id $n -ErrorAction SilentlyContinue
  if (-not $p) { return 0 }
  try {
    $ci = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $n) -ErrorAction SilentlyContinue
    if ($ci -and $ci.CommandLine -match 'MAA监控服务') { return $n }
  } catch {}
  # CommandLine 可能因权限（服务以管理员运行时）读不到，退回按进程名确认
  if ($p.ProcessName -eq 'powershell') { return $n }
  return 0
}

function Read-ShareTail([string]$path, [int]$maxBytes = 300000) {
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

function Get-MaaGuiState {
  $t = Read-ShareTail $cfg.GuiLog 300000
  if (-not $t) { return 'unknown' }
  $ms = [regex]::Matches($t, 'Idle: (true|false) to (true|false)')
  if ($ms.Count -gt 0) {
    if ($ms[$ms.Count - 1].Groups[2].Value -eq 'true') { return 'idle' } else { return 'running' }
  }
  if ($t -match '正在运行中') { return 'running' }
  return 'unknown'
}

function Get-Events([int]$count = 8) {
  $list = @()
  if (-not (Test-Path -LiteralPath $EventsFile)) { return $list }
  try {
    $lines = @(Get-Content -LiteralPath $EventsFile -Encoding UTF8 -ErrorAction SilentlyContinue | Where-Object { $_ -and $_.Trim() })
    if ($lines.Count -gt $count) { $lines = @($lines | Select-Object -Last $count) }
    foreach ($l in $lines) {
      try { $list += ($l | ConvertFrom-Json) } catch { $list += [pscustomobject]@{ time = ''; type = 'raw'; detail = [string]$l; report = ''; action = '' } }
    }
  } catch {}
  return $list
}

function Get-StatusData {
  $now = Get-Date
  $svcPid = Get-ServicePid
  $hb = $null
  if (Test-Path -LiteralPath $HeartbeatFile) { try { $hb = Get-Content -LiteralPath $HeartbeatFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch {} }
  $hbAge = -1
  if ($hb -and $hb.time) { try { $hbAge = [Math]::Round(($now - [datetime]::Parse([string]$hb.time)).TotalSeconds, 0) } catch {} }
  $childList = @()
  if ($hb -and $hb.children) {
    foreach ($p in $hb.children.PSObject.Properties) {
      $cp = 0; $ca = $false; $cd = $false; $cs = ''; $cr = ''
      try {
        $cp = [int]$p.Value.pid
        if ($cp -gt 0) { $gp = Get-Process -Id $cp -ErrorAction SilentlyContinue; if ($gp) { $ca = $true } }
      } catch {}
      try { if ($p.Value.PSObject.Properties['disabled']) { $cd = [bool]$p.Value.disabled } } catch {}
      try { if ($p.Value.PSObject.Properties['state']) { $cs = [string]$p.Value.state } } catch {}
      try { if ($p.Value.PSObject.Properties['nextRetry']) { $cr = [string]$p.Value.nextRetry } } catch {}
      $childList += [pscustomobject]@{ name = $p.Name; pid = $cp; alive = $ca; state = $cs; disabled = $cd; nextRetry = $cr }
    }
  }
  $mailConfigured = $null; $mailMessage = ''
  if ($hb -and $hb.PSObject.Properties['mailConfigured']) {
    $mailConfigured = [bool]$hb.mailConfigured
    try { $mailMessage = [string]$hb.mailMessage } catch {}
  }
  $maaList = @(Get-Process -Name $cfg.MaaProcessName -ErrorAction SilentlyContinue)
  $maa = $null
  if ($maaList.Count -gt 0) {
    $m = $maaList[0]
    $res = $true; try { $res = [bool]$m.Responding } catch {}
    $st = ''
    try { $st = $m.StartTime.ToString('yyyy-MM-dd HH:mm:ss') } catch {}
    $maa = [pscustomobject]@{ pid = $m.Id; responding = $res; title = $m.MainWindowTitle; startTime = $st }
  }
  $guiState = Get-MaaGuiState
  $startupTask = $null
  try { $startupTask = Get-MaaStartUpTaskState -Cfg $cfg } catch {
    $startupTask = [pscustomobject]@{ Ok = $false; State = 'error'; Enabled = $null; Text = ('检测异常：' + $_.Exception.Message); ConfigPath = ''; Profile = ''; TaskCount = 0; EnabledCount = 0 }
  }
  $lastRecover = $null
  $lr = Join-Path $StateDir 'last-recover.json'
  if (Test-Path -LiteralPath $lr) { try { $lastRecover = Get-Content -LiteralPath $lr -Raw -Encoding UTF8 | ConvertFrom-Json } catch {} }
  $workerLease = $null
  try { $workerLease = Get-RecoveryWorkerLease -StateDir $StateDir } catch {}
  $recRunning = [bool]$workerLease
  if (-not $recRunning -and $hb -and $hb.recoveryRunning -and $hbAge -ge 0 -and $hbAge -lt 15) { $recRunning = $true }
  return [pscustomobject]@{
    time = $now.ToString('yyyy-MM-dd HH:mm:ss')
    servicePid = $svcPid
    heartbeatAgeSec = $hbAge
    paused = (Test-Path -LiteralPath $PauseFlag)
    maxLevelStandby = (Test-Path -LiteralPath (Join-Path $StateDir 'max-level.flag'))
    recoveryRunning = $recRunning
    recoveryWorkerPid = $(if ($workerLease) { [int]$workerLease.Pid } else { 0 })
    children = $childList
    mailConfigured = $mailConfigured
    mailMessage = $mailMessage
    maa = $maa
    maaState = $guiState
    startupTask = $startupTask
    lastRecover = $lastRecover
  }
}

function Show-Status {
  $s = Get-StatusData
  if ($Json) { $s | ConvertTo-Json -Depth 6; return }
  $lines = New-Object System.Collections.ArrayList
  [void]$lines.Add('=== MAA 监控中心 ===')
  [void]$lines.Add('时间: ' + $s.time)
  if ($s.servicePid -gt 0) { [void]$lines.Add('服务: 运行中 pid=' + $s.servicePid + ' 心跳=' + $s.heartbeatAgeSec + '秒前') }
  else { [void]$lines.Add('服务: 未运行') }
  $st = '自动恢复: ' + $(if ($s.paused) { '已暂停 (paused.flag)' } else { '启用中' }) + ' 接管运行中=' + $s.recoveryRunning
  if ($s.recoveryWorkerPid -gt 0) { $st += ' (worker pid=' + $s.recoveryWorkerPid + ')' }
  [void]$lines.Add($st)
  [void]$lines.Add('满级待机: ' + $(if ($s.maxLevelStandby) { '是（自动接管与其他监控已停止，仅保留邮件应答）' } else { '否' }))
  [void]$lines.Add('网络环境: ' + (Get-NetworkStatusText -ConfigFile $ConfigFile))
  if ($s.children.Count -eq 0) { [void]$lines.Add('监控子进程: (无心跳数据)') }
  foreach ($c in $s.children) {
    $cs = 'alive pid=' + $c.pid
    if ($c.disabled -or $c.state -eq 'disabled') { $cs = '已禁用（邮箱未配置或配置无效，不重启）' }
    elseif ($c.alive) { $cs = 'alive pid=' + $c.pid }
    elseif ($c.state -eq 'backoff') { $cs = '异常退出，等待重试 ' + $c.nextRetry }
    elseif ($c.state -eq 'standby') { $cs = '满级待机' }
    else { $cs = 'DEAD pid=' + $c.pid }
    [void]$lines.Add('  监控 ' + $c.name + ': ' + $cs)
  }
  if ($null -ne $s.mailConfigured -and -not [bool]$s.mailConfigured) {
    [void]$lines.Add('邮件应答: 已禁用（' + $s.mailMessage + '）；其它监控照常运行')
    [void]$lines.Add('          需要邮件远程指令时，请在“邮箱设置”保存并重启服务。')
  }
  if ($s.maa) { [void]$lines.Add('MAA: pid=' + $s.maa.pid + ' 响应=' + $s.maa.responding + ' GUI状态=' + $s.maaState + ' 窗口=' + $s.maa.title) }
  else { [void]$lines.Add('MAA: 未运行') }
  if ($s.startupTask) { [void]$lines.Add('开始唤醒任务: ' + $s.startupTask.Text + $(if ($s.startupTask.Profile) { '（配置档案=' + $s.startupTask.Profile + '）' } else { '' })) }
  [void]$lines.Add('最近事件:')
  foreach ($e in (Get-Events 6)) { [void]$lines.Add('  [' + $e.time + '] ' + $e.type + ' | ' + $e.detail + $(if ($e.report) { ' | ' + $e.report } else { '' })) }
  if ($s.lastRecover) {
    $ok = '失败'; if ($s.lastRecover.success) { $ok = '成功' }
    [void]$lines.Add('最近接管: ' + $s.lastRecover.time + ' ' + $s.lastRecover.trigger + ' L' + $s.lastRecover.level + ' ' + $ok)
  }
  $lines | ForEach-Object { Write-Output $_ }
}

function Show-Check {
  Show-Status
  Write-Output ''
  Write-Output '=== 诊断 ==='
  $tail = Read-ShareTail $cfg.GuiLog 200000
  if ($tail) {
    $keys = @($tail -split "`r?`n" | Where-Object { $_ -match '任务出错|开始任务:|任务已结束|任务已全部完成|已停止|Idle:|正在运行中|开始战斗|战斗完成|已开始探索|肉鸽结算' } | Select-Object -Last 12)
    Write-Output 'gui.log 关键行:'
    foreach ($k in $keys) { Write-Output ('  ' + $k) }
  }
  foreach ($f in @($cfg.GuiLog, $cfg.AsstLog)) {
    try { $fi = Get-Item -LiteralPath $f; Write-Output ((Split-Path $f -Leaf) + ': size=' + $fi.Length + ' mtime=' + $fi.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')) }
    catch { Write-Output ('日志缺失: ' + $f) }
  }
  if (-not (Test-Path -LiteralPath $ShotDir)) { New-Item -ItemType Directory -Path $ShotDir -Force | Out-Null }
  $shot = Join-Path $ShotDir ('check_' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '.png')
  $cap = Join-Path $PSScriptRoot 'mumu_capture.ps1'
  try {
    $cp = Start-Process -FilePath $PowerShellExe -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',$cap,'-TitleMatch',$cfg.GameWindowMatch,'-OutFile',$shot) -WindowStyle Hidden -PassThru
    [void]$cp.WaitForExit(15000)
  } catch {}
  if (Test-Path -LiteralPath $shot) { Write-Output ('游戏截图: ' + $shot) } else { Write-Output '游戏截图: 失败(窗口可能不存在)' }
}

function Stop-StrayMonitors {
  $still = @()
  try {
    $pat = 'MAA事件监控\.ps1|MAA停滞监控\.ps1|MAA邮件应答\.ps1|MAA维护后恢复监控\.ps1|MAA部署卡住监控\.ps1|MAA自动接管\.ps1|MAA网络状态监控\.ps1'
    $procs = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -and $_.CommandLine -match $pat } | Where-Object { $_.ProcessId -ne $PID })
    foreach ($p in $procs) {
      try { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue } catch {}
    }
    $dl = (Get-Date).AddSeconds(3)
    do {
      Start-Sleep -Milliseconds 200
      $still = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -and $_.CommandLine -match $pat -and $_.ProcessId -ne $PID } | Select-Object -ExpandProperty ProcessId)
    } while ($still.Count -gt 0 -and (Get-Date) -lt $dl)
  } catch {}
  return @($still)
}

function Get-RecoveryMatchingPids {
  $ids = @()
  try {
    $ids = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -and $_.CommandLine -match 'MAA自动接管\.ps1' -and $_.ProcessId -ne $PID } | Select-Object -ExpandProperty ProcessId)
  } catch {}
  return @($ids | Select-Object -Unique)
}

function Stop-RecoveryResidual {
  param([int]$GraceSec = 12, [string]$Reason = 'monitor-control')
  $lease = Get-RecoveryWorkerLease -StateDir $StateDir
  $match = @(Get-RecoveryMatchingPids)
  if (-not $lease -and $match.Count -eq 0) { return [pscustomobject]@{ Ok = $true; WasRunning = $false; Message = '没有运行中的恢复进程' } }
  [void](Set-RecoveryCancelSignal -StateDir $StateDir -Reason $Reason)
  $dl = (Get-Date).AddSeconds($GraceSec)
  do {
    $lease = Get-RecoveryWorkerLease -StateDir $StateDir
    $match = @(Get-RecoveryMatchingPids)
    if (-not $lease -and $match.Count -eq 0) { return [pscustomobject]@{ Ok = $true; WasRunning = $true; Message = '进行中的恢复已协作取消并确认退出' } }
    Start-Sleep -Milliseconds 250
  } while ((Get-Date) -lt $dl)
  # 仅对超过宽限期的真正残留进程强制结束；随后必须复查，不能仅凭 Stop-Process 不报错就声称退出。
  $ids = @()
  $lease = Get-RecoveryWorkerLease -StateDir $StateDir
  if ($lease) { $ids += $lease.Pid; if ($lease.LauncherPid -gt 0) { $ids += $lease.LauncherPid } }
  $ids += $match
  foreach ($id in @($ids | Select-Object -Unique)) {
    if ($id -and $id -ne $PID) { try { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue } catch {} }
  }
  Start-Sleep -Seconds 2
  $lease = Get-RecoveryWorkerLease -StateDir $StateDir
  $match = @(Get-RecoveryMatchingPids)
  if (-not $lease -and $match.Count -eq 0) { return [pscustomobject]@{ Ok = $true; WasRunning = $true; Message = '恢复进程未及时响应取消，已强制结束并确认退出' } }
  $left = @()
  if ($lease) { $left += $lease.Pid }
  $left += $match
  $left = @($left | Select-Object -Unique)
  return [pscustomobject]@{ Ok = $false; WasRunning = $true; Message = ('仍检测到恢复进程 pid=' + ($left -join ',')) }
}

function Invoke-AdbCmd {
  param([string[]]$AdbArgs, [int]$TimeoutSec = 15)
  $out = Join-Path $LogDir 'cli-adb-out.txt'
  $err = Join-Path $LogDir 'cli-adb-err.txt'
  Remove-Item -LiteralPath $out, $err -ErrorAction SilentlyContinue
  try {
    $a = @('-s', $cfg.AdbAddress) + $AdbArgs
    $p = Start-Process -FilePath $cfg.AdbPath -ArgumentList $a -WindowStyle Hidden -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
    if (-not $p.WaitForExit($TimeoutSec * 1000)) {
      try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch {}
      return 'TIMEOUT'
    }
    $o = ''; $e = ''
    try { if (Test-Path -LiteralPath $out) { $o = [System.IO.File]::ReadAllText($out) } } catch {}
    try { if (Test-Path -LiteralPath $err) { $e = [System.IO.File]::ReadAllText($err) } } catch {}
    return (($o + ' ' + $e).Trim())
  } catch { return ('ERR: ' + $_.Exception.Message) }
}

function Start-DetachedService {
  $svcPid = Get-ServicePid
  if ($svcPid -gt 0) { Write-Output ('服务已在运行 pid=' + $svcPid); return }
  if (Test-Path -LiteralPath $StopFlag) { Remove-Item -LiteralPath $StopFlag -Force -ErrorAction SilentlyContinue }
  Clear-RecoveryCancelSignal -StateDir $StateDir
  $svc = Join-Path $PSScriptRoot 'MAA监控服务.ps1'
  $cmdLine = '"' + $PowerShellExe + '" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $svc + '" -ConfigFile "' + $ConfigFile + '"'
  $started = $false
  try {
    $res = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cmdLine; CurrentDirectory = $Workspace } -ErrorAction Stop
    if ($res.ReturnValue -eq 0) { $started = $true; Write-Output ('已通过 WMI 启动服务 pid=' + $res.ProcessId) }
    else { Write-Output ('WMI 启动失败 ReturnValue=' + $res.ReturnValue) }
  } catch { Write-Output ('WMI 启动异常: ' + $_.Exception.Message) }
  if (-not $started) {
    try {
      $p = Start-Process -FilePath $PowerShellExe -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File',$svc,'-ConfigFile',$ConfigFile) -WindowStyle Hidden -PassThru
      Write-Output ('已通过 Start-Process 启动 pid=' + $p.Id)
    } catch { Write-Output ('启动失败: ' + $_.Exception.Message); return }
  }
  for ($i = 0; $i -lt 15; $i++) {
    Start-Sleep -Seconds 1
    if ((Get-ServicePid) -gt 0 -and (Test-Path -LiteralPath $HeartbeatFile)) { break }
  }
  Start-Sleep -Seconds 1
  Show-Status
}

function Stop-All {
  $svcPid = Get-ServicePid
  $hadService = ($svcPid -gt 0 -or (Test-Path -LiteralPath $StopFlag))
  # 先发取消信号，所有接管/模拟器/Sleep 都在有界时间内看到它；即使服务被强杀或本来已不在，worker 也会自取消。
  [void](Set-RecoveryCancelSignal -StateDir $StateDir -Reason 'stop-all')
  if ($hadService) {
    [System.IO.File]::WriteAllText($StopFlag, (Get-Date).ToString('o'), [System.Text.Encoding]::UTF8)
    if ($svcPid -gt 0) {
      $dl = (Get-Date).AddSeconds(20)
      while ((Get-Date) -lt $dl) {
        if (-not (Get-Process -Id $svcPid -ErrorAction SilentlyContinue)) { break }
        Start-Sleep -Milliseconds 500
      }
      if (Get-Process -Id $svcPid -ErrorAction SilentlyContinue) {
        Write-Output ('服务未在 20 秒内退出，强制结束 pid=' + $svcPid)
        try { Stop-Process -Id $svcPid -Force -ErrorAction SilentlyContinue } catch {}
        Start-Sleep -Seconds 2
      }
    }
  }
  $stray = @(Stop-StrayMonitors)
  $rr = Stop-RecoveryResidual -GraceSec 8 -Reason 'stop-all'
  $svcStill = ($svcPid -gt 0 -and (Get-Process -Id $svcPid -ErrorAction SilentlyContinue))
  if ($svcStill) {
    Write-Output ('服务进程仍存在 pid=' + $svcPid + '，无法确认已停止。请检查权限或手动结束。')
  } elseif (-not $rr.Ok -or $stray.Count -gt 0) {
    Write-Output ('服务已退出，但仍有残留监控/恢复进程：' + $rr.Message + $(if ($stray.Count -gt 0) { '；stray pid=' + ($stray -join ',') } else { '' }))
  } else {
    if (-not $hadService) { Write-Output '服务未运行' }
    Remove-Item -LiteralPath $StopFlag -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $LockFile -Force -ErrorAction SilentlyContinue
    Write-Output '服务已停止，未检测到残留的监控或恢复进程。'
  }
}

function Show-Events([int]$count = 10) {
  $evs = Get-Events $count
  if ($evs.Count -eq 0) { Write-Output '(无事件记录)'; return }
  foreach ($e in $evs) {
    Write-Output ('[' + $e.time + '] ' + $e.type + ' | ' + $e.detail + $(if ($e.report) { ' | ' + $e.report } else { '' }))
    try { Write-Output ('    注释: ' + (Get-MaaEventAnnotation -Type ([string]$e.type) -Detail ([string]$e.detail))) } catch { Write-Output '    注释: 未知事件' }
  }
}

function Do-Recover {
  $trig = 'manual'
  if ($Arg1) { $trig = $Arg1 }
  $existingLease = Get-RecoveryWorkerLease -StateDir $StateDir
  if ($existingLease) { Write-Output ('已有恢复进程在运行 pid=' + $existingLease.Pid + '；请等待其结束，或先 pause 取消。'); return }
  Clear-RecoveryCancelSignal -StateDir $StateDir
  $script = Join-Path $PSScriptRoot 'MAA自动接管.ps1'
  Write-Output ('调用 MAA自动接管.ps1 -Trigger ' + $trig + ' (可能需要一两分钟)...')
  & $PowerShellExe -NoProfile -ExecutionPolicy Bypass -File $script -Trigger $trig -ConfigFile $ConfigFile
  Write-Output ('recover exit code: ' + $LASTEXITCODE)
  $lr = Join-Path $StateDir 'last-recover.json'
  if (Test-Path -LiteralPath $lr) { Write-Output '--- last-recover.json ---'; Get-Content -LiteralPath $lr -Raw -Encoding UTF8 }
}

switch ($Command.ToLower()) {
  'status' { Show-Status }
  'check' { Show-Check }
  'events' {
    $n = 10
    if ($Arg1) { try { $n = [int]$Arg1 } catch {} }
    Show-Events $n
  }
  'start' { Start-DetachedService }
  'stop' { Stop-All }
  'pause' {
    [System.IO.File]::WriteAllText($PauseFlag, (Get-Date).ToString('o'), [System.Text.Encoding]::UTF8)
    $pr = Stop-RecoveryResidual -GraceSec 12 -Reason 'user-pause'
    if ($pr.Ok) { Write-Output ('已暂停自动恢复并取消正在进行的接管（' + $pr.Message + '）。恢复请用 resume。') }
    else { Write-Output ('已写暂停标记，但取消接管尚未完全确认：' + $pr.Message) }
  }
  'resume' {
    $lease = Get-RecoveryWorkerLease -StateDir $StateDir
    $match = @(Get-RecoveryMatchingPids)
    if ($lease -or $match.Count -gt 0) {
      Write-Output ('恢复进程仍在退出中' + $(if ($lease) { ' pid=' + $lease.Pid } else { '' }) + '；为安全未清除取消信号，请稍后重试 resume。')
      return
    }
    Clear-RecoveryCancelSignal -StateDir $StateDir
    Remove-Item -LiteralPath $PauseFlag -Force -ErrorAction SilentlyContinue
    Write-Output '已恢复自动接管。'
  }
  'recover' { Do-Recover }
  'wake-status' {
    $ws = Get-MaaStartUpTaskState -Cfg $cfg
    if ($Json) { $ws | ConvertTo-Json -Depth 4 }
    else {
      Write-Output ('MAA“开始唤醒”任务：' + $ws.Text + $(if ($ws.Profile) { '（配置档案：' + $ws.Profile + '）' } else { '' }))
      if ($ws.TaskCount -gt 1) { Write-Output ('检测到 ' + $ws.TaskCount + ' 个“开始唤醒”任务，其中已启用 ' + $ws.EnabledCount + ' 个。') }
    }
  }
  'roguelike-level' {
    . (Join-Path $PSScriptRoot 'MAA游戏助手.ps1')
    $script:GameConfigStateDir = [string]$StateDir
    $levelInfo = Get-MaaRoguelikeLevelReport -Cfg $cfg
    Write-Output $levelInfo
  }
  'start-emulator' {
    . (Join-Path $PSScriptRoot 'MAA游戏助手.ps1')
    $script:GameConfigStateDir = [string]$StateDir
    $emu = Ensure-GameEmulator -Cfg $cfg -Ask
    if ($emu -and $emu.Ok) { Write-Output ('模拟器已就绪: 设备 [' + $emu.DeviceIndex + '] ' + $emu.DeviceName + ' adb=' + $emu.Endpoint.Addr + $(if ($emu.Started) { ' (本次启动)' } else { ' (原本在运行)' })) }
    elseif ($emu) { Write-Output ('模拟器启动失败: ' + $emu.Error) }
    else { Write-Output '模拟器启动失败: 未检测到 MuMu 设备' }
  }
  'start-all' {
    $as = Join-Path $PSScriptRoot 'MAA自动启动.ps1'
    Write-Output '一键启动：先确保模拟器运行，再启动游戏/MAA 并点击 Link Start（约 1-3 分钟）...'
    & $PowerShellExe -NoProfile -ExecutionPolicy Bypass -File $as -Reason '手动一键启动' -NoEmail
    Write-Output ('autostart exit=' + $LASTEXITCODE)
  }
  'link-start' {
    $tc = Join-Path $PSScriptRoot 'takeover_click.ps1'
    try {
      $p = Start-Process -FilePath $PowerShellExe -Verb RunAs -WindowStyle Hidden -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',$tc) -PassThru
      if ($p.WaitForExit(25000)) { Write-Output ('点击 MAA 按钮完成 exit=' + $p.ExitCode) }
      else { Write-Output '点击超时' }
    } catch { Write-Output ('点击失败: ' + $_.Exception.Message) }
  }
  'restart-game' {
    Write-Output ('force-stop: ' + (Invoke-AdbCmd -AdbArgs @('shell','am','force-stop',$cfg.GamePackage)))
    Start-Sleep -Seconds 2
    Write-Output ('launch: ' + (Invoke-AdbCmd -AdbArgs @('shell','monkey','-p',$cfg.GamePackage,'-c','android.intent.category.LAUNCHER','1')))
    Start-Sleep -Seconds 5
    Write-Output '游戏已重启（如需一路接管到位，请优先用 recover 命令）'
  }
  'restart-maa' {
    $tmp = Join-Path $StateDir 'elevated-restart-maa.ps1'
    $code = "Stop-Process -Name '" + $cfg.MaaProcessName + "' -Force -ErrorAction SilentlyContinue`r`nStart-Sleep -Seconds 3`r`nStart-Process -FilePath '" + $cfg.MaaExe + "'"
    [System.IO.File]::WriteAllText($tmp, $code, [System.Text.Encoding]::UTF8)
    try {
      $p = Start-Process -FilePath $PowerShellExe -Verb RunAs -WindowStyle Hidden -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',$tmp) -PassThru
      if ($p.WaitForExit(45000)) { Write-Output ('已重启 MAA exit=' + $p.ExitCode) } else { Write-Output '重启 MAA 超时' }
    } catch { Write-Output ('重启 MAA 失败: ' + $_.Exception.Message) }
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    for ($i = 0; $i -lt 30; $i++) {
      Start-Sleep -Seconds 1
      $m = @(Get-Process -Name $cfg.MaaProcessName -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 })
      if ($m.Count -gt 0) { Write-Output ('MAA 已起来 pid=' + $m[0].Id); break }
    }
  }
  'help' {
    Write-Output @'
MAA 监控中心
用法: powershell -ExecutionPolicy Bypass -File MAA监控中心.ps1 <命令> [参数]
  status         查看服务/监控/MAA 状态
  wake-status    只读查询 MAA“开始唤醒”任务是否已启用
  start          启动常驻监控服务（脱离会话）
  stop           停止服务与全部监控子进程
  pause          暂停并取消正在进行的自动接管（监控继续跑）
  resume         清除暂停标记，恢复自动接管
  check          诊断一次并截取游戏画面
  events [N]     查看最近 N 条事件
  recover [原因] 立即执行一次自动接管
  roguelike-level 查询当前最近一局的肉鸽等级（asst.log / debug\\roguelike 最新截图 OCR）
  start-emulator 启动 MuMu 模拟器（使用默认设备）
  start-all      一键启动：模拟器 → 游戏 → MAA → Link Start
  link-start     只点击 MAA 的 Link Start 按钮
  restart-game   只通过 adb 重启游戏
  restart-maa    只重启 MAA
  help           显示本帮助
'@
  }
  default { Write-Output ('未知命令: ' + $Command + '（用 help 查看命令）') }
}
