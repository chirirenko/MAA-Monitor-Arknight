param(
  [string]$Trigger = 'manual',
  [string]$ReportFile = '',
  [int]$ForceLevel = 0,
  [string]$ConfigFile = '',
  [switch]$NoEmail
)
$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot 'MAA监控配置.ps1')
$ConfigFile = Get-MonitorConfigPath -ConfigFile $ConfigFile

# ---- self elevate ----
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$pr = New-Object Security.Principal.WindowsPrincipal($id)
if (-not $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
  $argList = @('-NoProfile','-ExecutionPolicy','Bypass','-File',$PSCommandPath,'-Trigger',$Trigger,'-ConfigFile',$ConfigFile,'-ForceLevel',[string]$ForceLevel)
  if ($ReportFile) { $argList += @('-ReportFile',$ReportFile) }
  if ($NoEmail) { $argList += '-NoEmail' }
  try {
    $p = Start-Process -FilePath 'powershell.exe' -Verb RunAs -WindowStyle Hidden -ArgumentList $argList -PassThru
    [void]$p.WaitForExit(600000)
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
    if (-not $p.WaitForExit($TimeoutSec * 1000)) {
      try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch {}
      return @{ ok = $false; out = 'TIMEOUT'; code = 124 }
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
    [void]$p.WaitForExit(15000)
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
    if ($p.WaitForExit($TimeoutMs)) { return $p.ExitCode }
    try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch {}
    return 124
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
    Start-Sleep -Seconds 1
    $proc = Get-MaaProc
    if ($proc) { break }
  }
  if ($proc) { Start-Sleep -Seconds 12 }
  return $proc
}

function Restart-MaaApp {
  Write-RecLog 'restarting MAA process'
  Get-Process -Name $cfg.MaaProcessName -ErrorAction SilentlyContinue | ForEach-Object {
    try { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } catch {}
  }
  Start-Sleep -Seconds 3
  try { Start-Process -FilePath $cfg.MaaExe | Out-Null } catch { Write-RecLog ('failed to start MAA: ' + $_.Exception.Message); return $null }
  $proc = $null
  for ($i = 0; $i -lt 60; $i++) {
    Start-Sleep -Seconds 1
    $proc = Get-MaaProc
    if ($proc) { break }
  }
  if ($proc) { Start-Sleep -Seconds 12 }
  return $proc
}

function Restart-GameApp {
  Write-RecLog 'restarting game app via adb'
  $r1 = Invoke-Adb -AdbArgs @('shell','am','force-stop',$cfg.GamePackage) -TimeoutSec 15
  Write-RecLog ('force-stop ok=' + $r1.ok + ' ' + $r1.out)
  Start-Sleep -Seconds 2
  $r2 = Invoke-Adb -AdbArgs @('shell','monkey','-p',$cfg.GamePackage,'-c','android.intent.category.LAUNCHER','1') -TimeoutSec 15
  Write-RecLog ('launch ok=' + $r2.ok + ' ' + $r2.out)
  Start-Sleep -Seconds 25
  for ($i = 0; $i -lt 4; $i++) {
    $shot = Capture-Game ('boot_' + $i)
    if ($shot -and (Test-TitleScreen $shot)) {
      $tapX = 970; $tapY = 1035
      if ($cfg.StartTapX) { $tapX = [int]$cfg.StartTapX }
      if ($cfg.StartTapY) { $tapY = [int]$cfg.StartTapY }
      $r3 = Invoke-Adb -AdbArgs @('shell','input','tap',[string]$tapX,[string]$tapY) -TimeoutSec 10
      Write-RecLog ('title START tap ok=' + $r3.ok)
      Start-Sleep -Seconds 15
      break
    }
    Start-Sleep -Seconds 8
  }
  Start-Sleep -Seconds 15
}

function Wait-GuiNew([long]$pos, [int]$timeoutSec, [string[]]$patterns) {
  $deadline = (Get-Date).AddSeconds($timeoutSec)
  while ((Get-Date) -lt $deadline) {
    $t = Read-NewGuiText $pos
    if ($t) {
      foreach ($pat in $patterns) { if ($t -match $pat) { return $true } }
    }
    Start-Sleep -Seconds 2
  }
  return $false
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

try {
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
    try { $hist = @(Get-Content -LiteralPath $histPath -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { $hist = @() }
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
    . (Join-Path $PSScriptRoot 'MAA游戏助手.ps1')
    $script:GameConfigStateDir = [string]$StateDir
    $emu = Ensure-GameEmulator -Cfg $cfg -Ask
    if ($emu -and $emu.Ok) {
      if ($emu.Started) { $emuStarted = $true; Write-RecLog ('emulator started index=' + $emu.DeviceIndex + ' name=' + $emu.DeviceName) }
      else { Write-RecLog ('emulator already running index=' + $emu.DeviceIndex) }
    } else { Write-RecLog ('emulator ensure failed: ' + $(if ($emu) { $emu.Error } else { 'unknown' })) }
  } catch { Write-RecLog ('emulator ensure error: ' + $_.Exception.Message) }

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

  # ---- 自动肉鸽出错：优先在原地“单次运行”自动肉鸽，绝不先退出当前探索 ----
  # MAA 的“开始唤醒”需要主菜单，但自动肉鸽的 OneShot/RunTaskOnce 支持从当前运行中的界面继续。
  # 仅当本次事件确实是“自动肉鸽”任务报错、MAA 仍在运行且该任务已启用时才走这条路径。
  $resumePlan = $null
  if ($Trigger -eq 'maa-event' -and $ReportFile -and (Test-Path -LiteralPath $ReportFile)) {
    try {
      . (Join-Path $PSScriptRoot 'MAA游戏助手.ps1')
      $reportText = [System.IO.File]::ReadAllText($ReportFile, [System.Text.Encoding]::UTF8)
      $maaCfgForResume = Read-MaaGuiConfig (Get-MaaGuiConfigPath $cfg)
      $resumePlan = Get-MaaRoguelikeResumePlan -MaaConfig $maaCfgForResume -ReportText $reportText
      if (-not $resumePlan.Ok) {
        Write-RecLog ('in-place roguelike resume not selected: ' + $resumePlan.Reason + ' errorNames=' + ($resumePlan.ErrorNames -join ','))
      }
    } catch {
      Write-RecLog ('in-place roguelike resume check error: ' + $_.Exception.Message)
    }
  }

  if ($resumePlan -and $resumePlan.Ok) {
    $result.mode = 'roguelike-in-place'
    Write-RecLog ('in-place roguelike resume selected: index=' + $resumePlan.Index + ' count=' + $resumePlan.TaskCount + ' name=' + $resumePlan.Name)
    # maa-event 可能比 Idle: true 的日志早十几毫秒；右键“单次运行”只在 MAA idle 时可用。
    $waitIdleUntil = (Get-Date).AddSeconds(20)
    while ((Get-MaaGuiState) -eq 'running' -and (Get-Date) -lt $waitIdleUntil) { Start-Sleep -Milliseconds 500 }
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
      [void]$actions.Add('resume-roguelike-in-place')
      $resumeArgs = @('-ProcessName', [string]$cfg.MaaProcessName, '-TaskIndex', [string]$resumePlan.Index, '-ExpectedTaskCount', [string]$resumePlan.TaskCount, '-OutFile', $resumeOut)
      $rc = Invoke-ToolScript -ScriptPath (Join-Path $PSScriptRoot 'takeover_resume_roguelike.ps1') -ScriptArgs $resumeArgs -TimeoutMs 30000
      Write-RecLog ('roguelike single-run ui rc=' + $rc + ' taskIndex=' + $resumePlan.Index)
      if ($rc -eq 0) {
        $started = Wait-GuiNew $pos 45 @('开始任务[:：]', 'Start Task Chain', 'Idle: true to false', '正在运行中')
        if ($started) {
          $result.success = $true
          [void]$actions.Add('roguelike-single-run-started')
        } else {
          Write-RecLog 'in-place resume: single-run invoked but no start activity detected'
          $result.error = 'roguelike-resume-start-timeout'
          [void]$actions.Add('in-place-resume-failed')
        }
      } else {
        Write-RecLog ('in-place resume: UI automation failed rc=' + $rc + ' detail=' + $resumeOut)
        $result.error = 'roguelike-resume-ui-failed'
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
    [void]$actions.Add('restart-game')
    Restart-GameApp
  }

  # ---- 游戏侧接管：在启动/操作 MAA 之前，确保回到主菜单（只读报告 MAA 配置，不修改） ----
  $gameNotes = New-Object System.Collections.ArrayList
  try {
    . (Join-Path $PSScriptRoot 'MAA游戏助手.ps1')
    $script:GameConfigStateDir = [string]$StateDir
    $gOpts = $null
    for ($gi = 0; $gi -lt 12; $gi++) {
      $gep = Find-GameAdb -Cfg $cfg
      if ($gep) { $gOpts = @{ Cfg = $cfg; Adb = $gep.Adb; Addr = $gep.Addr }; break }
      Start-Sleep -Seconds 5
    }
    foreach ($l in (Get-MaaRoguelikeConfigReport -Cfg $cfg)) { [void]$gameNotes.Add([string]$l) }
    if ($gOpts) {
      Write-RecLog ('game-side: adb ' + $gOpts.Adb + ' ' + $gOpts.Addr)
      $menuOk = $false
      $gdl = (Get-Date).AddSeconds(150)
      while ((Get-Date) -lt $gdl) {
        $nav = Invoke-GameToMainMenu -Opts $gOpts -MaxSteps 4
        if ($nav.Ok) { $menuOk = $true; break }
        if ($nav.State -eq 'title') {
          $tsc = Get-GameScreenState -Opts $gOpts -Tag 'title'
          $tx = [int]($tsc.W * 0.505); $ty = [int]($tsc.H * 0.958)
          if ($cfg.StartTapX) { $tx = [int]$cfg.StartTapX }
          if ($cfg.StartTapY) { $ty = [int]$cfg.StartTapY }
          [void](Invoke-GameTap -Opts $gOpts -X $tx -Y $ty)
          Start-Sleep -Seconds 12
        } else { Start-Sleep -Seconds 4 }
      }
      if ($menuOk) { [void]$actions.Add('main-menu-ok') } else { [void]$actions.Add('main-menu-timeout'); [void]$gameNotes.Add('游戏主菜单: 未到达(超时)') }
      Write-RecLog ('game-side: main menu ok=' + $menuOk)
    } else {
      Write-RecLog 'game-side: adb endpoint unavailable, skip main-menu check'
      [void]$gameNotes.Add('adb 不可用，跳过主菜单检查')
    }
  } catch { Write-RecLog ('game-side takeover error: ' + $_.Exception.Message) }
  $result.gameNotes = @($gameNotes)

  if ($level -ge 3 -and $allowRestartMaa) {
    [void]$actions.Add('restart-MAA')
    $maaProc = Restart-MaaApp
  } elseif (-not (Get-MaaProc)) {
    [void]$actions.Add('start-MAA')
    $maaProc = Start-MaaApp
  } else {
    $maaProc = Get-MaaProc
  }

  # ensure MAA idle before clicking Start
  $state = Get-MaaGuiState
  if ($state -eq 'running') {
    [void]$actions.Add('stop-running-task')
    $g0 = Get-GuiLen
    [void](Click-MaaButton)
    $idle = $false
    $dl = (Get-Date).AddSeconds(70)
    while ((Get-Date) -lt $dl) {
      Start-Sleep -Seconds 2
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

  # now click Link Start
  $maaProc = Get-MaaProc
  if (-not $maaProc) {
    Write-RecLog 'MAA still missing before start click'
    $result.error = 'maa-missing'
  } else {
    $pos = Get-GuiLen
    [void]$actions.Add('click-link-start')
    [void](Click-MaaButton)
    $started = Wait-GuiNew $pos 45 @('开始任务[:：]', 'Start Task Chain', 'Idle: true to false', '正在运行中')
    if ($started) {
      $result.success = $true
    } else {
      Write-RecLog 'no start activity detected after click'
      # no fallback escalation here; next event will escalate
    }
  }
  }

  Start-Sleep -Seconds 6
  $result.stateAfter = Get-MaaGuiState
  $shotPost = Capture-Game 'recover_post'
  if ($shotPost) { $result.shots += $shotPost }
  $result.actions = @($actions)
  Write-RecLog ('result success=' + $result.success + ' stateBefore=' + $stateBefore + ' stateAfter=' + $result.stateAfter + ' actions=' + ($actions -join ','))
}
catch {
  if ($_.Exception.Message -eq 'LOCKED_SQUAD_DETECTED') {
    $result.error = 'locked-squad'
    Write-RecLog 'locked-squad failure: MAA stopped; manual squad update required'
  } else {
    $result.error = $_.Exception.Message
    Write-RecLog ('ERROR: ' + $_.Exception.Message)
  }
}
finally {
  try {
    $result | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $StateDir 'last-recover.json') -Encoding UTF8
  } catch {}
  try {
    $histPath = Join-Path $StateDir 'recovery-history.json'
    $hist2 = @()
    if (Test-Path -LiteralPath $histPath) { try { $hist2 = @(Get-Content -LiteralPath $histPath -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { $hist2 = @() } }
    $entry = [ordered]@{ time = $result.time; trigger = $result.trigger; level = $result.level; success = [bool]$result.success; error = $result.error; mode = [string]$result.mode }
    $hist2 = @($hist2) + $entry
    if ($hist2.Count -gt 100) { $hist2 = @($hist2 | Select-Object -Last 100) }
    try { ($hist2 | ConvertTo-Json -Depth 5) | Set-Content -LiteralPath $histPath -Encoding UTF8 } catch {}
  } catch {}

  if (-not $NoEmail) {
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
}

if ($result.success) { exit 0 } elseif ($result.error -eq 'paused') { exit 4 } elseif ($result.error -eq 'lock-busy') { exit 3 } else { exit 1 }
