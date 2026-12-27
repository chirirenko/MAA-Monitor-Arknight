param(
  [string]$Trigger = 'manual',
  [string]$ReportFile = '',
  [int]$ForceLevel = 0,
  [string]$ConfigFile = '',
  [int]$LauncherPid = 0,
  [switch]$NoEmail
)
$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot 'MAA监控配置.ps1')
$ConfigFile = Get-MonitorConfigPath -ConfigFile $ConfigFile

# ---- self elevate ----
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$pr = New-Object Security.Principal.WindowsPrincipal($id)
if (-not $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
  $argList = @('-NoProfile','-ExecutionPolicy','Bypass','-File',$PSCommandPath,'-Trigger',$Trigger,'-ConfigFile',$ConfigFile,'-ForceLevel',[string]$ForceLevel,'-LauncherPid',[string]$PID)
  if ($ReportFile) { $argList += @('-ReportFile',$ReportFile) }
  if ($NoEmail) { $argList += '-NoEmail' }
  try {
    $p = Start-Process -FilePath 'powershell.exe' -Verb RunAs -WindowStyle Hidden -ArgumentList $argList -PassThru
    # 只在“提升后的 worker 已退出”或“需要取消”时退出；不能因固定超时而让 worker 孤儿运行。
    $wrapCfg = Get-MonitorConfig -ConfigFile $ConfigFile
    $wrapCancel = Get-RecoveryCancelPath -StateDir ([string]$wrapCfg.StateDir)
    $cancelSeen = $false
    while (-not $p.HasExited) {
      if (Test-Path -LiteralPath $wrapCancel) { $cancelSeen = $true }
      Start-Sleep -Milliseconds 250
    }
    # 取消请求由提升后的 worker 自己收尾并移出租约；包装进程必须等它真正退出，
    # 不能一看到 cancel 就退出让服务误以为恢复已经结束（旧版直接杀包装进程会留下孤儿 worker）。
    if ($cancelSeen -and $p.ExitCode -eq 5) { exit 125 }
    exit $p.ExitCode
  } catch {
    Write-Output ('elevation failed: ' + $_.Exception.Message)
    exit 1
  }
}

. (Join-Path $PSScriptRoot 'MAA监控配置.ps1')
$ConfigFile = Get-MonitorConfigPath -ConfigFile $ConfigFile
$cfg = Get-MonitorConfig -ConfigFile $ConfigFile
$StateDir = $cfg.StateDir
$LogDir = Join-Path $StateDir 'logs'
$ShotDir = Join-Path $StateDir 'screenshots'
foreach ($d in @($StateDir, $LogDir, $ShotDir)) {
  if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}
$LogPath = Join-Path $LogDir 'recover.log'
$script:RecoveryLauncherPid = $LauncherPid
$script:RecoveryCancelled = $false
$script:RecoveryCancelReason = ''
$script:WorkerLeasePath = Join-Path $StateDir 'recovery-worker.json'
$script:WorkerLeaseOwned = $false

function Test-RecoveryCancelled {
  if ($script:RecoveryCancelled) { return $true }
  if (Test-Path -LiteralPath (Get-RecoveryCancelPath -StateDir $StateDir)) {
    $script:RecoveryCancelled = $true; $script:RecoveryCancelReason = 'cancel-signal'; return $true
  }
  if ($script:RecoveryLauncherPid -gt 0 -and -not (Get-Process -Id $script:RecoveryLauncherPid -ErrorAction SilentlyContinue)) {
    $script:RecoveryCancelled = $true; $script:RecoveryCancelReason = 'launcher-exited'; return $true
  }
  return $false
}

function Assert-RecoveryActive {
  if (Test-RecoveryCancelled) { throw ('RECOVERY_CANCELLED:' + $script:RecoveryCancelReason) }
}

function Wait-RecoverySleep([int]$Milliseconds) {
  $until = (Get-Date).AddMilliseconds($Milliseconds)
  while ((Get-Date) -lt $until) {
    Assert-RecoveryActive
    $left = ($until - (Get-Date)).TotalMilliseconds
    if ($left -le 0) { break }
    Start-Sleep -Milliseconds ([int][Math]::Min(200, [Math]::Max(1, $left)))
  }
  Assert-RecoveryActive
}

function Write-RecoveryLease {
  try {
    # 此时间必须与进程真实启动时间一致；不能等脚本加载几秒后才采样，否则会被误判为过期租约。
    $st = (Get-Process -Id $PID -ErrorAction Stop).StartTime.ToUniversalTime().ToString('o')
    $lease = [ordered]@{
      pid = $PID; startedIso = $st; trigger = $Trigger; launcherPid = $script:RecoveryLauncherPid
      elevated = $true; time = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    }
    [System.IO.File]::WriteAllText($script:WorkerLeasePath, ($lease | ConvertTo-Json -Compress), [System.Text.Encoding]::UTF8)
    $script:WorkerLeaseOwned = $true
  } catch {}
}

function Remove-OwnRecoveryLease {
  if (-not $script:WorkerLeaseOwned) { return }
  try {
    if (Test-Path -LiteralPath $script:WorkerLeasePath) {
      $j = Get-Content -LiteralPath $script:WorkerLeasePath -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
      if ([int]$j.pid -eq $PID) { Remove-Item -LiteralPath $script:WorkerLeasePath -Force -ErrorAction SilentlyContinue }
    }
  } catch {}
  $script:WorkerLeaseOwned = $false
}

