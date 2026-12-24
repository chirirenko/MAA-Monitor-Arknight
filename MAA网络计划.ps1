param(
  [ValidateSet('CutStart','Wake','StartupSleep')][string]$Mode = 'CutStart',
  [string]$Answer = '',
  [switch]$NoSuspend,
  [switch]$AutoStart,
  [switch]$SimulateOffline,
  [int]$CountdownSeconds = 30,
  [datetime]$Now = (Get-Date),
  [string]$ConfigFile = ''
)
$ErrorActionPreference = 'Continue'
$Workspace = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $ConfigFile) { $ConfigFile = Join-Path $Workspace 'maa-monitor-config.json' }
. (Join-Path $Workspace 'MAA监控配置.ps1')
$ConfigFile = Get-MonitorConfigPath -ConfigFile $ConfigFile
$planCfg = Get-MonitorConfig -ConfigFile $ConfigFile
$StateDir = [string]$planCfg.StateDir
if (-not $StateDir) { $StateDir = Join-Path $Workspace 'maa-monitor-state' }
$EventsFile = Join-Path $StateDir 'events.jsonl'
$PauseFlag = Join-Path $StateDir 'paused.flag'
$WakePauseMarker = Join-Path $StateDir 'net-wake-paused.flag'
$LogFile = Join-Path $StateDir 'net-plan.log'
$TaskName = 'MAA网络计划-唤醒询问'
$PSExe = Join-Path $PSHOME 'powershell.exe'
$AskScript = Join-Path $Workspace 'MAA网络计划.ps1'

. (Join-Path $Workspace 'maa-network-schedule.ps1')

function Write-PlanLog([string]$m) {
  try {
    if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }
    [System.IO.File]::AppendAllText($LogFile, ('[' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '] ' + $m + "`r`n"), [System.Text.Encoding]::UTF8)
  } catch {}
}

function Add-PlanEvent([string]$type, [string]$detail) {
  try {
    if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }
    $ev = [ordered]@{ time = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); type = $type; detail = $detail; report = ''; action = '' }
    [System.IO.File]::AppendAllText($EventsFile, (($ev | ConvertTo-Json -Compress -Depth 5) + "`r`n"), [System.Text.Encoding]::UTF8)
  } catch {}
}

function Get-PlanConfigJson {
  try { return Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return $null }
}

function Get-Flag([object]$c, [string]$name, [bool]$default = $true) {
  if ($null -eq $c) { return $default }
  if ($c.PSObject.Properties.Name -contains $name -and $null -ne $c.$name) { return [bool]$c.$name }
  return $default
}

function Ask-UserYesNo {
  param([string]$Title, [string]$Text, [int]$TimeoutSeconds = 120)
  if ($Answer) { return [string]$Answer }
  $script:askResult = 'no'
  try {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    $form = New-Object System.Windows.Forms.Form
    $form.Text = $Title
    $form.Size = New-Object System.Drawing.Size(600, 300)
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.TopMost = $true
    $form.Font = New-Object System.Drawing.Font('Microsoft YaHei', 10)

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = $Text
    $lbl.Location = New-Object System.Drawing.Point(18, 16)
    $lbl.Size = New-Object System.Drawing.Size(550, 150)

    $lblTime = New-Object System.Windows.Forms.Label
    $lblTime.Text = ('剩余 ' + $TimeoutSeconds + ' 秒（超时视为“不允许”，不干涉电脑）')
    $lblTime.Location = New-Object System.Drawing.Point(18, 172)
    $lblTime.Size = New-Object System.Drawing.Size(550, 26)

    $btnYes = New-Object System.Windows.Forms.Button
    $btnYes.Text = '允许'
    $btnYes.Location = New-Object System.Drawing.Point(330, 210)
    $btnYes.Size = New-Object System.Drawing.Size(110, 38)

    $btnNo = New-Object System.Windows.Forms.Button
    $btnNo.Text = '不允许'
    $btnNo.Location = New-Object System.Drawing.Point(456, 210)
    $btnNo.Size = New-Object System.Drawing.Size(110, 38)

    $form.Controls.AddRange(@($lbl, $lblTime, $btnYes, $btnNo))

    $script:askRemain = [int]$TimeoutSeconds
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 1000
    $timer.Add_Tick({
        $script:askRemain = $script:askRemain - 1
        if ($script:askRemain -le 0) {
          $timer.Stop()
          $script:askResult = 'timeout'
          $form.DialogResult = [System.Windows.Forms.DialogResult]::No
          $form.Close()
        } else {
          $lblTime.Text = '剩余 ' + $script:askRemain + ' 秒（超时视为“不允许”，不干涉电脑）'
        }
      })
    $btnYes.Add_Click({ $timer.Stop(); $script:askResult = 'yes'; $form.DialogResult = [System.Windows.Forms.DialogResult]::Yes; $form.Close() })
    $btnNo.Add_Click({ $timer.Stop(); $script:askResult = 'no'; $form.DialogResult = [System.Windows.Forms.DialogResult]::No; $form.Close() })
    $timer.Start()
    [void]$form.ShowDialog()
    $timer.Stop()
    $r = [string]$script:askResult
    if ($r -ne 'yes' -and $r -ne 'timeout' -and $r -ne 'no') { $r = 'no' }
    $form.Dispose()
    return $r
  } catch {
    Write-PlanLog ('ask dialog error: ' + $_.Exception.Message)
    return 'no'
  }
}

