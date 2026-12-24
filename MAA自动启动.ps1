param(
  [string]$Reason = '联网时段自动启动',
  [string]$ConfigFile = '',
  [switch]$NoEmail
)
$ErrorActionPreference = 'Continue'
$Workspace = $PSScriptRoot
. (Join-Path $Workspace 'MAA监控配置.ps1')
. (Join-Path $Workspace 'MAA游戏助手.ps1')
$ConfigFile = Get-MonitorConfigPath -ConfigFile $ConfigFile

# 自提权（点击 MAA 窗口需要管理员权限；若已提权则直接继续）
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$pr = New-Object Security.Principal.WindowsPrincipal($id)
if (-not $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
  $argList = @('-NoProfile','-ExecutionPolicy','Bypass','-File',$PSCommandPath,'-Reason',$Reason,'-ConfigFile',$ConfigFile)
  if ($NoEmail) { $argList += '-NoEmail' }
  try {
    $p = Start-Process -FilePath 'powershell.exe' -Verb RunAs -WindowStyle Hidden -ArgumentList $argList -PassThru
    [void]$p.WaitForExit(900000)
    exit $p.ExitCode
  } catch {
    # 提权失败则低权限继续（可能无法点击 MAA）
  }
}

$cfg = Get-MonitorConfig -ConfigFile $ConfigFile
$StateDir = [string]$cfg.StateDir
if (-not $StateDir) { $StateDir = Join-Path $Workspace 'maa-monitor-state' }
$LogDir = Join-Path $StateDir 'logs'
if (-not (Test-Path -LiteralPath $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
$LogPath = Join-Path $LogDir 'autostart.log'
$script:GameConfigStateDir = $StateDir

function Write-AutoLog([string]$m) {
  $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m
  try { Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8 } catch {}
  Write-Output $line
}

function Get-MaaGuiStateQuick {
  param([string]$GuiPath)
  try {
    $fs = [System.IO.File]::Open($GuiPath, 'Open', 'Read', 'ReadWrite')
    try {
      $len = $fs.Length
      [void]$fs.Seek([Math]::Max(0, $len - 300000), 'Begin')
      $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
      $t = $sr.ReadToEnd(); $sr.Dispose()
      $ms = [regex]::Matches($t, 'Idle: (true|false) to (true|false)')
      if ($ms.Count -gt 0) {
        $last = $ms[$ms.Count - 1]
        if ($last.Groups[2].Value -eq 'true') { return 'idle' } else { return 'running' }
      }
      if ($t -match '正在运行中') { return 'running' }
    } finally { $fs.Dispose() }
  } catch {}
  return 'unknown'
}

function Get-GuiLenQuick {
  param([string]$GuiPath)
  try { return [long](Get-Item -LiteralPath $GuiPath).Length } catch { return [long]0 }
}

function Read-GuiNewQuick {
  param([string]$GuiPath, [long]$Pos)
  try {
    $fs = [System.IO.File]::Open($GuiPath, 'Open', 'Read', 'ReadWrite')
    try {
      if ($fs.Length -le $Pos) { return '' }
      [void]$fs.Seek($Pos, 'Begin')
      $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
      $t = $sr.ReadToEnd(); $sr.Dispose()
      return $t
    } finally { $fs.Dispose() }
  } catch { return '' }
}

# 防止唤醒脚本与服务每日轮转同时触发
$AutoLock = Join-Path $StateDir 'autostart.lock'
if (Test-Path -LiteralPath $AutoLock) {
  $oldAuto = 0
  try { $oldAuto = [int]((Get-Content -LiteralPath $AutoLock -Raw -ErrorAction SilentlyContinue).Trim()) } catch {}
  if ($oldAuto -gt 0 -and $oldAuto -ne $PID) {
    $op = Get-Process -Id $oldAuto -ErrorAction SilentlyContinue
    if ($op) {
      $isAuto = $false
      try {
        $ci = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $oldAuto) -ErrorAction SilentlyContinue
        if ($ci -and $ci.CommandLine -match 'MAA自动启动') { $isAuto = $true }
      } catch {}
      if ($isAuto) { Write-AutoLog ('another autostart running pid=' + $oldAuto + '; exit'); exit 0 }
    }
  }
  Remove-Item -LiteralPath $AutoLock -Force -ErrorAction SilentlyContinue
}
try { [System.IO.File]::WriteAllText($AutoLock, [string]$PID, [System.Text.Encoding]::UTF8) } catch {}

$actions = New-Object System.Collections.ArrayList
$report = New-Object System.Collections.ArrayList
$result = [ordered]@{
  time = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
  reason = $Reason
  success = $false
  actions = @()
  theme = ''
  themeScan = @()
  mailSent = $false
  error = ''
}
$opts = $null
try {
  Write-AutoLog ('auto-start begin: reason=' + $Reason)
  [void]$actions.Add('start')


  # 1. 模拟器与 adb 端点（若模拟器未运行则先启动）
  $ep = $null
  $emu = $null
  try { $emu = Ensure-GameEmulator -Cfg $cfg -Ask } catch { Write-AutoLog ('emulator ensure error: ' + $_.Exception.Message) }
  if ($emu) {
    if ($emu.Started) { [void]$actions.Add('start-emulator') }
    if ($emu.Ok) { $report.Add('模拟器: 已就绪（设备 [' + $emu.DeviceIndex + '] ' + $emu.DeviceName + '，' + $(if ($emu.Started) { '本次启动' } else { '原本运行中' }) + '）') }
    else { $report.Add('模拟器: 启动失败（' + $emu.Error + '）') }
  } else { $report.Add('模拟器: 启动检测失败') }
  if ($emu -and $emu.Endpoint) { $ep = $emu.Endpoint }
  if (-not $ep) {
    for ($i = 0; $i -lt 18; $i++) {
      $ep = Find-GameAdb -Cfg $cfg
      if ($ep) { break }
      Start-Sleep -Seconds 5
    }
  }
  if (-not $ep) {
    Write-AutoLog 'adb endpoint unavailable (is emulator running?)'
    $result.error = 'adb-unavailable'
    throw 'adb unavailable'
  }
  $opts = @{ Cfg = $cfg; Adb = $ep.Adb; Addr = $ep.Addr }
  Write-AutoLog ('adb=' + $ep.Adb + ' addr=' + $ep.Addr)

  # 2. 启动明日方舟（若未运行）
  $pkg = [string]$cfg.GamePackage
  if (-not $pkg) { $pkg = 'com.hypergryph.arknights.bilibili' }
  $running = Invoke-GameAdb -Adb $ep.Adb -Addr $ep.Addr -AdbArgs @('shell', 'pidof', $pkg) -TimeoutSec 10
  if (-not $running.ok -or ($running.out -match '^\s*$')) {
    Write-AutoLog ('game not running; launching ' + $pkg)
    $r = Invoke-GameAdb -Adb $ep.Adb -Addr $ep.Addr -AdbArgs @('shell', 'monkey', '-p', $pkg, '-c', 'android.intent.category.LAUNCHER', '1') -TimeoutSec 15
    [void]$actions.Add('launch-game')
    Write-AutoLog ('launch ok=' + $r.ok)
    Start-Sleep -Seconds 18
  } else {
    Write-AutoLog ('game already running pid=' + $running.out.Trim())
  }

  # 3. 回到/等待主菜单
  $menuOk = $false
  $deadline = (Get-Date).AddSeconds(150)
  $iter = 0
  while ((Get-Date) -lt $deadline) {
    $iter++
    $nav = Invoke-GameToMainMenu -Opts $opts -MaxSteps 4
    if ($nav.Ok) { $menuOk = $true; break }
    if ($nav.State -eq 'title') {
      $t = @{ Cfg = $cfg; Adb = $ep.Adb; Addr = $ep.Addr }
      $sc = Get-GameScreenState -Opts $t -Tag 'title'
      $tx = [int]($sc.W * 0.505); $ty = [int]($sc.H * 0.958)
      if ($cfg.StartTapX) { $tx = [int]$cfg.StartTapX }
      if ($cfg.StartTapY) { $ty = [int]$cfg.StartTapY }
      [void](Invoke-GameTap -Opts $t -X $tx -Y $ty)
      Start-Sleep -Seconds 12
    } else {
      Start-Sleep -Seconds 4
    }
  }
  if ($menuOk) { [void]$actions.Add('main-menu-ok') } else { Write-AutoLog 'failed to reach main menu in time' }
  $report.Add('游戏主菜单: ' + $(if ($menuOk) { '已到达' } else { '未到达(超时)' }))

  # 4. 只读读取当前 MAA 自动肉鸽配置（不修改配置、不自动勾选日常任务）
  $maaTheme = Get-MaaCurrentRoguelikeTheme -Cfg $cfg
  $report.Add('MAA当前自动肉鸽主题(启动前): ' + (Get-GameDisplayThemeName $maaTheme))
  foreach ($l in (Get-MaaRoguelikeConfigReport -Cfg $cfg)) { $report.Add($l) }
  $result.theme = [string]$maaTheme

  # 5. 确保 MAA 在线（只启动，不修改任务计划；自动挂日常已回退）
  $maaProc = Get-GameMaaProc $cfg
  if (-not $maaProc) {
    Write-AutoLog 'MAA not running -> starting MAA'
    [void]$actions.Add('start-MAA')
    $maaProc = Start-GameMaa -Cfg $cfg
  }

  if (-not $maaProc) { $result.error = 'maa-unavailable'; throw 'MAA start failed' }
  $report.Add('MAA进程: pid=' + $maaProc.Id)
  $state = Get-MaaGuiStateQuick -GuiPath ([string]$cfg.GuiLog)
  $report.Add('MAA状态: ' + $state)
  if ($state -eq 'running') {
    # 已在运行：不走 Link Start
    Write-AutoLog 'MAA already running; skip Link Start'
    [void]$actions.Add('maa-already-running')
    $result.success = $true
  } else {
    $pos = Get-GuiLenQuick -GuiPath ([string]$cfg.GuiLog)
    $started = $false
    [void]$actions.Add('click-link-start')
    [void](Invoke-GameLinkStart -Cfg $cfg)
    Start-Sleep -Seconds 2
    $dl = (Get-Date).AddSeconds(45)
    while ((Get-Date) -lt $dl) {
      $t = Read-GuiNewQuick -GuiPath ([string]$cfg.GuiLog) -Pos $pos
      if ($t -and ($t -match '开始任务[:：]' -or $t -match 'Start Task Chain' -or $t -match '正在运行中' -or $t -match 'Idle: true to false')) { $started = $true; break }
      Start-Sleep -Seconds 2
    }
    Write-AutoLog ('link start started=' + $started)
    $result.success = $started
    if (-not $started) { $result.error = 'link-start-no-activity' }
  }
  $report.Add('结果: ' + $(if ($result.success) { '成功' } else { '失败' }))
  $report.Add('动作: ' + ($actions -join ', '))
  $result.actions = @($actions)
}
catch {
  $result.error = $_.Exception.Message
  Write-AutoLog ('ERROR: ' + $_.Exception.Message)
  $report.Add('错误: ' + $_.Exception.Message)
  $result.actions = @($actions)
}
finally {
  try {
    if (Test-Path -LiteralPath $AutoLock) {
      $cur = (Get-Content -LiteralPath $AutoLock -Raw -ErrorAction SilentlyContinue).Trim()
      if ($cur -eq [string]$PID) { Remove-Item -LiteralPath $AutoLock -Force -ErrorAction SilentlyContinue }
    }
  } catch {}
  try {
    $result | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $StateDir 'last-autostart.json') -Encoding UTF8
  } catch {}
  try {
    $evFile = Join-Path $StateDir 'events.jsonl'
    $ev = [ordered]@{ time = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); type = 'auto-start'; detail = $Reason; report = ''; action = ($actions -join ',') }
    [System.IO.File]::AppendAllText($evFile, (($ev | ConvertTo-Json -Compress -Depth 5) + "`r`n"), [System.Text.Encoding]::UTF8)
  } catch {}
  if (-not $NoEmail) {
    try {
      $subjFile = Join-Path $StateDir 'autostart_mail_subject.txt'
      $bodyFile = Join-Path $StateDir 'autostart_mail_body.txt'
      $subj = 'MAA自动启动报告 [{0}] {1}' -f $Reason, $(if ($result.success) { '成功' } else { '失败' })
      $body = New-Object System.Text.StringBuilder
      [void]$body.AppendLine('MAA 自动启动报告')
      [void]$body.AppendLine('时间: ' + $result.time)
      [void]$body.AppendLine('原因: ' + $Reason)
      [void]$body.AppendLine('结果: ' + $(if ($result.success) { '成功' } else { '失败' }))
      if ($result.error) { [void]$body.AppendLine('错误: ' + $result.error) }
      [void]$body.AppendLine('')
      foreach ($l in $report) { [void]$body.AppendLine([string]$l) }
      [System.IO.File]::WriteAllText($subjFile, $subj, [System.Text.Encoding]::UTF8)
      [System.IO.File]::WriteAllText($bodyFile, $body.ToString(), [System.Text.Encoding]::UTF8)
      $notify = Join-Path $Workspace 'send_alert_mail.ps1'
      if (Test-Path -LiteralPath $notify) {
        $att = @()
        $out = & $notify -SubjectFile $subjFile -BodyFile $bodyFile -Attach $att 2>&1 | Out-String
        Write-AutoLog ('mail: ' + $out.Trim())
        $result.mailSent = ($out -match 'MAIL SENT')
      }
    } catch { Write-AutoLog ('email failed: ' + $_.Exception.Message) }
  }
}
if ($result.success) { exit 0 } else { exit 1 }