function Write-RecLog([string]$m) {
  $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m
  try { Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8 } catch {}
  Write-Output $line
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

function Get-GuiLen {
  try {
    $fs = [System.IO.File]::Open($cfg.GuiLog, 'Open', 'Read', 'ReadWrite')
    try { return [long]$fs.Length } finally { $fs.Dispose() }
  } catch { return [long]0 }
}

function Read-NewGuiText([long]$pos) {
  try {
    $fs = [System.IO.File]::Open($cfg.GuiLog, 'Open', 'Read', 'ReadWrite')
    try {
      if ($fs.Length -le $pos) { return '' }
      [void]$fs.Seek($pos, 'Begin')
      $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
      $t = $sr.ReadToEnd(); $sr.Dispose()
      return $t
    } finally { $fs.Dispose() }
  } catch { return '' }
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

function Get-MaaProc {
  $list = @(Get-Process -Name $cfg.MaaProcessName -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 })
  if ($list.Count -gt 0) { return $list[0] }
  return $null
}

function Invoke-Adb {
  param([string[]]$AdbArgs, [int]$TimeoutSec = 15)
  $out = Join-Path $LogDir 'adb-out.txt'
  $err = Join-Path $LogDir 'adb-err.txt'
  Remove-Item -LiteralPath $out, $err -ErrorAction SilentlyContinue
  try {
    $psArgs = @('-s', $cfg.AdbAddress) + $AdbArgs
    $p = Start-Process -FilePath $cfg.AdbPath -ArgumentList $psArgs -WindowStyle Hidden -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while (-not $p.HasExited) {
      if (Test-RecoveryCancelled) {
        try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch {}
        return @{ ok = $false; out = 'CANCELLED'; code = 125 }
      }
      if ((Get-Date) -ge $deadline) {
        try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch {}
        return @{ ok = $false; out = 'TIMEOUT'; code = 124 }
      }
      Start-Sleep -Milliseconds 120
    }
    $o = ''; $e = ''
    try { if (Test-Path -LiteralPath $out) { $o = [System.IO.File]::ReadAllText($out) } } catch {}
    try { if (Test-Path -LiteralPath $err) { $e = [System.IO.File]::ReadAllText($err) } } catch {}
    return @{ ok = ($p.ExitCode -eq 0); out = (($o + ' ' + $e).Trim()); code = $p.ExitCode }
  } catch {
    return @{ ok = $false; out = ('ERR: ' + $_.Exception.Message); code = -1 }
  }
}

function Capture-Game([string]$name) {
  $cap = Join-Path $PSScriptRoot 'mumu_capture.ps1'
  if (-not (Test-Path -LiteralPath $cap)) { return '' }
  $path = Join-Path $ShotDir ('{0}_{1}.png' -f $name, (Get-Date -Format 'yyyyMMdd_HHmmss'))
  try {
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',$cap,'-TitleMatch',$cfg.GameWindowMatch,'-OutFile',$path) -WindowStyle Hidden -PassThru
    $until = (Get-Date).AddSeconds(15)
    while (-not $p.HasExited -and (Get-Date) -lt $until) {
      if (Test-RecoveryCancelled) { try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch {}; return '' }
      Start-Sleep -Milliseconds 120
    }
    if (-not $p.HasExited) { try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch {} }
  } catch {}
  if (Test-Path -LiteralPath $path) { return $path }
  return ''
}

function Test-TitleScreen([string]$imgPath) {
  try {
    Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue
    $bmp = [System.Drawing.Bitmap]::FromFile($imgPath)
    try {
      $w = $bmp.Width; $h = $bmp.Height
      $x0 = [int]($w * 0.45); $x1 = [int]($w * 0.55)
      $y0 = [int]($h * 0.88); $y1 = [int]($h * 0.99)
      $yellow = 0; $tot = 0
      for ($y = $y0; $y -lt $y1; $y += 2) {
        for ($x = $x0; $x -lt $x1; $x += 2) {
          $c = $bmp.GetPixel($x, $y)
          $tot++
          if ($c.R -gt 150 -and $c.G -gt 120 -and $c.B -lt 90) { $yellow++ }
        }
      }
      if ($tot -gt 0 -and ($yellow / $tot) -gt 0.03) { return $true }
      return $false
    } finally { $bmp.Dispose() }
  } catch { return $false }
}

function Invoke-ToolScript {
  param([string]$ScriptPath, [string[]]$ScriptArgs, [int]$TimeoutMs = 20000)
  try {
    # Start-Process 不会替数组元素补引号；逐个按 Windows 命令行规则引用，兼容带空格的安装目录。
    $quote = {
      param([string]$v)
      if ($null -eq $v) { $v = '' }
      if ($v -notmatch '[\s"]' -and $v.Length -gt 0) { return $v }
      $q = [regex]::Replace($v, '(\\*)"', '$1$1\"')
      $q = [regex]::Replace($q, '(\\+)$', '$1$1')
      return '"' + $q + '"'
    }
    $argLine = '-NoProfile -ExecutionPolicy Bypass -File ' + (& $quote $ScriptPath)
    foreach ($av in @($ScriptArgs)) { $argLine += ' ' + (& $quote ([string]$av)) }
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $argLine -WindowStyle Hidden -PassThru
    $deadline = (Get-Date).AddMilliseconds($TimeoutMs)
    while (-not $p.HasExited) {
      if ((Get-Command Test-RecoveryCancelled -ErrorAction SilentlyContinue) -and (Test-RecoveryCancelled)) {
        try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch {}
        return 125
      }
      if ((Get-Date) -ge $deadline) {
        try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch {}
        return 124
      }
      Start-Sleep -Milliseconds 100
    }
    return $p.ExitCode
  } catch { return -1 }
}

function Click-MaaButton {
  $tc = Join-Path $PSScriptRoot 'takeover_click.ps1'
  $rc = Invoke-ToolScript -ScriptPath $tc -ScriptArgs @('-ProcessName', [string]$cfg.MaaProcessName) -TimeoutMs 20000
  Write-RecLog ('clicked MAA button (takeover_click rc=' + $rc + ')')
  return ($rc -eq 0)
}

function Start-MaaApp {
  $proc = Get-MaaProc
  if ($proc) { return $proc }
  Write-RecLog 'MAA process missing, starting MAA'
  try { Start-Process -FilePath $cfg.MaaExe | Out-Null } catch { Write-RecLog ('failed to start MAA: ' + $_.Exception.Message); return $null }
  for ($i = 0; $i -lt 60; $i++) {
    Wait-RecoverySleep 1000
    $proc = Get-MaaProc
    if ($proc) { break }
  }
  if ($proc) { Wait-RecoverySleep 12000 }
  return $proc
}

function Restart-MaaApp {
  Write-RecLog 'restarting MAA process'
  Get-Process -Name $cfg.MaaProcessName -ErrorAction SilentlyContinue | ForEach-Object {
    try { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } catch {}
  }
  Wait-RecoverySleep 3000
  try { Start-Process -FilePath $cfg.MaaExe | Out-Null } catch { Write-RecLog ('failed to start MAA: ' + $_.Exception.Message); return $null }
  $proc = $null
  for ($i = 0; $i -lt 60; $i++) {
    Wait-RecoverySleep 1000
    $proc = Get-MaaProc
    if ($proc) { break }
  }
  if ($proc) { Wait-RecoverySleep 12000 }
  return $proc
}

function Restart-GameApp {
  Write-RecLog 'restarting game app via adb'
  $r1 = Invoke-Adb -AdbArgs @('shell','am','force-stop',$cfg.GamePackage) -TimeoutSec 15
  Write-RecLog ('force-stop ok=' + $r1.ok + ' ' + $r1.out)
  Wait-RecoverySleep 2000
  $r2 = Invoke-Adb -AdbArgs @('shell','monkey','-p',$cfg.GamePackage,'-c','android.intent.category.LAUNCHER','1') -TimeoutSec 15
  Write-RecLog ('launch ok=' + $r2.ok + ' ' + $r2.out)
  Wait-RecoverySleep 25000
  for ($i = 0; $i -lt 4; $i++) {
    $shot = Capture-Game ('boot_' + $i)
    if ($shot -and (Test-TitleScreen $shot)) {
      $tapX = 970; $tapY = 1035
      if ($cfg.StartTapX) { $tapX = [int]$cfg.StartTapX }
      if ($cfg.StartTapY) { $tapY = [int]$cfg.StartTapY }
      $r3 = Invoke-Adb -AdbArgs @('shell','input','tap',[string]$tapX,[string]$tapY) -TimeoutSec 10
      Write-RecLog ('title START tap ok=' + $r3.ok)
      Wait-RecoverySleep 15000
      break
    }
    Wait-RecoverySleep 8000
  }
  Wait-RecoverySleep 15000
}

function Wait-GuiNew([long]$pos, [int]$timeoutSec, [string[]]$patterns) {
  $deadline = (Get-Date).AddSeconds($timeoutSec)
  while ((Get-Date) -lt $deadline) {
    Assert-RecoveryActive
    $t = Read-NewGuiText $pos
    if ($t) {
      foreach ($pat in $patterns) { if ($t -match $pat) { return $true } }
    }
    Wait-RecoverySleep 1000
  }
  return $false
}

function Wait-MaaTaskStarted([long]$pos, [int]$timeoutSec = 45) {
  # BeginRun 就写 Idle:false/正在运行中；真正提交任务后才有“开始任务/Start Task Chain”，
  # 且连接模拟器失败时也会回到 idle。必须看到真实任务日志并复查仍在运行才算恢复成功。
  $deadline = (Get-Date).AddSeconds($timeoutSec)
  $signalled = $false
  while ((Get-Date) -lt $deadline) {
    Assert-RecoveryActive
    $t = Read-NewGuiText $pos
    if ($t -and ($t -match '开始任务[:：]|Start Task Chain[:：]')) { $signalled = $true; break }
    Wait-RecoverySleep 500
  }
  if (-not $signalled) { return $false }
  Wait-RecoverySleep 1800
  return ((Get-MaaGuiState) -eq 'running')
}

function Get-ResumeUiDetail([string]$Path) {
  if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return '无进度文件' }
  try {
    $j = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    return ('stage=' + [string]$j.stage + ' message=' + [string]$j.message + ' ok=' + [string]$j.ok + ' method=' + [string]$j.invokeMethod)
  } catch { return '进度文件无法读取' }
}