function Wait-SleepCountdown([int]$Seconds = 30) {
  try {
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
    Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue
    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'MAA监控 · 即将睡眠'
    $form.Size = New-Object System.Drawing.Size(520, 260)
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.TopMost = $true
    $form.Font = New-Object System.Drawing.Font('Microsoft YaHei', 10)

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = "检测到断网时段且电脑实际没有网络。`r`n倒计时结束后将关闭 MAA 和 MuMu 模拟器，并让电脑进入睡眠；联网时段开始时自动唤醒并启动 MAA 和 MuMu。`r`n`r`n点击「取消睡眠」可中止本次睡眠。"
    $lbl.Location = New-Object System.Drawing.Point(18, 16)
    $lbl.Size = New-Object System.Drawing.Size(470, 120)

    $lblTime = New-Object System.Windows.Forms.Label
    $lblTime.Location = New-Object System.Drawing.Point(18, 140)
    $lblTime.Size = New-Object System.Drawing.Size(470, 28)
    $lblTime.Text = ('距离睡眠还有 ' + $Seconds + ' 秒...')

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = '取消睡眠'
    $btnCancel.Location = New-Object System.Drawing.Point(190, 180)
    $btnCancel.Size = New-Object System.Drawing.Size(140, 38)
    $form.Controls.AddRange(@($lbl, $lblTime, $btnCancel))

    $script:countRemain = [int]$Seconds
    $script:countResult = 'timeout'
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 1000
    $timer.Add_Tick({
        $script:countRemain = $script:countRemain - 1
        if ($script:countRemain -le 0) {
          $timer.Stop()
          $script:countResult = 'timeout'
          $form.Close()
        } else {
          $lblTime.Text = ('距离睡眠还有 ' + $script:countRemain + ' 秒...')
        }
      })
    $btnCancel.Add_Click({ $timer.Stop(); $script:countResult = 'cancel'; $form.Close() })
    $timer.Start()
    [void]$form.ShowDialog()
    $timer.Stop()
    $r = [string]$script:countResult
    $form.Dispose()
    if ($r -eq 'cancel') { return 'cancel' }
    return 'timeout'
  } catch {
    Write-PlanLog ('countdown dialog error: ' + $_.Exception.Message)
    return 'timeout'
  }
}

function Remove-WakeTask {
  try {
    $cmd = "schtasks /Delete /TN '$TaskName' /F *> `$null"
    $p = Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-Command',$cmd) -WindowStyle Hidden -PassThru
    [void]$p.WaitForExit(15000)
  } catch {}
}

function New-WakeTaskAt([datetime]$At, [switch]$AutoStart) {
  $atStr = $At.ToString('yyyy-MM-ddTHH:mm:ss')
  $uid = "$([Environment]::UserDomainName)\$([Environment]::UserName)"
  $extraArg = ''
  if ($AutoStart) { $extraArg = ' -AutoStart' }
  $xml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>MAA network plan: wake the computer and ask whether to start MAA</Description>
  </RegistrationInfo>
  <Triggers>
    <TimeTrigger>
      <StartBoundary>$atStr</StartBoundary>
      <Enabled>true</Enabled>
    </TimeTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author">
      <UserId>$uid</UserId>
      <LogonType>InteractiveToken</LogonType>
      <RunLevel>LeastPrivilege</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <WakeToRun>true</WakeToRun>
    <Enabled>true</Enabled>
    <ExecutionTimeLimit>PT10M</ExecutionTimeLimit>
    <Priority>7</Priority>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>$PSExe</Command>
      <Arguments>-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "$AskScript" -Mode Wake$extraArg</Arguments>
    </Exec>
  </Actions>
</Task>
"@
  $xmlPath = Join-Path $StateDir 'wake-task.xml'
  $outLog = Join-Path $StateDir 'wake-task-create.log'
  if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }
  [System.IO.File]::WriteAllText($xmlPath, $xml, [System.Text.Encoding]::Unicode)
  $cmd = "schtasks /Create /TN '$TaskName' /XML '$xmlPath' /F *> '$outLog'"
  try {
    $p = Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-Command',$cmd) -WindowStyle Hidden -PassThru
    $ok = $false
    if ($p.WaitForExit(20000)) { $ok = ($p.ExitCode -eq 0) }
    Write-PlanLog ('create wake task at ' + $atStr + ' => ' + $(if ($ok) { 'ok' } else { 'failed' }))
    return $ok
  } catch {
    Write-PlanLog ('create wake task failed: ' + $_.Exception.Message)
    return $false
  }
}

function Invoke-Suspend {
  try {
    Add-Type -Namespace MaaPower -Name Native -MemberDefinition '[DllImport("powrprof.dll", SetLastError=true)] public static extern bool SetSuspendState(bool hibernate, bool forceCritical, bool disableWakeEvent);' -ErrorAction SilentlyContinue
    $r = [MaaPower.Native]::SetSuspendState($false, $false, $false)
    Write-PlanLog ('SetSuspendState => ' + $r)
    return $r
  } catch {
    Write-PlanLog ('SetSuspendState failed: ' + $_.Exception.Message)
    return $false
  }
}