# ---------------- main ----------------
$lockPath = Join-Path $StateDir 'recover.lock'
$gotLock = $false
$result = [ordered]@{
  time = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
  trigger = $Trigger
  level = 0
  success = $false
  actions = @()
  stateBefore = ''
  stateAfter = ''
  report = $ReportFile
  shots = @()
  gameNotes = @()
  lockedSquad = $false
  unlockedSquads = @()
  lockedSquads = @()
  error = ''
  mode = ''
}

Write-RecoveryLease
try {
  Assert-RecoveryActive
  try {
    $fs = [System.IO.File]::Open($lockPath, 'CreateNew', 'Write', 'None')
    try { $sw = New-Object System.IO.StreamWriter($fs); $sw.Write((Get-Date).ToString('o') + ' pid=' + $PID); $sw.Close() } finally { $fs.Dispose() }
    $gotLock = $true
  } catch {
    $age = 999
    try { $age = ((Get-Date) - (Get-Item -LiteralPath $lockPath).LastWriteTime).TotalMinutes } catch {}
    if ($age -lt 15) {
      Write-RecLog ('recover.lock busy (age {0:N1} min), another recovery running; skip' -f $age)
      $result.error = 'lock-busy'
      exit 3
    }
    Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue
    try {
      $fs = [System.IO.File]::Open($lockPath, 'CreateNew', 'Write', 'None')
      try { $sw = New-Object System.IO.StreamWriter($fs); $sw.Write((Get-Date).ToString('o') + ' pid=' + $PID); $sw.Close() } finally { $fs.Dispose() }
      $gotLock = $true
    } catch { Write-RecLog 'failed to acquire recover lock'; exit 3 }
  }

  if (Test-Path -LiteralPath (Join-Path $StateDir 'paused.flag')) {
    Write-RecLog 'auto recovery paused by paused.flag; skip'
    $result.error = 'paused'
    exit 4
  }

  # escalation level
  $histPath = Join-Path $StateDir 'recovery-history.json'
  $hist = @()
  if (Test-Path -LiteralPath $histPath) {
    try { $hist = @(ConvertTo-RecoveryHistoryArray -InputObject (Get-Content -LiteralPath $histPath -Raw -Encoding UTF8 | ConvertFrom-Json)) } catch { $hist = @() }
  }
  $now = Get-Date
  $recentFail = 0
  foreach ($h in $hist) {
    if (-not $h.time) { continue }
    try { $ht = [datetime]::Parse([string]$h.time) } catch { continue }
    if ($ht -gt $now.AddMinutes(-30) -and -not $h.success) { $recentFail++ }
  }
  $lastSuccess = $null
  foreach ($h in $hist) {
    if ($h.success -and $h.time) {
      try { $ht = [datetime]::Parse([string]$h.time); if (-not $lastSuccess -or $ht -gt $lastSuccess) { $lastSuccess = $ht } } catch {}
    }
  }
  $level = 1
  if ($lastSuccess -and ($now - $lastSuccess).TotalMinutes -lt 20) { $level = 1 }
  else { $level = [Math]::Min(3, 1 + $recentFail) }
  if ($ForceLevel -gt 0) { $level = [Math]::Min(3, $ForceLevel) }
  if ($Trigger -eq 'maa-hung') { $level = [Math]::Max($level, 3) }
  $result.level = $level

  # ---- 确保模拟器在运行（若缺失则启动；MuMu 按默认设备启动）----
  $emuStarted = $false
  try {
    Assert-RecoveryActive
    . (Join-Path $PSScriptRoot 'MAA游戏助手.ps1')
    $script:GameConfigStateDir = [string]$StateDir
    $emu = Ensure-GameEmulator -Cfg $cfg -Ask
    Assert-RecoveryActive
    if ($emu -and $emu.Ok) {
      if ($emu.Started) { $emuStarted = $true; Write-RecLog ('emulator started index=' + $emu.DeviceIndex + ' name=' + $emu.DeviceName) }
      else { Write-RecLog ('emulator already running index=' + $emu.DeviceIndex) }
    } else { Write-RecLog ('emulator ensure failed: ' + $(if ($emu) { $emu.Error } else { 'unknown' })) }
  } catch {
    if ($_.Exception.Message -like 'RECOVERY_CANCELLED*') { throw }
    Write-RecLog ('emulator ensure error: ' + $_.Exception.Message)
  }

  # ---- 只读检测：自动肉鸽是否因开局分队未解锁而失败（不修改 MAA 配置）----
  $lockedSquadFailure = $false
  try {
    $maaRlTask0 = $null
    try {
      $maaJ0 = Read-MaaGuiConfig -Path (Get-MaaGuiConfigPath $cfg)
      if ($maaJ0) { $maaTq0 = Get-ActiveMaaQueue $maaJ0; $maaRlTask0 = Get-ActiveRoguelikeTask $maaTq0 }
    } catch {}
    $maaSquadName0 = ''
    if ($maaRlTask0) { $maaSquadName0 = [string]$maaRlTask0.Squad }
    $latestShot0 = Get-LatestMaaRoguelikeShotInfo -Cfg $cfg -MaxAgeMinutes 20
    $shotInfo0 = $null
    if ($latestShot0 -and $latestShot0.Info) { $shotInfo0 = $latestShot0.Info }
    $gOpts0 = $null
    $gep0 = Find-GameAdb -Cfg $cfg
    if ($gep0) { $gOpts0 = @{ Cfg = $cfg; Adb = $gep0.Adb; Addr = $gep0.Addr } }
    $curState0 = $null
    $curInfo0 = $null
    if ($gOpts0) {
      $curState0 = Get-GameScreenState -Opts $gOpts0 -Tag 'squadcheck'
      if ($curState0 -and $curState0.Ok) { $curInfo0 = Get-GameSquadInfoFromLines -Lines $curState0.Lines -W $curState0.W -H $curState0.H }
    }
    $squadScreen0 = $false
    if ($shotInfo0 -and $shotInfo0.IsSquadScreen) { $squadScreen0 = $true }
    if ($curInfo0 -and $curInfo0.IsSquadScreen) { $squadScreen0 = $true }
    $lockedNames0 = @()
    if ($shotInfo0) { $lockedNames0 += @($shotInfo0.Locked) }
    if ($curInfo0) { $lockedNames0 += @($curInfo0.Locked) }
    $lockedNames0 = @($lockedNames0 | Where-Object { $_ } | Select-Object -Unique)
    $lockedHit0 = $false
    if ($squadScreen0 -and $maaSquadName0 -and ($lockedNames0 -contains $maaSquadName0)) { $lockedHit0 = $true }
    if ($lockedHit0) {
      $lockedSquadFailure = $true
      $scanRes0 = $null
      if ($gOpts0 -and $curInfo0 -and $curInfo0.IsSquadScreen) {
        try { $scanRes0 = Invoke-GameSquadUnlockScan -Opts $gOpts0 -MaxPages 4 } catch { Write-RecLog ('squad scan error: ' + $_.Exception.Message) }
      }
      $unlocked0 = @()
      $locked0 = @()
      if ($scanRes0 -and $scanRes0.Ok) { $unlocked0 = @($scanRes0.Unlocked); $locked0 = @($scanRes0.Locked) }
      if ($unlocked0.Count -eq 0) { if ($shotInfo0) { $unlocked0 = @($shotInfo0.Unlocked) }; if ($curInfo0) { $unlocked0 += @($curInfo0.Unlocked) } }
      if ($locked0.Count -eq 0) { if ($shotInfo0) { $locked0 = @($shotInfo0.Locked) }; if ($curInfo0) { $locked0 += @($curInfo0.Locked) } }
      $unlocked0 = @($unlocked0 | Where-Object { $_ } | Select-Object -Unique)
      $locked0 = @($locked0 | Where-Object { $_ } | Select-Object -Unique)
      $notes0 = New-Object System.Collections.ArrayList
      [void]$notes0.Add('检测到 MAA 自动肉鸽启动失败原因：开局分队未解锁（MAA配置的开局分队=' + $maaSquadName0 + '）')
      foreach ($l0 in (Get-MaaRoguelikeConfigReport -Cfg $cfg)) { [void]$notes0.Add([string]$l0) }
      $result.gameNotes = @($notes0)
      $result.lockedSquad = $true
      $result.unlockedSquads = @($unlocked0)
      $result.lockedSquads = @($locked0)
      Write-RecLog ('locked-squad failure detected: maa=' + $maaSquadName0 + ' unlocked=' + ($unlocked0 -join ',') + ' locked=' + ($locked0 -join ','))
      try { if ($latestShot0 -and $latestShot0.Path) { $result.shots += $latestShot0.Path } } catch {}
      try { if ($scanRes0 -and $scanRes0.Images) { foreach ($im0 in $scanRes0.Images) { if ($im0) { $result.shots += $im0 } } } } catch {}
      try { Stop-GameMaa -Cfg $cfg } catch { Write-RecLog ('stop MAA failed: ' + $_.Exception.Message) }
      try { [System.IO.File]::WriteAllText((Join-Path $StateDir 'paused.flag'), ('locked-squad ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')), [System.Text.Encoding]::UTF8) } catch {}
      $result.actions = @('detect-locked-squad','stop-MAA','pause-auto-recover')
      throw 'LOCKED_SQUAD_DETECTED'
    }
  } catch {
    if ($_.Exception.Message -like 'RECOVERY_CANCELLED*') { throw }
    if ($_.Exception.Message -eq 'LOCKED_SQUAD_DETECTED') { throw }
    Write-RecLog ('locked squad check error: ' + $_.Exception.Message)
  }

  $maaProc = Get-MaaProc
  $stateBefore = Get-MaaGuiState
  $result.stateBefore = $stateBefore
  Write-RecLog ('trigger=' + $Trigger + ' level=' + $level + ' maa=' + ($(if ($maaProc) { 'pid ' + $maaProc.Id } else { 'missing' })) + ' state=' + $stateBefore)

  $shotPre = Capture-Game 'recover_pre'
  if ($shotPre) { $result.shots += $shotPre }

  $actions = New-Object System.Collections.ArrayList
  if ($emuStarted) { [void]$actions.Add('start-emulator') }

  # ---- 自动肉鸽出错或 MAA 空闲：原地“单次运行”自动肉鸽，绝不先退出当前探索 ----
  # MAA 的“开始唤醒”需要主菜单；自动肉鸽的内置“单次运行”只临时启用所选任务，不落盘改勾选。
  # maa-event 必须由本次触发的错误任务名匹配；maa-idle/manual 仅在 MAA 已空闲且唯一启用一个自动肉鸽时使用。
  $resumePlan = $null
  $reportText = ''
  $implicitResumeTrigger = @('maa-idle', 'manual', 'recover') -contains $Trigger
  $wantResumeCheck = (($Trigger -eq 'maa-event') -and $ReportFile -and (Test-Path -LiteralPath $ReportFile)) -or ($implicitResumeTrigger -and $stateBefore -eq 'idle')
  if ($wantResumeCheck) {
    try {
      if (-not (Get-Command Get-MaaRoguelikeResumePlan -ErrorAction SilentlyContinue)) { . (Join-Path $PSScriptRoot 'MAA游戏助手.ps1') }
      $maaCfgForResume = Read-MaaGuiConfig (Get-MaaGuiConfigPath $cfg)
      if ($Trigger -eq 'maa-event') {
        $reportText = [System.IO.File]::ReadAllText($ReportFile, [System.Text.Encoding]::UTF8)
        $resumePlan = Get-MaaRoguelikeResumePlan -MaaConfig $maaCfgForResume -ReportText $reportText
      } else {
        $resumePlan = Get-MaaRoguelikeResumePlan -MaaConfig $maaCfgForResume -AllowWithoutError
      }
      if (-not $resumePlan.Ok) {
        Write-RecLog ('in-place roguelike resume not selected: ' + $resumePlan.Reason + ' errorNames=' + ($resumePlan.ErrorNames -join ','))
      }
    } catch {
      if ($_.Exception.Message -like 'RECOVERY_CANCELLED*') { throw }
      Write-RecLog ('in-place roguelike resume check error: ' + $_.Exception.Message)
    }
  }
  Assert-RecoveryActive

  if ($resumePlan -and $resumePlan.Ok) {
    $result.mode = 'roguelike-in-place'
    Write-RecLog ('in-place roguelike resume selected: index=' + $resumePlan.Index + ' count=' + $resumePlan.TaskCount + ' name=' + $resumePlan.Name + ' reason=' + $resumePlan.Reason)
    # maa-event 可能比 Idle: true 的日志早十几毫秒；右键“单次运行”只在 MAA idle 时可用。
    $waitIdleUntil = (Get-Date).AddSeconds(20)
    while ((Get-MaaGuiState) -eq 'running' -and (Get-Date) -lt $waitIdleUntil) { Wait-RecoverySleep 500 }
    Assert-RecoveryActive
    $maaProc = Get-MaaProc
    if (-not $maaProc) {
      $result.error = 'maa-missing'
      [void]$actions.Add('in-place-resume-failed')
    } elseif ((Get-MaaGuiState) -ne 'idle') {
      $result.error = 'maa-not-idle'
      [void]$actions.Add('in-place-resume-failed')
    } else {
      $pos = Get-GuiLen
      $resumeOut = Join-Path $LogDir 'roguelike-resume.json'
      Remove-Item -LiteralPath $resumeOut -Force -ErrorAction SilentlyContinue
      [void]$actions.Add('resume-roguelike-in-place')
      $resumeArgs = @('-ProcessName', [string]$cfg.MaaProcessName, '-TaskIndex', [string]$resumePlan.Index, '-ExpectedTaskCount', [string]$resumePlan.TaskCount, '-OutFile', $resumeOut)
      $rc = Invoke-ToolScript -ScriptPath (Join-Path $PSScriptRoot 'takeover_resume_roguelike.ps1') -ScriptArgs $resumeArgs -TimeoutMs 45000
      Assert-RecoveryActive
      Write-RecLog ('roguelike single-run ui rc=' + $rc + ' taskIndex=' + $resumePlan.Index + ' ' + (Get-ResumeUiDetail $resumeOut))
      if ($rc -eq 0) {
        $started = Wait-MaaTaskStarted -Pos $pos -TimeoutSec 45
        if ($started) {
          $result.success = $true
          [void]$actions.Add('roguelike-single-run-started')
        } else {
          Write-RecLog ('in-place resume: task start not confirmed; ' + (Get-ResumeUiDetail $resumeOut))
          $result.error = 'roguelike-resume-start-timeout'
          [void]$actions.Add('in-place-resume-failed')
        }
      } else {
        Write-RecLog ('in-place resume: UI automation failed rc=' + $rc + ' detail=' + $resumeOut)
        if ($rc -eq 124) { $result.error = 'roguelike-resume-ui-timeout' } else { $result.error = 'roguelike-resume-ui-failed' }
        [void]$actions.Add('in-place-resume-failed')
      }
    }
    if (-not $result.success) {
      # 失败时保持 MAA 和当前探索原样，暂停自动恢复，避免 120 秒后的 maa-idle 升级成退出/重开。
      try {
        [System.IO.File]::WriteAllText((Join-Path $StateDir 'paused.flag'), ('in-place roguelike resume failed at ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')), [System.Text.Encoding]::ASCII)
        [void]$actions.Add('pause-auto-recovery')
        Write-RecLog 'in-place roguelike resume failed; kept current run and set paused.flag'
      } catch { Write-RecLog ('failed to set paused.flag after resume failure: ' + $_.Exception.Message) }
    }
  } else {
    $allowRestartGame = $true
    if ($cfg.PSObject.Properties.Name -contains 'AutoRestartGame' -and $null -ne $cfg.AutoRestartGame) { $allowRestartGame = [bool]$cfg.AutoRestartGame }
    $allowRestartMaa = $true
    if ($cfg.PSObject.Properties.Name -contains 'AutoRestartMaa' -and $null -ne $cfg.AutoRestartMaa) { $allowRestartMaa = [bool]$cfg.AutoRestartMaa }

    if ($level -ge 2 -and $allowRestartGame) {
      Assert-RecoveryActive
      [void]$actions.Add('restart-game')
      Restart-GameApp
      Assert-RecoveryActive
    }

    # ---- 普通唤醒路径：只处理明确识别为无害的界面，不把肉鸽地图/未知界面当作菜单来 ESC ----
    $gameNotes = New-Object System.Collections.ArrayList
    $menuConfirmed = $false
    $menuBlocked = ''
    try {
      if (-not (Get-Command Invoke-GameToMainMenu -ErrorAction SilentlyContinue)) { . (Join-Path $PSScriptRoot 'MAA游戏助手.ps1') }
      $script:GameConfigStateDir = [string]$StateDir
      $gOpts = $null
      for ($gi = 0; $gi -lt 12; $gi++) {
        Assert-RecoveryActive
        $gep = Find-GameAdb -Cfg $cfg
        if ($gep) { $gOpts = @{ Cfg = $cfg; Adb = $gep.Adb; Addr = $gep.Addr }; break }
        Wait-RecoverySleep 5000
      }
      foreach ($l in (Get-MaaRoguelikeConfigReport -Cfg $cfg)) { [void]$gameNotes.Add([string]$l) }
      if ($gOpts) {
        Write-RecLog ('game-side: adb ' + $gOpts.Adb + ' ' + $gOpts.Addr)
        $gdl = (Get-Date).AddSeconds(60)
        while ((Get-Date) -lt $gdl) {
          Assert-RecoveryActive
          $nav = Invoke-GameToMainMenu -Opts $gOpts -MaxSteps 4 -StopOnUnknown
          Assert-RecoveryActive
          if ($nav.Ok) { $menuConfirmed = $true; break }
          if ($nav.State -eq 'title') {
            $tsc = Get-GameScreenState -Opts $gOpts -Tag 'title'
            $tx = [int]($tsc.W * 0.505); $ty = [int]($tsc.H * 0.958)
            if ($cfg.StartTapX) { $tx = [int]$cfg.StartTapX }
            if ($cfg.StartTapY) { $ty = [int]$cfg.StartTapY }
            [void](Invoke-GameTap -Opts $gOpts -X $tx -Y $ty)
            Wait-RecoverySleep 12000
            continue
          }
          if ($nav.State -eq 'loading') { Wait-RecoverySleep 3000; continue }
          $menuBlocked = [string]$nav.State
          Write-RecLog ('game-side: stopped without ESC/BACK; state=' + $menuBlocked)
          break
        }
        if ($menuConfirmed) { [void]$actions.Add('main-menu-ok') }
        else {
          if (-not $menuBlocked) { $menuBlocked = 'timeout' }
          [void]$actions.Add('main-menu-not-confirmed')
          [void]$gameNotes.Add('游戏主菜单未确认（state=' + $menuBlocked + '），已中止启动，未发送盲退按键或点击 Link Start')
        }
        Write-RecLog ('game-side: main menu confirmed=' + $menuConfirmed + ' state=' + $menuBlocked)
      } else {
        $menuBlocked = 'adb-unavailable'
        Write-RecLog 'game-side: adb endpoint unavailable; abort without navigation or Link Start'
        [void]$gameNotes.Add('adb 不可用，无法确认主菜单，已中止启动且未点击 Link Start')
      }
    } catch {
      if ($_.Exception.Message -like 'RECOVERY_CANCELLED*') { throw }
      Write-RecLog ('game-side takeover error: ' + $_.Exception.Message)
      $menuBlocked = 'exception'
    }
    $result.gameNotes = @($gameNotes)

    if (-not $menuConfirmed) {
      $result.error = 'main-menu-not-confirmed'
      [void]$actions.Add('abort-link-start')
      try {
        [System.IO.File]::WriteAllText((Join-Path $StateDir 'paused.flag'), ('main menu not confirmed at ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' state=' + $menuBlocked), [System.Text.Encoding]::UTF8)
        [void]$actions.Add('pause-auto-recovery')
      } catch {}
      Write-RecLog 'main menu not confirmed; aborted before Link Start and paused automatic recovery'
    } else {
      Assert-RecoveryActive
      if ($level -ge 3 -and $allowRestartMaa) {
        [void]$actions.Add('restart-MAA')
        $maaProc = Restart-MaaApp
      } elseif (-not (Get-MaaProc)) {
        [void]$actions.Add('start-MAA')
        $maaProc = Start-MaaApp
      } else {
        $maaProc = Get-MaaProc
      }
      Assert-RecoveryActive

      # ensure MAA idle before clicking Start
      $state = Get-MaaGuiState
      if ($state -eq 'running') {
        [void]$actions.Add('stop-running-task')
        [void](Click-MaaButton)
        Assert-RecoveryActive
        $idle = $false
        $dl = (Get-Date).AddSeconds(70)
        while ((Get-Date) -lt $dl) {
          Wait-RecoverySleep 2000
          if ((Get-MaaGuiState) -eq 'idle') { $idle = $true; break }
        }
        if (-not $idle) {
          if ($allowRestartMaa) {
            Write-RecLog 'MAA still running after stop click; restarting MAA'
            [void]$actions.Add('stop-failed-restart-MAA')
            $maaProc = Restart-MaaApp
          } else {
            Write-RecLog 'MAA still running after stop click; AutoRestartMaa disabled, skip restart'
          }
        }
      }

      $maaProc = Get-MaaProc
      if (-not $maaProc) {
        Write-RecLog 'MAA still missing before start click'
        $result.error = 'maa-missing'
      } else {
        $pos = Get-GuiLen
        [void]$actions.Add('click-link-start')
        $clicked = Click-MaaButton
        Assert-RecoveryActive
        if (-not $clicked) {
          $result.error = 'maa-click-failed'
          Write-RecLog 'MAA button click failed; task start not attempted'
        } else {
          $started = Wait-MaaTaskStarted -Pos $pos -TimeoutSec 45
          if ($started) {
            $result.success = $true
            [void]$actions.Add('task-started')
          } else {
            Write-RecLog 'no real task start confirmed after click (BeginRun alone or a disconnected attempt is not success)'
            $result.error = 'maa-start-not-confirmed'
          }
        }
      }
    }
  }

  if (-not $result.success) {
    if ($actions -notcontains 'pause-auto-recovery') {
      try {
        [System.IO.File]::WriteAllText((Join-Path $StateDir 'paused.flag'), ('recovery failed: ' + [string]$result.error + ' at ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')), [System.Text.Encoding]::UTF8)
        [void]$actions.Add('pause-auto-recovery')
      } catch {}
    }
  }
  Assert-RecoveryActive
  Wait-RecoverySleep 6000
  $result.stateAfter = Get-MaaGuiState
  $shotPost = Capture-Game 'recover_post'
  if ($shotPost) { $result.shots += $shotPost }
  $result.actions = @($actions)
  Write-RecLog ('result success=' + $result.success + ' stateBefore=' + $stateBefore + ' stateAfter=' + $result.stateAfter + ' actions=' + ($actions -join ','))
}
catch {
  $catchMsg = $_.Exception.Message
  if ($catchMsg -like 'RECOVERY_CANCELLED*') {
    $result.success = $false
    $result.error = 'cancelled'
    if ($actions) { $result.actions = @($actions) }
    if (@($result.actions) -notcontains 'cancelled') { $result.actions = @($result.actions) + 'cancelled' }
    try { $result.stateAfter = Get-MaaGuiState } catch {}
    Write-RecLog ('cancelled: ' + $catchMsg + '; skipped post-capture and report mail')
  } elseif ($catchMsg -eq 'LOCKED_SQUAD_DETECTED') {
    $result.error = 'locked-squad'
    Write-RecLog 'locked-squad failure: MAA stopped; manual squad update required'
  } else {
    $result.error = $catchMsg
    Write-RecLog ('ERROR: ' + $catchMsg)
  }
}
finally {
  try {
    $result | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $StateDir 'last-recover.json') -Encoding UTF8
  } catch {}
  try {
    $histPath = Join-Path $StateDir 'recovery-history.json'
    $hist2 = @()
    if (Test-Path -LiteralPath $histPath) { try { $hist2 = @(ConvertTo-RecoveryHistoryArray -InputObject (Get-Content -LiteralPath $histPath -Raw -Encoding UTF8 | ConvertFrom-Json)) } catch { $hist2 = @() } }
    $entry = [ordered]@{ time = $result.time; trigger = $result.trigger; level = $result.level; success = [bool]$result.success; error = $result.error; mode = [string]$result.mode }
    $hist2 = @($hist2) + $entry
    if ($hist2.Count -gt 100) { $hist2 = @($hist2 | Select-Object -Last 100) }
    try { [System.IO.File]::WriteAllText($histPath, (ConvertTo-Json -InputObject @($hist2) -Depth 5), (New-Object System.Text.UTF8Encoding($true))) } catch {}
  } catch {}

  if (-not $NoEmail -and [string]$result.error -ne 'cancelled') {
    try {
      $stateTxt = 'state before: ' + $result.stateBefore + "`r`nstate after: " + $result.stateAfter + "`r`n"
      $body = New-Object System.Text.StringBuilder
      [void]$body.AppendLine('MAA 自动接管报告')
      if ($result.lockedSquad) {
        $unlockedTxt = if (@($result.unlockedSquads).Count -gt 0) { @($result.unlockedSquads) -join '、' } else { '（未能识别）' }
        [void]$body.AppendLine('您目前已解锁的分队为：' + $unlockedTxt)
        if (@($result.lockedSquads).Count -gt 0) { [void]$body.AppendLine('未解锁的分队：' + (@($result.lockedSquads) -join '、')) }
        [void]$body.AppendLine('请手动更新 MAA 自动肉鸽任务的开局分队（本程序不会修改您的 MAA 配置）。')
        [void]$body.AppendLine('MAA 已停止，自动接管已暂停（paused.flag）。')
      }
      [void]$body.AppendLine('时间: ' + $result.time)
      [void]$body.AppendLine('触发: ' + $result.trigger)
      [void]$body.AppendLine('接管等级: ' + $result.level + ' (1=点Link Start 2=重启游戏+点Link Start 3=重启游戏+MAA+点Link Start)')
      if ([string]$result.mode -eq 'roguelike-in-place') { [void]$body.AppendLine('恢复方式: 原地单次运行自动肉鸽（不退出当前探索，不使用开始唤醒）') }
      [void]$body.AppendLine('结果: ' + $(if ($result.success) { '成功' } else { '失败' }))
      [void]$body.AppendLine('动作: ' + ($result.actions -join ', '))
      foreach ($gn in @($result.gameNotes)) { if ($gn) { [void]$body.AppendLine([string]$gn) } }
      [void]$body.AppendLine($stateTxt)
      if ($result.error) { [void]$body.AppendLine('错误: ' + $result.error) }
      foreach ($s in $result.shots) { [void]$body.AppendLine('截图: ' + $s) }
      if ($ReportFile -and (Test-Path -LiteralPath $ReportFile)) {
        [void]$body.AppendLine('')
        [void]$body.AppendLine('=== 原始报告 ===')
        try { [void]$body.AppendLine((Get-Content -LiteralPath $ReportFile -Raw -Encoding UTF8)) } catch {}
      }
      [void]$body.AppendLine('')
      [void]$body.AppendLine('=== gui.log 最近 25 行 ===')
      $tail = Get-ShareTail $cfg.GuiLog 16384
      $lines = @($tail -split "`r?`n")
      $lines | Select-Object -Last 25 | ForEach-Object { [void]$body.AppendLine($_) }

      $subjFile = Join-Path $StateDir 'recover_mail_subject.txt'
      $bodyFile = Join-Path $StateDir 'recover_mail_body.txt'
      $subj = if ($result.lockedSquad) { 'MAA自动肉鸽启动失败：开局分队未解锁，已停止MAA' } else { 'MAA自动接管报告 [{0}] L{1} {2}' -f $result.trigger, $result.level, $(if ($result.success) { '成功' } else { '失败' }) }
      [System.IO.File]::WriteAllText($subjFile, $subj, [System.Text.Encoding]::UTF8)
      [System.IO.File]::WriteAllText($bodyFile, $body.ToString(), [System.Text.Encoding]::UTF8)
      $attach = @()
      if ($ReportFile -and (Test-Path -LiteralPath $ReportFile)) { $attach += $ReportFile }
      foreach ($s in $result.shots) { if ($s -and (Test-Path -LiteralPath $s)) { $attach += $s } }
      $notify = Join-Path $PSScriptRoot 'send_alert_mail.ps1'
      if (Test-Path -LiteralPath $notify) {
        & $notify -SubjectFile $subjFile -BodyFile $bodyFile -Attach $attach | Out-Host
      }
    } catch { Write-RecLog ('email failed: ' + $_.Exception.Message) }
  }

  if ($gotLock) { Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue }
  Remove-OwnRecoveryLease
}

if ($result.success) { exit 0 } elseif ($result.error -eq 'cancelled') { exit 5 } elseif ($result.error -eq 'paused') { exit 4 } elseif ($result.error -eq 'lock-busy') { exit 3 } else { exit 1 }