function Invoke-WakeUnlock {
  param([int]$TimeoutSeconds = 25)
  try {
    Add-Type -AssemblyName System.Windows.Forms
    $lu = Get-Process LogonUI -ErrorAction SilentlyContinue
    if (-not $lu) { Write-PlanLog 'Wake: no lock screen detected'; return $true }
    Add-Type -Namespace MaaWake -Name Native -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool SetCursorPos(int X, int Y);
[DllImport("user32.dll")] public static extern void mouse_event(uint f, uint dx, uint dy, uint d, UIntPtr e);
[DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
'@ -ErrorAction SilentlyContinue
    $dl = (Get-Date).AddSeconds($TimeoutSeconds)
    $attempt = 0
    while ((Get-Date) -lt $dl) {
      if (-not (Get-Process LogonUI -ErrorAction SilentlyContinue)) { Write-PlanLog 'Wake: lock screen cleared'; return $true }
      $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
      $x = [int]($b.Width / 2); $y = [int]($b.Height / 2)
      $attempt++
      [void][MaaWake.Native]::SetCursorPos($x, $y)
      Start-Sleep -Milliseconds 150
      [MaaWake.Native]::mouse_event(2, 0, 0, 0, [UIntPtr]::Zero)
      Start-Sleep -Milliseconds 80
      [MaaWake.Native]::mouse_event(4, 0, 0, 0, [UIntPtr]::Zero)
      Start-Sleep -Milliseconds 800
      [MaaWake.Native]::keybd_event(0x0D, 0, 0, [UIntPtr]::Zero)
      Start-Sleep -Milliseconds 80
      [MaaWake.Native]::keybd_event(0x0D, 0, 2, [UIntPtr]::Zero)
      Start-Sleep -Seconds 2
    }
    Write-PlanLog 'Wake: lock screen still present after unlock attempts'
    return $false
  } catch { Write-PlanLog ('Wake: unlock error: ' + $_.Exception.Message); return $false }
}

function Test-PlanNetOnline {
  $targets = @(
    @{ Host = '223.5.5.5'; Port = 53 },
    @{ Host = '119.29.29.29'; Port = 53 },
    @{ Host = 'smtp.qq.com'; Port = 465 }
  )
  foreach ($t in $targets) {
    $client = $null
    try {
      $client = New-Object System.Net.Sockets.TcpClient
      $ar = $client.BeginConnect([string]$t.Host, [int]$t.Port, $null, $null)
      $ok = $ar.AsyncWaitHandle.WaitOne(2500, $false)
      if ($ok -and $client.Connected) {
        try { $client.EndConnect($ar) } catch {}
        return $true
      }
    } catch {} finally {
      if ($client) { try { $client.Close() } catch {} }
    }
  }
  return $false
}

function Close-PlanMaaAndMmMu {
  # 关闭 MAA
  try {
    . (Join-Path $Workspace 'MAA游戏助手.ps1')
    $script:GameConfigStateDir = $StateDir
    Stop-GameMaa -Cfg $planCfg
    Write-PlanLog 'StartupSleep: MAA stop requested'
  } catch { Write-PlanLog ('StartupSleep: stop MAA error: ' + $_.Exception.Message) }
  # 关闭 MuMu（先走 MuMuManager，超时后兜底结束进程）
  $mm = [string]$planCfg.MuMuManager
  $idx = [string]$planCfg.MuMuDeviceIndex
  if (-not $idx) { $idx = '0' }
  try {
    if ($mm -and (Test-Path -LiteralPath $mm)) {
      try { $null = & $mm control -v $idx shutdown 2>$null } catch {}
      Start-Sleep -Seconds 3
      try { $null = & $mm main close 2>$null } catch {}
      Start-Sleep -Seconds 2
    }
  } catch { Write-PlanLog ('StartupSleep: MuMuManager error: ' + $_.Exception.Message) }
  for ($i = 0; $i -lt 10; $i++) {
    $left = @(Get-Process -Name 'MuMuNxDevice','MuMuNxMain' -ErrorAction SilentlyContinue)
    if ($left.Count -eq 0) { break }
    Start-Sleep -Seconds 2
  }
  foreach ($nm in @('MuMuNxDevice','MuMuNxMain')) {
    Get-Process -Name $nm -ErrorAction SilentlyContinue | ForEach-Object { try { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } catch {} }
  }
  Write-PlanLog 'StartupSleep: MuMu stop requested'
}

$cfgJson = Get-PlanConfigJson

if ($Mode -eq 'StartupSleep') {
  $n = Get-NetworkConfig -ConfigFile $ConfigFile -Now $Now
  if ($n.Mode -ne 'campus') { Write-PlanLog 'StartupSleep: not campus mode, skip'; exit 0 }
  $win = Get-NetworkCutWindow -ConfigFile $ConfigFile -Now $Now
  if (-not $win) { Write-PlanLog 'StartupSleep: not inside cut window, skip'; exit 0 }
  $online1 = $false
  if (-not $SimulateOffline) {
    $online1 = Test-PlanNetOnline
    if (-not $online1) {
      Start-Sleep -Seconds 4
      $online1 = Test-PlanNetOnline
    }
  }
  if ($online1) {
    Write-PlanLog 'StartupSleep: network is actually online, skip sleep'
    exit 0
  }
  if (-not $NoSuspend) {
    $isAdmin = $false
    try {
      $idnt = [Security.Principal.WindowsIdentity]::GetCurrent()
      $prin = New-Object Security.Principal.WindowsPrincipal($idnt)
      $isAdmin = $prin.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {}
    if (-not $isAdmin) {
      try {
        $argList = @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File',$PSCommandPath,'-Mode','StartupSleep','-ConfigFile',$ConfigFile)
        $ep = Start-Process -FilePath 'powershell.exe' -Verb RunAs -WindowStyle Hidden -ArgumentList $argList -PassThru
        [void]$ep.WaitForExit(900000)
        exit $ep.ExitCode
      } catch { Write-PlanLog ('StartupSleep: self-elevate failed, continue: ' + $_.Exception.Message) }
    }
  }
  $cutEnd = $win.End
  Write-PlanLog ('StartupSleep: cut window + actually offline, sleep until ' + $cutEnd.ToString('yyyy-MM-dd HH:mm:ss'))
  Add-PlanEvent 'startup-offline-sleep' ('offline in cut window; sleep until ' + $cutEnd.ToString('yyyy-MM-dd HH:mm:ss'))
  $ok = New-WakeTaskAt -At $cutEnd -AutoStart
  if (-not $ok) {
    Write-PlanLog 'StartupSleep: wake task creation failed, not sleeping'
    Add-PlanEvent 'startup-sleep-failed' 'failed to create wake task'
    exit 1
  }
  if ($CountdownSeconds -gt 0) {
    Write-PlanLog ('StartupSleep: countdown ' + $CountdownSeconds + 's before sleep (user can cancel)')
    $cd = Wait-SleepCountdown -Seconds $CountdownSeconds
    if ($cd -ne 'timeout') {
      Write-PlanLog 'StartupSleep: user canceled during countdown, not sleeping'
      Add-PlanEvent 'startup-sleep-canceled' ('user canceled during ' + $CountdownSeconds + 's countdown')
      Remove-WakeTask
      exit 0
    }
    Write-PlanLog 'StartupSleep: countdown finished, closing MAA/MuMu and suspending'
  }
  Close-PlanMaaAndMmMu
  if ($NoSuspend) {
    Write-PlanLog ('StartupSleep: NoSuspend test, wake task scheduled at ' + $cutEnd.ToString('yyyy-MM-dd HH:mm:ss'))
    Add-PlanEvent 'startup-sleep-test' ('NoSuspend, wake scheduled at ' + $cutEnd.ToString('yyyy-MM-dd HH:mm:ss'))
    exit 0
  }
  Start-Sleep -Milliseconds 500
  [void](Invoke-Suspend)
  exit 0
}

if ($Mode -eq 'CutStart') {
  $sleepAsk = Get-Flag $cfgJson 'NetworkSleepAsk' $true
  if (-not $sleepAsk) { Write-PlanLog 'CutStart: NetworkSleepAsk disabled, exit'; exit 0 }
  $n = Get-NetworkConfig -ConfigFile $ConfigFile -Now $Now
  if ($n.Mode -ne 'campus') { Write-PlanLog 'CutStart: not campus mode, exit'; exit 0 }
  $win = Get-NetworkCutWindow -ConfigFile $ConfigFile -Now $Now
  if (-not $win) { Write-PlanLog 'CutStart: not inside cut window, exit'; exit 0 }
  $cutEnd = $win.End
  $text = "校园网断网时段开始了（" + $n.Start + "–" + $n.End + "）。`r`n`r`n是否允许将电脑睡眠，直到联网时段开始（" + $cutEnd.ToString('MM-dd HH:mm') + "）自动唤醒？`r`n`r`n选「不允许」或 2 分钟未选择：不干涉电脑，不睡眠。"
  $ans = Ask-UserYesNo -Title '断网时段 · 是否睡眠电脑' -Text $text -TimeoutSeconds 120
  if ($ans -ne 'yes') {
    Write-PlanLog 'CutStart: user declined sleep'
    Add-PlanEvent 'net-sleep-declined' ('cut window ' + $win.Start.ToString('yyyy-MM-dd HH:mm') + ' -> ' + $cutEnd.ToString('yyyy-MM-dd HH:mm'))
    exit 0
  }
  $ok = New-WakeTaskAt -At $cutEnd
  if (-not $ok) {
    Write-PlanLog 'CutStart: wake task creation failed, not sleeping'
    Add-PlanEvent 'net-sleep-failed' 'failed to create wake task'
    exit 1
  }
  if ($NoSuspend) {
    Write-PlanLog ('CutStart: NoSuspend test, wake task scheduled at ' + $cutEnd.ToString('yyyy-MM-dd HH:mm:ss'))
    Add-PlanEvent 'net-sleep-test' ('NoSuspend, wake scheduled at ' + $cutEnd.ToString('yyyy-MM-dd HH:mm:ss'))
    exit 0
  }
  # 断网前先用 adb 让模拟器退出明日方舟进程
  try {
    . (Join-Path $Workspace 'MAA游戏助手.ps1')
    $ep = Find-GameAdb -Cfg $planCfg
    if ($ep) {
      $pkg = [string]$planCfg.GamePackage
      if (-not $pkg) { $pkg = 'com.hypergryph.arknights.bilibili' }
      $pidOut = Invoke-GameAdb -Adb $ep.Adb -Addr $ep.Addr -AdbArgs @('shell','pidof',$pkg) -TimeoutSec 10
      if ($pidOut.out -match '\d+') {
        $r = Invoke-GameAdb -Adb $ep.Adb -Addr $ep.Addr -AdbArgs @('shell','am','force-stop',$pkg) -TimeoutSec 15
        Write-PlanLog ('CutStart: adb force-stop game ok=' + $r.ok)
        Add-PlanEvent 'net-sleep-game-stopped' ('adb force-stop ' + $pkg + ' ok=' + $r.ok)
      } else {
        Write-PlanLog 'CutStart: game not running, skip force-stop'
      }
    } else {
      Write-PlanLog 'CutStart: adb endpoint not found, skip force-stop'
    }
  } catch {
    Write-PlanLog ('CutStart: stop game error: ' + $_.Exception.Message)
  }
  Add-PlanEvent 'net-sleep-start' ('sleep until ' + $cutEnd.ToString('yyyy-MM-dd HH:mm:ss'))
  Write-PlanLog ('CutStart: suspending until ' + $cutEnd.ToString('yyyy-MM-dd HH:mm:ss'))
  Start-Sleep -Milliseconds 500
  [void](Invoke-Suspend)
  exit 0
}

if ($Mode -eq 'Wake') {
  try {
    $unlockOk = Invoke-WakeUnlock -TimeoutSeconds 25
    Write-PlanLog ('Wake: unlock result=' + $unlockOk)
  } catch { Write-PlanLog ('Wake: unlock call failed: ' + $_.Exception.Message) }
  if ($AutoStart) {
    $ans = 'yes'
    Write-PlanLog 'Wake: AutoStart after startup offline-sleep, auto-starting game and MAA'
    Add-PlanEvent 'net-wake-autostart' 'auto-start after startup offline-sleep'
    if (Test-Path -LiteralPath $WakePauseMarker) {
      Remove-Item -LiteralPath $PauseFlag -Force -ErrorAction SilentlyContinue
      Remove-Item -LiteralPath $WakePauseMarker -Force -ErrorAction SilentlyContinue
    }
  } else {
    $wakeAsk = Get-Flag $cfgJson 'NetworkWakeAsk' $true
    if (-not $wakeAsk) { Write-PlanLog 'Wake: NetworkWakeAsk disabled, exit'; Remove-WakeTask; exit 0 }
    $nowText = (Get-Date).ToString('yyyy-MM-dd HH:mm')
    $text = "已到联网时段开始时间（" + $nowText + "）。电脑已唤醒。`r`n`r`n是否允许启动 MAA 任务？`r`n`r`n选「不允许」：本次不启动，等待你的指令；2 分钟未选择：按计划自动启动游戏与 MAA 挂机。"
    $ans = Ask-UserYesNo -Title '联网时段 · 是否启动 MAA 任务' -Text $text -TimeoutSeconds 120
    if ($ans -eq 'yes') {
      Write-PlanLog 'Wake: user approved starting MAA'
      Add-PlanEvent 'net-wake-start-maa' 'user approved'
      if (Test-Path -LiteralPath $WakePauseMarker) {
        Remove-Item -LiteralPath $PauseFlag -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $WakePauseMarker -Force -ErrorAction SilentlyContinue
      }
    } elseif ($ans -eq 'timeout') {
      Write-PlanLog 'Wake: no confirmation (timeout), auto-starting game and MAA'
      Add-PlanEvent 'net-wake-unconfirmed' 'timeout; auto-start'
      if (Test-Path -LiteralPath $WakePauseMarker) {
        Remove-Item -LiteralPath $PauseFlag -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $WakePauseMarker -Force -ErrorAction SilentlyContinue
      }
    } else {
      Write-PlanLog 'Wake: user declined; do not start, pause auto-takeover until told'
      Add-PlanEvent 'net-wake-declined' 'user declined; paused.flag set'
      try { [System.IO.File]::WriteAllText($PauseFlag, (Get-Date).ToString('o'), [System.Text.Encoding]::UTF8) } catch {}
      try { [System.IO.File]::WriteAllText($WakePauseMarker, (Get-Date).ToString('o'), [System.Text.Encoding]::UTF8) } catch {}
      Remove-WakeTask
      exit 0
    }
  }
  $reason = if ($ans -eq 'yes') { '联网时段已确认启动' } else { '联网时段自动启动（未确认）' }
  try {
    $auto = Join-Path $Workspace 'MAA自动启动.ps1'
    $p = Start-Process -FilePath $PSExe -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File',$auto,'-Reason',$reason) -WindowStyle Hidden -PassThru
    Write-PlanLog ('Wake: autostart spawned pid=' + $p.Id)
    [void]$p.WaitForExit(600000)
  } catch { Write-PlanLog ('Wake: autostart failed: ' + $_.Exception.Message) }
  Remove-WakeTask
  exit 0
}
