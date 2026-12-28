# MAA 游戏助手公共函数
# 提供：adb 封装、Windows OCR、游戏界面状态识别、主菜单导航、MAA 配置只读检测、分队解锁检测
$ErrorActionPreference = 'Continue'
$script:GameHelperDir = $PSScriptRoot
$script:OcrReady = $false
$script:OcrEngine = $null
$script:asTaskGeneric = $null

if (-not (Get-Command Get-MonitorConfig -ErrorAction SilentlyContinue)) {
  . (Join-Path $script:GameHelperDir 'MAA监控配置.ps1')
}
if (-not (Get-Command Get-NetworkCutWindow -ErrorAction SilentlyContinue)) {
  . (Join-Path $script:GameHelperDir 'maa-network-schedule.ps1')
}

$script:ThemeMeta = @(
  @{ Index = 1; Key = 'Phantom';   Name = '傀影';     LevelName = '古堡笔记' },
  @{ Index = 2; Key = 'Mizuki';    Name = '水月';     LevelName = '生态谱系' },
  @{ Index = 3; Key = 'Sami';      Name = '萨米';     LevelName = '科考记录' },
  @{ Index = 4; Key = 'Sarkaz';    Name = '萨卡兹';   LevelName = '假说辑录' },
  @{ Index = 5; Key = 'JieGarden'; Name = '界园';     LevelName = '游园纪念' },
  @{ Index = 6; Key = 'BlackFlow'; Name = '黑流树海'; LevelName = '源流堆栈' }
)

function Get-GameLogPath {
  param($Cfg)
  $dir = [string]$Cfg.StateDir
  if (-not $dir) { $dir = Join-Path $script:GameHelperDir 'maa-monitor-state' }
  $ld = Join-Path $dir 'logs'
  if (-not (Test-Path -LiteralPath $ld)) { New-Item -ItemType Directory -Path $ld -Force | Out-Null }
  return (Join-Path $ld 'game.log')
}

function Write-GameLog {
  param($Cfg, [string]$Msg)
  $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Msg
  try { Add-Content -LiteralPath (Get-GameLogPath $Cfg) -Value $line -Encoding UTF8 } catch {}
  Write-Output $line
}

function Get-GameShotDir {
  param($Cfg)
  $dir = [string]$Cfg.StateDir
  if (-not $dir) { $dir = Join-Path $script:GameHelperDir 'maa-monitor-state' }
  $sd = Join-Path $dir 'screenshots'
  if (-not (Test-Path -LiteralPath $sd)) { New-Item -ItemType Directory -Path $sd -Force | Out-Null }
  return $sd
}

# ---------------- adb ----------------
function Invoke-GameAdb {
  param([string]$Adb, [string]$Addr, [string[]]$AdbArgs, [int]$TimeoutSec = 20)
  try {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Adb
    $q = @('-s', $Addr) + $AdbArgs | ForEach-Object {
      $s = [string]$_
      if ($s -match '[\s"]') { '"' + ($s -replace '"', '\"') + '"' } else { $s }
    }
    $psi.Arguments = ($q -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $oTask = $p.StandardOutput.ReadToEndAsync()
    $eTask = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($TimeoutSec * 1000)) {
      try { $p.Kill() } catch {}
      return @{ ok = $false; out = 'TIMEOUT'; code = 124 }
    }
    $o = ''; $e = ''
    try { $o = $oTask.Result } catch {}
    try { $e = $eTask.Result } catch {}
    $code = 0
    try { $code = $p.ExitCode } catch { $code = -1 }
    return @{ ok = ($code -eq 0); out = (($o + ' ' + $e).Trim()); code = $code }
  } catch {
    return @{ ok = $false; out = ('ERR: ' + $_.Exception.Message); code = -1 }
  }
}

function Save-GameShot {
  param([string]$Adb, [string]$Addr, [string]$Path, [int]$TimeoutSec = 20)
  try {
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Adb
    $psi.Arguments = '-s ' + $Addr + ' exec-out screencap -p'
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $fs = [System.IO.File]::Create($Path)
    try { $p.StandardOutput.BaseStream.CopyTo($fs) } finally { $fs.Close() }
    if (-not $p.WaitForExit($TimeoutSec * 1000)) { try { $p.Kill() } catch {} ; return $false }
    if ($p.ExitCode -ne 0) { return $false }
    return ((Test-Path -LiteralPath $Path) -and ((Get-Item -LiteralPath $Path).Length -gt 1000))
  } catch {
    return $false
  }
}

function Find-GameAdb {
  param($Cfg)
  $adb = [string]$Cfg.AdbPath
  $addr = [string]$Cfg.AdbAddress
  if (-not $adb -or -not (Test-Path -LiteralPath $adb)) {
    # 尝试自动探测
    $cands = @()
    $det = Get-DetectedPaths -ConfigFile (Get-MonitorConfigPath -ConfigFile '')
    if ($det -and $det.AdbPath) { $cands += [string]$det.AdbPath }
    foreach ($p in @(
        'E:\Program Files\Netease\MuMu\nx_device\12.0\shell\adb.exe',
        'C:\Program Files\Netease\MuMu\nx_device\12.0\shell\adb.exe',
        'D:\Program Files\Netease\MuMu\nx_device\12.0\shell\adb.exe',
        'C:\Program Files\Netease\MuMuPlayer-12.0\shell\adb.exe')) {
      if (Test-Path -LiteralPath $p) { $cands += $p }
    }
    foreach ($c in $cands) { if ($c -and (Test-Path -LiteralPath $c)) { $adb = $c; break } }
  }
  if (-not $adb) { return $null }
  $test = Invoke-GameAdb -Adb $adb -Addr $addr -AdbArgs @('shell', 'echo', 'ok') -TimeoutSec 8
  if ($test.ok) { return @{ Adb = $adb; Addr = $addr } }
  # 尝试通过 MuMuManager 查询 adb_port（按配置的设备索引，或遍历所有设备）
  try {
    $mm = [string]$Cfg.MuMuManager
    if ($mm -and (Test-Path -LiteralPath $mm)) {
      $idxList = @()
      if ([string]$Cfg.MuMuDeviceIndex -ne '') { $idxList += [string]$Cfg.MuMuDeviceIndex }
      foreach ($dv in @(Get-MumuDevices -Cfg $Cfg)) { if ($idxList -notcontains [string]$dv.Index) { $idxList += [string]$dv.Index } }
      if ($idxList.Count -eq 0) { $idxList = @('0') }
      foreach ($idx in $idxList) {
        $out = Invoke-MumuManagerText -Exe $mm -Arguments @('info','-v',$idx)
        if (-not $out) { continue }
        $j = $out | ConvertFrom-Json
        if ($j.adb_port) {
          $addr2 = '127.0.0.1:' + [string]$j.adb_port
          Invoke-GameAdb -Adb $adb -Addr $addr2 -AdbArgs @('connect', $addr2) -TimeoutSec 10 | Out-Null
          $t2 = Invoke-GameAdb -Adb $adb -Addr $addr2 -AdbArgs @('shell', 'echo', 'ok') -TimeoutSec 8
          if ($t2.ok) { return @{ Adb = $adb; Addr = $addr2 } }
        }
      }
    }
  } catch {}
  return $null
}

# ---------------- MuMu 模拟器设备管理 / 启动 ----------------
function Invoke-MumuManagerText {
  param([string]$Exe, [string[]]$Arguments, [int]$TimeoutMs = 15000)
  try {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $quoted = @()
    foreach ($a in $Arguments) {
      $s = [string]$a
      if ($s -match '[\s"]') { $quoted += ('"' + ($s -replace '"', '\"') + '"') } else { $quoted += $s }
    }
    $psi.Arguments = ($quoted -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $p = [System.Diagnostics.Process]::Start($psi)
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($TimeoutMs)) {
      try { $p.Kill() } catch {}
      return ''
    }
    $p.WaitForExit()
    $text = $outTask.Result
    if ($null -eq $text) { return '' }
    return ([string]$text).TrimStart([char]0xFEFF)
  } catch { return '' }
}

function Get-MumuDevices {
  param($Cfg)
  $mm = [string]$Cfg.MuMuManager
  if (-not $mm -or -not (Test-Path -LiteralPath $mm)) { return @() }
  try {
    $out = Invoke-MumuManagerText -Exe $mm -Arguments @('info','-v','all')
    if (-not $out -or -not $out.Trim()) { return @() }
    $json = $out | ConvertFrom-Json
    $list = @()
    foreach ($prop in $json.PSObject.Properties) {
      $v = $prop.Value
      $list += [pscustomobject]@{
        Index = [string]$prop.Name
        Name = [string]$v.name
        Running = ([bool]$v.is_process_started -or [bool]$v.is_android_started)
        ProcessStarted = [bool]$v.is_process_started
        AndroidStarted = [bool]$v.is_android_started
        AndroidVersion = [string]$v.android_version
        AdbPort = [string]$v.adb_port
      }
    }
    return $list
  } catch { return @() }
}

function Set-MonitorConfigValue {
  param([string]$Key, $Value)
  try {
    $p = Get-MonitorConfigPath -ConfigFile ''
    $obj = Get-MonitorConfig -ConfigFile $p
    if ($obj.PSObject.Properties.Name -contains $Key) { $obj.$Key = $Value }
    else { $obj | Add-Member -NotePropertyName $Key -NotePropertyValue $Value -Force }
    Save-MonitorConfig -Config $obj -ConfigFile $p | Out-Null
  } catch {}
}

function Show-MumuDevicePicker {
  param($Devices)
  $picked = $null
  try {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    $f = New-Object System.Windows.Forms.Form
    $f.Text = '选择要默认启动的 MuMu 模拟器设备'
    $f.Size = New-Object System.Drawing.Size(460, 260)
    $f.StartPosition = 'CenterScreen'
    $f.TopMost = $true
    $lb = New-Object System.Windows.Forms.ListBox
    $lb.Location = New-Object System.Drawing.Point(12, 12)
    $lb.Size = New-Object System.Drawing.Size(420, 140)
    foreach ($d in @($Devices)) {
      $st = ''
      if ($d.Running) { $st = '（运行中）' }
      [void]$lb.Items.Add(('[{0}] {1}{2}' -f $d.Index, $d.Name, $st))
    }
    if ($lb.Items.Count -gt 0) { $lb.SelectedIndex = 0 }
    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = '使用此设备'; $ok.Location = New-Object System.Drawing.Point(12, 165); $ok.Size = New-Object System.Drawing.Size(120, 32)
    $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = '取消'; $cancel.Location = New-Object System.Drawing.Point(150, 165); $cancel.Size = New-Object System.Drawing.Size(80, 32)
    $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $lab = New-Object System.Windows.Forms.Label
    $lab.Text = '64 秒内未选择则默认使用第一个设备。'; $lab.Location = New-Object System.Drawing.Point(250, 172); $lab.Size = New-Object System.Drawing.Size(200, 22)
    $script:pickerTimer = New-Object System.Windows.Forms.Timer
    $script:pickerTimer.Interval = 64000
    $script:pickerTimer.Add_Tick({ $script:pickerTimer.Stop(); $f.DialogResult = [System.Windows.Forms.DialogResult]::OK; $f.Close() })
    $f.Add_Shown({ $script:pickerTimer.Start() })
    $f.Add_FormClosed({ try { $script:pickerTimer.Stop(); $script:pickerTimer.Dispose() } catch {} })
    [void]$f.Controls.AddRange(@($lb, $ok, $cancel, $lab))
    $dr = $f.ShowDialog()
    if ($dr -eq [System.Windows.Forms.DialogResult]::OK -and $lb.SelectedIndex -ge 0) { $picked = $lb.SelectedIndex }
    $f.Dispose()
  } catch {}
  return $picked
}

function Resolve-MumuDevice {
  param($Cfg, [switch]$Ask, [switch]$NoSave)
  $devs = @(Get-MumuDevices -Cfg $Cfg)
  if ($devs.Count -eq 0) { return $null }
  $want = [string]$Cfg.MuMuDeviceIndex
  if ($want -ne '') {
    foreach ($d in $devs) { if ($d.Index -eq $want) { return $d } }
  }
  if ($devs.Count -eq 1) {
    $one = $devs[0]
    if (-not $NoSave) {
      Set-MonitorConfigValue -Key 'MuMuDeviceIndex' -Value ([string]$one.Index)
      Set-MonitorConfigValue -Key 'MuMuDeviceName' -Value ([string]$one.Name)
    }
    return $one
  }
  $chosen = $null
  if ($Ask) {
    $sel = Show-MumuDevicePicker -Devices $devs
    if ($null -ne $sel -and $sel -ge 0 -and $sel -lt $devs.Count) { $chosen = $devs[$sel] }
  }
  if (-not $chosen) { $chosen = $devs[0] }
  if (-not $NoSave) {
    Set-MonitorConfigValue -Key 'MuMuDeviceIndex' -Value ([string]$chosen.Index)
    Set-MonitorConfigValue -Key 'MuMuDeviceName' -Value ([string]$chosen.Name)
  }
  return $chosen
}

function Ensure-GameEmulator {
  param($Cfg, [switch]$Ask, [switch]$NoSave, [int]$TimeoutSeconds = 0)
  $ep = Find-GameAdb -Cfg $Cfg
  if ($ep) {
    return [pscustomobject]@{ Ok = $true; Started = $false; AlreadyRunning = $true; Endpoint = $ep; DeviceIndex = [string]$Cfg.MuMuDeviceIndex; DeviceName = [string]$Cfg.MuMuDeviceName; Error = '' }
  }
  $mm = [string]$Cfg.MuMuManager
  if (-not $mm -or -not (Test-Path -LiteralPath $mm)) {
    return [pscustomobject]@{ Ok = $false; Started = $false; AlreadyRunning = $false; Endpoint = $null; DeviceIndex = ''; DeviceName = ''; Error = 'mumu-manager-missing' }
  }
  $dev = Resolve-MumuDevice -Cfg $Cfg -Ask:$Ask -NoSave:$NoSave
  if (-not $dev) {
    return [pscustomobject]@{ Ok = $false; Started = $false; AlreadyRunning = $false; Endpoint = $null; DeviceIndex = ''; DeviceName = ''; Error = 'no-mumu-device' }
  }
  $started = $false
  if (-not $dev.Running) {
    try {
      $mainProcs = @(Get-Process -Name 'MuMuNxMain' -ErrorAction SilentlyContinue)
      if ($mainProcs.Count -eq 0) { $null = & $mm main launch 2>$null; Start-Sleep -Seconds 2 }
    } catch {}
    try { $null = & $mm control -v ([string]$dev.Index) launch 2>$null } catch {}
    $started = $true
  }
  $timeout = 180
  if ($TimeoutSeconds -gt 0) { $timeout = $TimeoutSeconds }
  elseif ($Cfg.EmulatorStartTimeoutSeconds -and [int]$Cfg.EmulatorStartTimeoutSeconds -gt 0) { $timeout = [int]$Cfg.EmulatorStartTimeoutSeconds }
  $deadline = (Get-Date).AddSeconds($timeout)
  while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 5
    $ep = Find-GameAdb -Cfg $Cfg
    if ($ep) {
      $boot = Invoke-GameAdb -Adb $ep.Adb -Addr $ep.Addr -AdbArgs @('shell', 'getprop', 'sys.boot_completed') -TimeoutSec 8
      if ($boot.ok -and $boot.out.Trim() -eq '1') {
        return [pscustomobject]@{ Ok = $true; Started = $started; AlreadyRunning = $false; Endpoint = $ep; DeviceIndex = [string]$dev.Index; DeviceName = [string]$dev.Name; Error = '' }
      }
    }
  }
  return [pscustomobject]@{ Ok = $false; Started = $started; AlreadyRunning = $false; Endpoint = $ep; DeviceIndex = [string]$dev.Index; DeviceName = [string]$dev.Name; Error = 'emulator-start-timeout' }
}

function Get-GameShotSize {
  param([string]$Path)
  try {
    Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue
    $bmp = [System.Drawing.Bitmap]::FromFile($Path)
    try { return @{ W = $bmp.Width; H = $bmp.Height } } finally { $bmp.Dispose() }
  } catch { return @{ W = 1920; H = 1080 } }
}

# ---------------- Windows OCR ----------------
function Initialize-GameOcr {
  if ($script:OcrReady) { return }
  Add-Type -AssemblyName System.Runtime.WindowsRuntime
  $null = [Windows.Storage.StorageFile, Windows.Storage, ContentType = WindowsRuntime]
  $null = [Windows.Media.Ocr.OcrEngine, Windows.Foundation, ContentType = WindowsRuntime]
  $null = [Windows.Graphics.Imaging.BitmapDecoder, Windows.Graphics.Imaging, ContentType = WindowsRuntime]
  $script:asTaskGeneric = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
      $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' })[0]
  $script:OcrEngine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromUserProfileLanguages()
  if (-not $script:OcrEngine) {
    try { $script:OcrEngine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage((New-Object Windows.Globalization.Language 'zh-Hans')) } catch {}
  }
  $script:OcrReady = $true
}

function Await-GameWinRt {
  param($Task, $ResultType)
  $m = $script:asTaskGeneric.MakeGenericMethod($ResultType)
  $net = $m.Invoke($null, @($Task))
  $net.Wait(-1) | Out-Null
  return $net.Result
}

function Get-GameOcrLines {
  param([string]$Path)
  Initialize-GameOcr
  if (-not $script:OcrEngine) { return @() }
  try {
    $file = Await-GameWinRt ([Windows.Storage.StorageFile]::GetFileFromPathAsync($Path)) ([Windows.Storage.StorageFile])
    $stream = Await-GameWinRt ($file.OpenAsync([Windows.Storage.FileAccessMode]::Read)) ([Windows.Storage.Streams.IRandomAccessStream])
    $decoder = Await-GameWinRt ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($stream)) ([Windows.Graphics.Imaging.BitmapDecoder])
    $bitmap = Await-GameWinRt ($decoder.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap])
    $result = Await-GameWinRt ($script:OcrEngine.RecognizeAsync($bitmap)) ([Windows.Media.Ocr.OcrResult])
    $out = @()
    foreach ($line in $result.Lines) {
      $minX = [double]::MaxValue; $minY = [double]::MaxValue; $maxX = 0.0; $maxY = 0.0
      foreach ($w in $line.Words) {
        $r = $w.BoundingRect
        if ($r.X -lt $minX) { $minX = $r.X }
        if ($r.Y -lt $minY) { $minY = $r.Y }
        if (($r.X + $r.Width) -gt $maxX) { $maxX = $r.X + $r.Width }
        if (($r.Y + $r.Height) -gt $maxY) { $maxY = $r.Y + $r.Height }
      }
      $cx = [int](($minX + $maxX) / 2); $cy = [int](($minY + $maxY) / 2)
      $out += [pscustomobject]@{ Text = $line.Text; X = [int]$minX; Y = [int]$minY; W = [int]($maxX - $minX); H = [int]($maxY - $minY); CX = $cx; CY = $cy }
    }
    try { $bitmap.Dispose() } catch {}
    try { $stream.Dispose() } catch {}
    return $out
  } catch {
    return @()
  }
}

function Get-GameNormText {
  param($Lines)
  $parts = @()
  foreach ($l in $Lines) { $parts += ([string]$l.Text).Replace(' ', '').Replace('　', '') }
  return ($parts -join ' ')
}

function Get-GameOcrFromImage {
  param([string]$Path)
  $lines = Get-GameOcrLines -Path $Path
  $norm = Get-GameNormText $lines
  return @{ Image = $Path; Lines = $lines; Norm = $norm }
}

function Get-GameStateFromText {
  param([string]$Norm)
  if (-not $Norm) { return 'unknown' }
  if ($Norm -match '是否确认退出游戏') { return 'exitconfirm' }
  if ($Norm -match '隐私政策' -and ($Norm -match '同意' -or $Norm -match '拒绝')) { return 'biliPolicy' }
  if ($Norm -match '正在获取更新' -or $Norm -match '正在检查资源完整性' -or $Norm -match '正在下载' -or $Norm -match '资源检查') { return 'loading' }
  if ($Norm -match '罗德岛基建' -and $Norm -match '是否确认') { return 'baseconfirm' }
  if ($Norm -match '开始探索' -or $Norm -match 'EXPLOR') { return 'themehome' }
  if ($Norm -match '进入主题' -or $Norm -match '进入主題' -or $Norm -match '主題已全額收錄' -or $Norm -match '主题已全额收录') { return 'islist' }
  if ($Norm -match '角色管理' -or $Norm -match '采购中心' -or $Norm -match '干员寻访' -or $Norm -match '公开招募' -or ($Norm -match '终端' -and $Norm -match '招募') -or ($Norm -match '编队' -and $Norm -match '任务')) { return 'mainmenu' }
  if ($Norm -match '集成战略' -and $Norm -match '生息演算') { return 'longterm' }
  if ($Norm -match '长期探索') { return 'longterm' }
  if ($Norm -match '作战已结束' -or $Norm -match '前往上一次作战') { return 'terminal' }
  if ($Norm -match 'START' -or $Norm -match '点击屏幕') { return 'title' }
  return 'unknown'
}

function Get-GameScreenState {
  param($Opts, [string]$Tag = 'state')
  $shot = Join-Path (Get-GameShotDir $Opts.Cfg) ("game_$Tag.png")
  $ok = Save-GameShot -Adb $Opts.Adb -Addr $Opts.Addr -Path $shot
  if (-not $ok) { return @{ Ok = $false; State = 'noshot'; Lines = @(); Norm = ''; Image = $shot; W = 1920; H = 1080 } }
  $sz = Get-GameShotSize $shot
  $ocr = Get-GameOcrFromImage $shot
  $st = Get-GameStateFromText $ocr.Norm
  return @{ Ok = $true; State = $st; Lines = $ocr.Lines; Norm = $ocr.Norm; Image = $shot; W = $sz.W; H = $sz.H }
}

function Invoke-GameTap {
  param($Opts, [int]$X, [int]$Y)
  $r = Invoke-GameAdb -Adb $Opts.Adb -Addr $Opts.Addr -AdbArgs @('shell', 'input', 'tap', [string]$X, [string]$Y) -TimeoutSec 12
  Write-GameLog $Opts.Cfg ("tap ({0},{1}) ok={2}" -f $X, $Y, $r.ok)
  return $r.ok
}

function Invoke-GameSwipe {
  param($Opts, [int]$X1, [int]$Y1, [int]$X2, [int]$Y2, [int]$Ms = 400)
  $r = Invoke-GameAdb -Adb $Opts.Adb -Addr $Opts.Addr -AdbArgs @('shell', 'input', 'swipe', [string]$X1, [string]$Y1, [string]$X2, [string]$Y2, [string]$Ms) -TimeoutSec 15
  Write-GameLog $Opts.Cfg ("swipe ({0},{1})->({2},{3}) ok={4}" -f $X1, $Y1, $X2, $Y2, $r.ok)
  return $r.ok
}

function Invoke-GameKeyEvent {
  param($Opts, [int]$KeyCode = 4)
  $r = Invoke-GameAdb -Adb $Opts.Adb -Addr $Opts.Addr -AdbArgs @('shell', 'input', 'keyevent', [string]$KeyCode) -TimeoutSec 12
  return $r.ok
}

# ---------------- 模拟器窗口 / ESC ----------------
if (-not ('MaaGameWin' -as [type])) {
  Add-Type @'
using System; using System.Runtime.InteropServices; using System.Text;
public class MaaGameWin {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint a, uint b, bool f);
  [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
  [DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
  public static IntPtr Find(string match) {
    IntPtr found = IntPtr.Zero;
    EnumWindows((h, l) => {
      if (IsWindowVisible(h)) {
        var sb = new StringBuilder(256); GetWindowText(h, sb, 256);
        if (sb.ToString().IndexOf(match, StringComparison.OrdinalIgnoreCase) >= 0) { found = h; return false; }
      }
      return true;
    }, IntPtr.Zero);
    return found;
  }
  public static void Focus(IntPtr h) {
    if (h == IntPtr.Zero) return;
    if (IsIconic(h)) ShowWindow(h, 9);
    keybd_event(0x12, 0, 0, UIntPtr.Zero); keybd_event(0x12, 0, 2, UIntPtr.Zero);
    uint fgPid; GetWindowThreadProcessId(GetForegroundWindow(), out fgPid);
    uint cur = GetCurrentThreadId();
    AttachThreadInput(cur, fgPid, true);
    ShowWindow(h, 6); System.Threading.Thread.Sleep(120);
    ShowWindow(h, 9); SetForegroundWindow(h);
    AttachThreadInput(cur, fgPid, false);
    System.Threading.Thread.Sleep(250); SetForegroundWindow(h);
    System.Threading.Thread.Sleep(250);
  }
  public static void Esc() {
    keybd_event(0x1B, 0, 0, UIntPtr.Zero);
    System.Threading.Thread.Sleep(60);
    keybd_event(0x1B, 0, 2, UIntPtr.Zero);
  }
}
'@
}

function Send-GameEsc {
  param($Opts)
  try {
    $match = [string]$Opts.Cfg.GameWindowMatch
    if (-not $match) { $match = '安卓设备' }
    $h = [MaaGameWin]::Find($match)
    if ($h -eq [IntPtr]::Zero) {
      Write-GameLog $Opts.Cfg ("ESC: window not found (match=$match), fallback keyevent BACK")
      return (Invoke-GameKeyEvent -Opts $Opts -KeyCode 4)
    }
    [MaaGameWin]::Focus($h)
    [MaaGameWin]::Esc()
    Write-GameLog $Opts.Cfg 'ESC sent to emulator window'
    return $true
  } catch {
    Write-GameLog $Opts.Cfg ('ESC failed: ' + $_.Exception.Message)
    return $false
  }
}

# ---------------- 主菜单保障 ----------------
function Invoke-GameAgreeBiliPolicy {
  param($Opts, $Sc)
  $btn = $null
  foreach ($l in $Sc.Lines) {
    $n = ([string]$l.Text).Replace(' ', '')
    if ($n -match '^同意$' -or $n -match '同意$') { $btn = $l; if ($n -eq '同意') { break } }
  }
  if (-not $btn) { return $false }
  $bx = [int]$btn.CX; $by = [int]$btn.CY
  [void](Invoke-GameTap -Opts $Opts -X $bx -Y $by)
  Write-GameLog $Opts.Cfg ("bilibili privacy policy: tapped 同意 at (" + $bx + "," + $by + ")")
  Start-Sleep -Milliseconds 1500
  return $true
}

function Invoke-GameToMainMenu {
  param($Opts, [int]$MaxSteps = 10, [switch]$StopOnUnknown)
  for ($i = 0; $i -lt $MaxSteps; $i++) {
    $sc = Get-GameScreenState -Opts $Opts -Tag ('nav' + $i)
    $st = $sc.State
    Write-GameLog $Opts.Cfg ("nav step " + $i + " state=" + $st + " W=" + $sc.W + " H=" + $sc.H)
    if ($st -eq 'mainmenu') { return @{ Ok = $true; State = $st; Screen = $sc } }
    if ($st -eq 'exitconfirm') {
      # 左侧黑底 X = 取消
      $x = [int]($sc.W * 0.345); $y = [int]($sc.H * 0.69)
      [void](Invoke-GameTap -Opts $Opts -X $x -Y $y)
      Start-Sleep -Milliseconds 900
      continue
    }
    if ($st -eq 'baseconfirm') {
      # 右侧红底 √ = 确认离开基建
      $x = [int]($sc.W * 0.672); $y = [int]($sc.H * 0.69)
      [void](Invoke-GameTap -Opts $Opts -X $x -Y $y)
      Start-Sleep -Milliseconds 1200
      continue
    }
    if ($st -eq 'biliPolicy') {
      if (Invoke-GameAgreeBiliPolicy -Opts $Opts -Sc $sc) { continue }
      Start-Sleep -Milliseconds 1200
      continue
    }
    if ($st -eq 'loading') {
      Start-Sleep -Milliseconds 3000
      continue
    }
    if ($st -eq 'title') {
      Start-Sleep -Milliseconds 1500
      continue
    }
    # 只读恢复模式只允许明确无害的过渡页。集成战略地图/主题页可能被 OCR 误归类，不能猜 BACK。
    if ($StopOnUnknown) { return @{ Ok = $false; State = $st; BlockedBack = $true; Screen = $sc } }
    if ($st -eq 'islist' -or $st -eq 'themehome' -or $st -eq 'longterm' -or $st -eq 'terminal') {
      # 按一次返回
      [void](Invoke-GameKeyEvent -Opts $Opts -KeyCode 4)
      Start-Sleep -Milliseconds 1100
      continue
    }
    # 未知界面可能是肉鸽战斗地图。恢复流程只允许处理明确识别的前台状态，不能靠 ESC 盲退。
    if ($StopOnUnknown) { return @{ Ok = $false; State = 'unknown'; StoppedUnknown = $true; Screen = $sc } }
    # 普通的一键启动仍可尝试 ESC（模拟器前台键盘），失败则 keyevent BACK
    $sent = Send-GameEsc -Opts $Opts
    Start-Sleep -Milliseconds 1300
    if (-not $sent) { [void](Invoke-GameKeyEvent -Opts $Opts -KeyCode 4); Start-Sleep -Milliseconds 1000 }
  }
  # 最后再判一次
  $sc = Get-GameScreenState -Opts $Opts -Tag 'navfinal'
  return @{ Ok = ($sc.State -eq 'mainmenu'); State = $sc.State; Screen = $sc }
}

# ---------------- 集成战略主题扫描 ----------------
# ---------------- 主题决策 ----------------
# ---------------- MAA 配置读写 ----------------
function Get-MaaGuiConfigPath {
  param($Cfg)
  $exeDir = Split-Path -Parent ([string]$Cfg.MaaExe)
  return (Join-Path $exeDir 'config\gui.new.json')
}

function Read-MaaGuiConfig {
  param([string]$Path)
  if (-not (Test-Path -LiteralPath $Path)) { return $null }
  try { return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Get-ActiveMaaQueue {
  param($MaaConfig)
  try {
    $cur = [string]$MaaConfig.Current
    if (-not $cur) { $cur = 'Default' }
    $conf = $MaaConfig.Configurations.PSObject.Properties[$cur].Value
    if (-not $conf) { $conf = $MaaConfig.Configurations.Default }
    return $conf.TaskQueue
  } catch { return $null }
}

function Get-ActiveRoguelikeTask {
  param($TaskQueue)
  $rl = @($TaskQueue | Where-Object { ([string]$_.TaskType) -eq 'Roguelike' })
  if ($rl.Count -eq 0) { return $null }
  $en = @($rl | Where-Object { [bool]$_.IsEnable })
  if ($en.Count -gt 0) { return $en[$en.Count - 1] }
  return $rl[$rl.Count - 1]
}

# ---------------- MAA“开始唤醒”任务状态与安全修改 ----------------
function Test-MaaStartUpTask {
  param($Task)
  if ($null -eq $Task) { return $false }
  if ([string]$Task.TaskType -eq 'StartUp') { return $true }
  # 兼容旧版/测试数据中只带 JSON 类型判别字段的情况。
  $typeProp = $Task.PSObject.Properties['$type']
  return [bool]($typeProp -and ([string]$typeProp.Value -eq 'StartUpTask'))
}

function Get-MaaTaskEffectiveEnable {
  param($MaaConfig, $Task)
  $prop = $Task.PSObject.Properties['IsEnable']
  if ($null -eq $prop -or $null -eq $prop.Value) {
    # 与 MAA IsTaskEnable 一致：IsEnable 为 null 时受此全局开关影响。
    $invert = $false
    if ($MaaConfig.PSObject.Properties['Gui'] -and $MaaConfig.Gui) {
      $invProp = $MaaConfig.Gui.PSObject.Properties['MainTasksInvertNullFunction']
      if ($invProp) { $invert = [bool]$invProp.Value }
    }
    return (-not $invert)
  }
  return [bool]$prop.Value
}

function Get-MaaStartUpSnapshot {
  param($MaaConfig, [string]$ConfigPath = '')
  $snap = [pscustomobject]@{
    Ok = $false; State = 'unavailable'; Enabled = $null; Text = '无法定位当前 MAA 任务队列';
    ConfigPath = $ConfigPath; Profile = ''; TaskCount = 0; EnabledCount = 0
  }
  if (-not $MaaConfig) { $snap.Text = '无法读取 MAA 配置 gui.new.json'; return $snap }
  try {
    $profile = ([string]$MaaConfig.Current).Trim()
    if (-not $profile) { $profile = 'Default' }
    $conf = $null
    if ($MaaConfig.PSObject.Properties['Configurations'] -and $MaaConfig.Configurations) {
      $confProp = $MaaConfig.Configurations.PSObject.Properties[$profile]
      if ($confProp) { $conf = $confProp.Value }
      if (-not $conf) {
        $confProp = $MaaConfig.Configurations.PSObject.Properties['Default']
        if ($confProp) { $conf = $confProp.Value; $profile = 'Default' }
      }
    }
    if (-not $conf) { return $snap }
    $snap.Profile = $profile
    $tasks = @($conf.TaskQueue | Where-Object { $null -ne $_ -and (Test-MaaStartUpTask $_) })
    $snap.Ok = $true
    $snap.TaskCount = $tasks.Count
    if ($tasks.Count -eq 0) {
      $snap.State = 'missing'; $snap.Text = '未找到“开始唤醒”任务'
      return $snap
    }
    $enabledCount = 0
    foreach ($t in $tasks) { if (Get-MaaTaskEffectiveEnable -MaaConfig $MaaConfig -Task $t) { $enabledCount++ } }
    $snap.EnabledCount = $enabledCount
    if ($enabledCount -eq $tasks.Count) {
      $snap.State = 'enabled'; $snap.Enabled = $true
      $snap.Text = '已启用'; if ($tasks.Count -gt 1) { $snap.Text = '已启用（' + $enabledCount + '/' + $tasks.Count + ' 个任务）' }
    } elseif ($enabledCount -eq 0) {
      $snap.State = 'disabled'; $snap.Enabled = $false
      $snap.Text = '未启用'; if ($tasks.Count -gt 1) { $snap.Text = '未启用（0/' + $tasks.Count + ' 个任务）' }
    } else {
      $snap.State = 'partial'; $snap.Enabled = $null
      $snap.Text = '部分启用（' + $enabledCount + '/' + $tasks.Count + ' 个任务）'
    }
  } catch {
    $snap.Ok = $false; $snap.State = 'error'; $snap.Enabled = $null
    $snap.Text = '检测“开始唤醒”任务异常：' + $_.Exception.Message
  }
  return $snap
}

function Get-MaaStartUpTaskState {
  param($Cfg)
  $path = ''
  try { $path = Get-MaaGuiConfigPath $Cfg } catch {}
  if (-not $path) {
    return [pscustomobject]@{
      Ok = $false; State = 'unreadable'; Enabled = $null; Text = '无法确定 MAA 配置路径';
      ConfigPath = ''; Profile = ''; TaskCount = 0; EnabledCount = 0
    }
  }
  $j = Read-MaaGuiConfig -Path $path
  if (-not $j) {
    return [pscustomobject]@{
      Ok = $false; State = 'unreadable'; Enabled = $null; Text = '无法读取 MAA 配置 gui.new.json（文件不存在或不是有效 JSON）';
      ConfigPath = $path; Profile = ''; TaskCount = 0; EnabledCount = 0
    }
  }
  return (Get-MaaStartUpSnapshot -MaaConfig $j -ConfigPath $path)
}

function Get-MaaStartUpConfigReport {
  param($Cfg)
  $state = Get-MaaStartUpTaskState -Cfg $Cfg
  $line = 'MAA“开始唤醒”任务：' + $state.Text
  if ($state.Profile) { $line += '（当前配置档案：' + $state.Profile + '）' }
  return @($line)
}

function Set-MaaStartUpTaskConfig {
  param($Cfg, [bool]$Enabled)
  $res = [pscustomobject]@{
    Ok = $false; Changed = $false; Enabled = $Enabled; PreviousState = ''; NewState = '';
    Message = ''; ConfigPath = ''; BackupPath = ''
  }
  $tmp = ''
  try {
    $before = Get-MaaStartUpTaskState -Cfg $Cfg
    $path = [string]$before.ConfigPath
    $res.ConfigPath = $path; $res.PreviousState = $before.State
    if (-not $before.Ok) { $res.Message = '无法修改开始唤醒任务：' + $before.Text + '。'; return $res }
    if ($before.State -eq 'missing') { $res.Message = '当前 MAA 任务队列没有“开始唤醒”任务，无法单独修改其状态。'; return $res }
    $wantState = 'disabled'; $wantText = '未启用'
    if ($Enabled) { $wantState = 'enabled'; $wantText = '已启用' }
    if ($before.State -eq $wantState) {
      $res.Ok = $true; $res.NewState = $before.State; $res.Message = '“开始唤醒”任务已处于' + $wantText + '状态，无需修改。'
      return $res
    }
    $j = Read-MaaGuiConfig -Path $path
    if (-not $j) { $res.Message = '重新读取 gui.new.json 失败，未修改配置。'; return $res }
    $profile = $before.Profile
    $conf = $null
    if ($j.PSObject.Properties['Configurations'] -and $j.Configurations) {
      $confProp = $j.Configurations.PSObject.Properties[$profile]
      if ($confProp) { $conf = $confProp.Value }
    }
    if (-not $conf) { $res.Message = '重新定位当前 MAA 任务队列失败，未修改配置。'; return $res }
    $tasks = @($conf.TaskQueue | Where-Object { $null -ne $_ -and (Test-MaaStartUpTask $_) })
    if ($tasks.Count -eq 0) { $res.Message = '当前 MAA 任务队列没有“开始唤醒”任务，未修改配置。'; return $res }
    foreach ($t in $tasks) { $t.IsEnable = $Enabled }

    $json = $j | ConvertTo-Json -Depth 100
    $backup = $path + '.bak'
    $tmp = $path + '.monitor.tmp'
    Copy-Item -LiteralPath $path -Destination $backup -Force -ErrorAction Stop
    $res.BackupPath = $backup
    [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding($false)))

    $check = Read-MaaGuiConfig -Path $tmp
    if (-not $check) { throw '临时配置文件不是有效 JSON' }
    $checkTasks = @($check.Configurations.PSObject.Properties[$profile].Value.TaskQueue | Where-Object { $null -ne $_ -and (Test-MaaStartUpTask $_) })
    if ($checkTasks.Count -ne $tasks.Count) { throw '临时配置中的开始唤醒任务数量不一致' }
    foreach ($t in $checkTasks) {
      if ((Get-MaaTaskEffectiveEnable -MaaConfig $check -Task $t) -ne $Enabled) { throw '临时配置的开始唤醒状态校验失败' }
    }

    $replaced = $false
    try {
      [IO.File]::Replace($tmp, $path, $null)
      $replaced = $true
    } catch {
      Copy-Item -LiteralPath $tmp -Destination $path -Force -ErrorAction Stop
      $replaced = $true
    }
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    $after = Get-MaaStartUpTaskState -Cfg $Cfg
    $res.NewState = $after.State
    if (-not $after.Ok -or $after.State -ne $wantState) {
      if ($replaced) { Copy-Item -LiteralPath $backup -Destination $path -Force -ErrorAction SilentlyContinue }
      throw '写入后的开始唤醒状态校验失败，已尝试恢复原配置备份'
    }
    $res.Ok = $true; $res.Changed = $true
    $res.Message = '已修改并校验“开始唤醒”任务状态：' + $before.Text + ' → ' + $after.Text + '。'
    return $res
  } catch {
    if ($tmp -and (Test-Path -LiteralPath $tmp)) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    $res.Ok = $false; $res.Changed = $false
    $res.Message = $_.Exception.Message
    return $res
  }
}

function Set-MaaStartUpTaskEnabled {
  param($Cfg, [bool]$Enabled)
  $res = [pscustomobject]@{
    Ok = $false; Changed = $false; Enabled = $Enabled; BeforeState = ''; AfterState = '';
    WasRunning = $false; RestartAttempted = $false; Restarted = $false;
    Message = ''; ConfigPath = ''; BackupPath = ''
  }
  try {
    $before = Get-MaaStartUpTaskState -Cfg $Cfg
    $res.BeforeState = $before.State; $res.AfterState = $before.State; $res.ConfigPath = $before.ConfigPath
    if (-not $before.Ok) { $res.Message = '无法修改开始唤醒任务：' + $before.Text + '。'; return $res }
    if ($before.State -eq 'missing') { $res.Message = '当前 MAA 任务队列没有“开始唤醒”任务，无法单独修改其状态。'; return $res }
    $wantState = 'disabled'; $wantText = '未启用'
    if ($Enabled) { $wantState = 'enabled'; $wantText = '已启用' }
    if ($before.State -eq $wantState) {
      $res.Ok = $true; $res.Message = '“开始唤醒”任务已处于' + $wantText + '状态，未修改配置，也未操作 MAA。'
      return $res
    }

    $name = [string]$Cfg.MaaProcessName
    if (-not $name) { $name = 'MAA' }
    $procs = @(Get-Process -Name $name -ErrorAction SilentlyContinue)
    if ($procs.Count -gt 0) {
      $res.WasRunning = $true
      try { Stop-GameMaa -Cfg $Cfg } catch {}
      $left = @(Get-Process -Name $name -ErrorAction SilentlyContinue)
      if ($left.Count -gt 0) {
        $res.Message = '无法停止正在运行的 MAA（可能有其他实例或权限不足），未修改配置。'
        return $res
      }
    }

    $edit = Set-MaaStartUpTaskConfig -Cfg $Cfg -Enabled $Enabled
    $res.BackupPath = [string]$edit.BackupPath
    $res.AfterState = [string]$edit.NewState
    if (-not $edit.Ok) {
      $res.Message = [string]$edit.Message
      if ($res.WasRunning) { $res.Message += ' MAA 当前已停止，请手动启动 MAA。' }
      return $res
    }
    $res.Ok = $true; $res.Changed = [bool]$edit.Changed
    if ($res.WasRunning) {
      $res.RestartAttempted = $true
      try { $null = Start-GameMaa -Cfg $Cfg } catch {}
      $now = @(Get-Process -Name $name -ErrorAction SilentlyContinue)
      if ($now.Count -gt 0) {
        $res.Restarted = $true
        $res.Message = [string]$edit.Message + ' 已重启 MAA 使新配置生效。'
      } else {
        $res.Message = [string]$edit.Message + ' 但自动重启 MAA 未成功，请手动启动 MAA。'
      }
    } else {
      $res.Message = [string]$edit.Message + ' MAA 当前未运行，未启动 MAA。'
    }
    return $res
  } catch {
    $res.Ok = $false; $res.Changed = $false
    $res.Message = '修改开始唤醒任务异常：' + $_.Exception.Message
    return $res
  }
}

# 状态文件（用于每日启动检查 & 通关记录）
# ---------------- 每日首次打开（04:00 日界）与 MAA 任务计划 ----------------
# ---------------- 启动 MAA / 点击 Link Start ----------------
function Get-GameMaaProc {
  param($Cfg)
  $name = [string]$Cfg.MaaProcessName
  if (-not $name) { $name = 'MAA' }
  $list = @(Get-Process -Name $name -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 })
  if ($list.Count -gt 0) { return $list[0] }
  return $null
}

function Start-GameMaa {
  param($Cfg)
  $proc = Get-GameMaaProc $Cfg
  if ($proc) { return $proc }
  try { Start-Process -FilePath ([string]$Cfg.MaaExe) | Out-Null } catch { return $null }
  for ($i = 0; $i -lt 60; $i++) {
    Start-Sleep -Seconds 1
    $proc = Get-GameMaaProc $Cfg
    if ($proc) { break }
  }
  if ($proc) { Start-Sleep -Seconds 12 }
  return $proc
}

function Stop-GameMaa {
  param($Cfg)
  $name = [string]$Cfg.MaaProcessName
  if (-not $name) { $name = 'MAA' }
  Get-Process -Name $name -ErrorAction SilentlyContinue | ForEach-Object {
    try { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } catch {}
  }
  Start-Sleep -Seconds 3
}

function Invoke-GameLinkStart {
  param($Cfg)
  $tc = Join-Path $script:GameHelperDir 'takeover_click.ps1'
  try {
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $tc, '-ProcessName', [string]$Cfg.MaaProcessName) -WindowStyle Hidden -PassThru
    [void]$p.WaitForExit(20000)
    return ($p.ExitCode -eq 0)
  } catch { return $false }
}

# ---------------- 肉鸽主题读取（用于报告） ----------------
function Get-MaaCurrentRoguelikeTheme {
  param($Cfg)
  try {
    $j = Read-MaaGuiConfig -Path (Get-MaaGuiConfigPath $Cfg)
    if (-not $j) { return '' }
    $rl = Get-ActiveRoguelikeTask (Get-ActiveMaaQueue $j)
    if ($rl) { return [string]$rl.Theme }
  } catch {}
  return ''
}

# ---------------- 通关记录（肉鸽结算） ----------------
function Get-GameDisplayThemeName {
  param([string]$Key)
  foreach ($m in $script:ThemeMeta) { if ($m.Key -eq $Key) { return ($m.Name + '（' + $m.LevelName + '）') } }
  if (-not $Key) { return '（未设置）' }
  return $Key
}

# ---------------- 进入集成战略新主题/分队解锁检查（简化：暂不自动点击开启，仅做可选检查） ----------------

# ---------------- MAA 配置只读报告 ----------------
function Get-MaaRoguelikeConfigReport {
  param($Cfg)
  $out = @()
  try {
    $out += Get-MaaStartUpConfigReport -Cfg $Cfg
    $j = Read-MaaGuiConfig -Path (Get-MaaGuiConfigPath $Cfg)
    if (-not $j) { $out += 'MAA自动肉鸽配置: 无法读取 gui.new.json'; return $out }
    $tq = Get-ActiveMaaQueue $j
    $rl = Get-ActiveRoguelikeTask $tq
    if (-not $rl) { $out += 'MAA自动肉鸽配置: 未找到自动肉鸽任务'; return $out }
    $themeName = Get-GameDisplayThemeName ([string]$rl.Theme)
    $diffText = 'MAX'
    if ([string]$rl.Difficulty -ne '2147483647') { $diffText = [string]$rl.Difficulty }
    $modeText = Get-MaaModeDisplayName ([string]$rl.Mode)
    $opers = @()
    if ($rl.StartingOpers) { foreach ($o in $rl.StartingOpers) { if ($o.Name) { $opers += [string]$o.Name } } }
    $out += '当前 MAA 自动肉鸽配置（只读）：'
    $out += '  肉鸽主题：' + $themeName
    $out += '  难度：' + $diffText
    $out += '  策略：' + $modeText
    $out += '  开局分队：' + [string]$rl.Squad
    $out += '  开局职业组：' + [string]$rl.Roles
    $out += '  开局干员：' + $(if ($opers.Count -gt 0) { ($opers -join '、') } else { '（未设置）' })
    $out += '  任务启用：' + $(if ([bool]$rl.IsEnable) { '已启用' } else { '未启用' })
    $out += '  满级停止：' + $(if ([bool]$rl.StopWhenLevelMax) { '开启' } else { '关闭' })
  } catch { $out += 'MAA配置读取异常: ' + $_.Exception.Message }
  return $out
}

# ---------------- 开局分队解锁检测（只读 OCR） ----------------
function Get-GameSquadInfoFromLines {
  param($Lines, [int]$W = 1920, [int]$H = 1080)
  $res = @{ Detected = $false; IsSquadScreen = $false; Squads = @(); Unlocked = @(); Locked = @(); Title = '' }
  if (-not $Lines -or $Lines.Count -eq 0) { return $res }
  $sx = $W / 1920.0; $sy = $H / 1080.0
  $names = @()
  foreach ($l in $Lines) {
    $n = ([string]$l.Text) -replace '\s','' -replace '占戈','战' -replace '戰','战' -replace '術','术'
    if ($n -match '选择分队|選擇分隊') { $res.IsSquadScreen = $true; $res.Title = $n }
    if ($n -match '分队$' -and $n -notmatch '选择分队|選擇分隊' -and $n.Length -le 14) {
      $names += [pscustomobject]@{ Name = $n; CX = [int]$l.CX; CY = [int]$l.CY }
    }
  }
  foreach ($nm in $names) {
    $locked = $false
    foreach ($l in $Lines) {
      $ln = ([string]$l.Text) -replace '\s',''
      if ($ln -match '条件|解锁|解鎖') {
        $dx = [Math]::Abs([int]$l.CX - $nm.CX)
        $dy = [int]$l.CY - $nm.CY
        if (($dx -lt (170 * $sx)) -and ($dy -gt (15 * $sy)) -and ($dy -lt (160 * $sy))) { $locked = $true; break }
      }
    }
    if ($res.Squads | Where-Object { $_.Name -eq $nm.Name }) { continue }
    $res.Squads += [pscustomobject]@{ Name = $nm.Name; Locked = $locked }
    if ($locked) { if ($res.Locked -notcontains $nm.Name) { $res.Locked += $nm.Name } }
    else { if ($res.Unlocked -notcontains $nm.Name) { $res.Unlocked += $nm.Name } }
  }
  $res.Detected = [bool]($res.IsSquadScreen -or $res.Squads.Count -gt 0)
  return $res
}

function Invoke-GameSquadUnlockScan {
  param($Opts, [int]$MaxPages = 4)
  $res = @{ Ok = $false; Reason = ''; Squads = @(); Unlocked = @(); Locked = @(); Images = @(); Title = '' }
  try {
    $sc = Get-GameScreenState -Opts $Opts -Tag 'squad-scan0'
    if (-not $sc.Ok) { $res.Reason = 'screenshot failed'; return $res }
    $res.Images += $sc.Image
    $info = Get-GameSquadInfoFromLines -Lines $sc.Lines -W $sc.W -H $sc.H
    $res.Title = $info.Title
    if (-not ($info.IsSquadScreen -or $info.Squads.Count -gt 0)) { $res.Reason = 'not on squad select screen'; return $res }
    # 先滑回最左（第一页），确保能扫到全部分队
    for ($rw = 0; $rw -lt 3; $rw++) {
      $before = @($info.Squads | ForEach-Object { $_.Name }) -join '|'
      [void](Invoke-GameSwipe -Opts $Opts -X1 ([int]($sc.W * 0.13)) -Y1 ([int]($sc.H * 0.55)) -X2 ([int]($sc.W * 0.86)) -Y2 ([int]($sc.H * 0.55)) -Ms 400)
      Start-Sleep -Milliseconds 1400
      $scR = Get-GameScreenState -Opts $Opts -Tag ('squad-rewind' + $rw)
      if (-not $scR.Ok) { break }
      $infoR = Get-GameSquadInfoFromLines -Lines $scR.Lines -W $scR.W -H $scR.H
      if (-not ($infoR.IsSquadScreen -or $infoR.Squads.Count -gt 0)) { break }
      $after = @($infoR.Squads | ForEach-Object { $_.Name }) -join '|'
      $res.Images += $scR.Image
      $info = $infoR
      if ($after -eq $before) { break }
    }
    $seen = @{}
    foreach ($s in $info.Squads) { $seen[$s.Name] = $s.Locked; }
    $prevNames = @($info.Squads | ForEach-Object { $_.Name })
    for ($page = 1; $page -lt $MaxPages; $page++) {
      [void](Invoke-GameSwipe -Opts $Opts -X1 ([int]($sc.W * 0.86)) -Y1 ([int]($sc.H * 0.55)) -X2 ([int]($sc.W * 0.13)) -Y2 ([int]($sc.H * 0.55)) -Ms 400)
      Start-Sleep -Milliseconds 1400
      $sc2 = Get-GameScreenState -Opts $Opts -Tag ('squad-scan' + $page)
      if (-not $sc2.Ok) { break }
      $res.Images += $sc2.Image
      $info2 = Get-GameSquadInfoFromLines -Lines $sc2.Lines -W $sc2.W -H $sc2.H
      if (-not ($info2.IsSquadScreen -or $info2.Squads.Count -gt 0)) { break }
      $newCount = 0
      foreach ($s in $info2.Squads) {
        if (-not $seen.ContainsKey($s.Name)) { $seen[$s.Name] = $s.Locked; $newCount++ }
      }
      if ($newCount -eq 0) { break }
    }
    foreach ($k in $seen.Keys) {
      $res.Squads += [pscustomobject]@{ Name = $k; Locked = [bool]$seen[$k] }
      if ($seen[$k]) { if ($res.Locked -notcontains $k) { $res.Locked += $k } }
      else { if ($res.Unlocked -notcontains $k) { $res.Unlocked += $k } }
    }
    $res.Ok = $true
    return $res
  } catch {
    $res.Reason = $_.Exception.Message
    return $res
  }
}

function Get-LatestMaaRoguelikeShotInfo {
  param($Cfg, [int]$MaxAgeMinutes = 15)
  try {
    $dir = Join-Path (Split-Path -Parent ([string]$Cfg.MaaExe)) 'debug\roguelike'
    if (-not (Test-Path -LiteralPath $dir)) { return $null }
    $f = @(Get-ChildItem -LiteralPath $dir -Filter '*_raw.png' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)[0]
    if (-not $f) { return $null }
    if (((Get-Date) - $f.LastWriteTime).TotalMinutes -gt $MaxAgeMinutes) { return $null }
    $ocr = Get-GameOcrFromImage $f.FullName
    $sz = Get-GameShotSize $f.FullName
    $info = Get-GameSquadInfoFromLines -Lines $ocr.Lines -W $sz.W -H $sz.H
    return @{ Path = $f.FullName; Time = $f.LastWriteTime; Lines = $ocr.Lines; Norm = $ocr.Norm; W = $sz.W; H = $sz.H; Info = $info }
  } catch { return $null }
}

# ---------------- 肉鸽满级停止证据（只读 asst.log） ----------------
function Get-MaaMaxLevelEvidence {
  param($Cfg, [int]$WindowMinutes = 20)
  $res = @{ MaxLevel = $false; Reason = ''; Lines = @(); Cutoff = '' }
  try {
    $path = [string]$Cfg.AsstLog
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { $res.Reason = 'asst.log 不存在'; return $res }
    $text = ''
    $fs = [System.IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
    try {
      $len = $fs.Length
      $start = [Math]::Max(0, $len - 1500000)
      [void]$fs.Seek($start, 'Begin')
      $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
      $text = $sr.ReadToEnd(); $sr.Dispose()
    } finally { $fs.Dispose() }
    $cut = (Get-Date).AddMinutes(-1 * [Math]::Abs($WindowMinutes)).ToString('yyyy-MM-dd HH:mm:ss')
    $res.Cutoff = $cut
    $hasMaxText = $false; $hasCheck = $false
    $lines = @()
    foreach ($line in ($text -split "`r?`n")) {
      if ($line -notmatch '^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})') { continue }
      $ts = $Matches[1]
      if ($ts -lt $cut) { continue }
      if ($line -match '记录归档达到上限') {
        $hasMaxText = $true
        if ($lines.Count -lt 12) { $lines += $line }
      } elseif ($line -match 'RoguelikeLevelTaskPlugin|CheckLevelMax') {
        $hasCheck = $true
        if ($lines.Count -lt 12) { $lines += $line }
      }
    }
    $res.Lines = $lines
    if ($hasMaxText -and $hasCheck) { $res.MaxLevel = $true; $res.Reason = 'OCR 达到上限 + 检查插件' }
    elseif ($hasMaxText) { $res.Reason = '仅见达到上限文本，缺少检查任务证据' }
    elseif ($hasCheck) { $res.Reason = '仅见检查任务，未见达到上限文本' }
    else { $res.Reason = '无满级证据' }
  } catch { $res.Reason = $_.Exception.Message }
  return $res
}

# ---------------- 邮件配置命令：肉鸽主题/开局分队 ----------------
function Resolve-MaaThemeInput {
  param([string]$Text)
  if (-not $Text) { return $null }
  $t = ([string]$Text).Trim()
  if (-not $t) { return $null }
  foreach ($m in $script:ThemeMeta) {
    if ($t -ieq $m.Key -or $t -ieq $m.Name -or $t -ieq $m.LevelName) { return $m }
  }
  foreach ($m in $script:ThemeMeta) {
    if ($t -like "*$($m.Name)*" -or $t -like "*$($m.LevelName)*") { return $m }
  }
  return $null
}

function Get-MaaModeDisplayName {
  param([string]$Mode)
  $m = [string]$Mode
  switch -Regex ($m) {
    '^Exp$' { return '刷等级（Exp）' }
    '^Exploration$' { return '刷深入调查（Exploration）' }
    '^Investment$' { return '刷源石锭（Investment）' }
    '^Collectible$' { return '刷开局（Collectible）' }
    '^FindPlaytime$' { return '刷常乐节点（FindPlaytime）' }
    '^Squad$' { return '月度小队（Squad）' }
    '^CLP_PDS$' { return '刷坍缩范式（CLP_PDS）' }
    '^BlackFlowStartRun$' { return '黑流树海刷开局（BlackFlowStartRun）' }
    default { return $m }
  }
}

function Resolve-MaaModeInput {
  param([string]$Text)
  if (-not $Text) { return $null }
  $t = ([string]$Text).Trim()
  if (-not $t) { return $null }
  $map = @{
    '刷等级' = 'Exp'; '刷经验' = 'Exp'; 'Exp' = 'Exp'
    '刷深入调查' = 'Exploration'; '深入调查' = 'Exploration'; 'Exploration' = 'Exploration'
    '刷源石锭' = 'Investment'; '刷钱' = 'Investment'; '刷锭' = 'Investment'; 'Investment' = 'Investment'; 'Gold' = 'Investment'
    '刷开局' = 'Collectible'; '凹开局' = 'Collectible'; '刷藏品' = 'Collectible'; 'Collectible' = 'Collectible'; 'LastReward' = 'Collectible'
    '刷常乐节点' = 'FindPlaytime'; '常乐节点' = 'FindPlaytime'; 'FindPlaytime' = 'FindPlaytime'
    '月度小队' = 'Squad'; 'Squad' = 'Squad'; 'MonthlySquad' = 'Squad'
    '刷坍缩范式' = 'CLP_PDS'; '坍缩范式' = 'CLP_PDS'; '刷坍缩' = 'CLP_PDS'; 'Collapse' = 'CLP_PDS'; 'CLP_PDS' = 'CLP_PDS'
    '黑流树海刷开局' = 'BlackFlowStartRun'; '黑流刷开局' = 'BlackFlowStartRun'; 'BlackFlowStartRun' = 'BlackFlowStartRun'
  }
  foreach ($k in $map.Keys) { if ($t -ieq $k) { return $map[$k] } }
  foreach ($k in $map.Keys) { if ($t -like "*$k*") { return $map[$k] } }
  return $null
}

function Resolve-MaaRolesInput {
  param([string]$Text)
  if (-not $Text) { return $null }
  $t = ([string]$Text).Trim()
  if (-not $t) { return $null }
  $map = @{
    '先手必胜' = '先手必胜'; 'FirstMoveAdvantage' = '先手必胜'
    '稳扎稳打' = '稳扎稳打'; 'SlowAndSteadyWinsTheRace' = '稳扎稳打'
    '取长补短' = '取长补短'; 'OvercomingYourWeaknesses' = '取长补短'
    '灵活部署' = '灵活部署'; 'FlexibleDeployment' = '灵活部署'
    '坚不可摧' = '坚不可摧'; 'Unbreakable' = '坚不可摧'
    '随心所欲' = '随心所欲'; 'AsYourHeartDesires' = '随心所欲'
  }
  foreach ($k in $map.Keys) { if ($t -ieq $k) { return $map[$k] } }
  return $null
}

function Set-MaaRoguelikeTaskConfig {
  param($Cfg, [string]$ThemeKey = '', [string]$Squad = '', [string]$Mode = '', [string]$Roles = '', [string]$StartingOper = '')
  $res = @{ Ok = $false; Message = ''; OldTheme = ''; OldSquad = ''; NewTheme = ''; NewSquad = ''; TaskName = ''; ConfigPath = ''; BackupPath = ''; OldMode = ''; OldRoles = ''; OldOper = ''; NewMode = ''; NewRoles = ''; NewOper = '' }
  try {
    $modeVal = ''; $rolesVal = ''
    if ($Mode) { $modeVal = Resolve-MaaModeInput $Mode; if (-not $modeVal) { $res.Message = '未知策略：' + $Mode; return $res } }
    if ($Roles) { $rolesVal = Resolve-MaaRolesInput $Roles; if (-not $rolesVal) { $res.Message = '未知开局职业组：' + $Roles; return $res } }
    $path = Get-MaaGuiConfigPath $Cfg
    $res.ConfigPath = $path
    $j = Read-MaaGuiConfig -Path $path
    if (-not $j) { $res.Message = '无法读取 MAA 配置 gui.new.json'; return $res }
    $q = Get-ActiveMaaQueue $j
    if (-not $q) { $res.Message = '无法定位当前 MAA 任务队列'; return $res }
    $rl = Get-ActiveRoguelikeTask $q
    if (-not $rl) { $res.Message = '当前 MAA 任务队列里没有自动肉鸽任务'; return $res }
    $res.OldTheme = [string]$rl.Theme
    $res.OldSquad = [string]$rl.Squad
    $res.OldMode = [string]$rl.Mode
    $res.OldRoles = [string]$rl.Roles
    $oldOpers = @(); if ($rl.StartingOpers) { foreach ($o in $rl.StartingOpers) { if ($o.Name) { $oldOpers += [string]$o.Name } } }
    $res.OldOper = ($oldOpers -join '、')
    $res.TaskName = [string]$rl.Name
    if ($ThemeKey) { $rl.Theme = $ThemeKey }
    if ($Squad) { $rl.Squad = $Squad }
    if ($modeVal) { $rl.Mode = $modeVal }
    if ($rolesVal) { $rl.Roles = $rolesVal }
    if ($StartingOper) {
      $curOpers = @($rl.StartingOpers)
      if ($curOpers.Count -gt 0 -and $curOpers[0]) {
        if ($curOpers[0].PSObject.Properties.Name -contains 'Name') { $curOpers[0].Name = $StartingOper }
        else { $curOpers[0] | Add-Member -NotePropertyName 'Name' -NotePropertyValue $StartingOper -Force }
      } else {
        if ($rl.PSObject.Properties.Name -contains 'StartingOpers') { $rl.StartingOpers = @([pscustomobject]@{ Name = $StartingOper; UseSupport = $false }) }
        else { $rl | Add-Member -NotePropertyName 'StartingOpers' -NotePropertyValue @([pscustomobject]@{ Name = $StartingOper; UseSupport = $false }) -Force }
      }
    }
    $rl.IsEnable = $true
    $backup = $path + '.bak'
    Copy-Item -LiteralPath $path -Destination $backup -Force
    $res.BackupPath = $backup
    $json = $j | ConvertTo-Json -Depth 100
    [System.IO.File]::WriteAllText($path, $json, (New-Object System.Text.UTF8Encoding($false)))
    $j2 = Read-MaaGuiConfig -Path $path
    if (-not $j2) { $res.Message = '写入后无法重新读取配置'; return $res }
    $rl2 = Get-ActiveRoguelikeTask (Get-ActiveMaaQueue $j2)
    if (-not $rl2) { $res.Message = '写入后找不到自动肉鸽任务'; return $res }
    if ($ThemeKey -and [string]$rl2.Theme -ne $ThemeKey) { $res.Message = '写入后主题校验失败'; return $res }
    if ($Squad -and [string]$rl2.Squad -ne $Squad) { $res.Message = '写入后分队校验失败'; return $res }
    if ($modeVal -and [string]$rl2.Mode -ne $modeVal) { $res.Message = '写入后策略校验失败'; return $res }
    if ($rolesVal -and [string]$rl2.Roles -ne $rolesVal) { $res.Message = '写入后职业组校验失败'; return $res }
    $newOpers = @(); if ($rl2.StartingOpers) { foreach ($o in $rl2.StartingOpers) { if ($o.Name) { $newOpers += [string]$o.Name } } }
    if ($StartingOper -and ($newOpers -join '、') -ne $StartingOper) { $res.Message = '写入后开局干员校验失败'; return $res }
    $res.NewTheme = [string]$rl2.Theme
    $res.NewSquad = [string]$rl2.Squad
    $res.NewMode = [string]$rl2.Mode
    $res.NewRoles = [string]$rl2.Roles
    $res.NewOper = ($newOpers -join '、')
    $res.Ok = $true
    $res.Message = '已修改并校验'
  } catch { $res.Message = $_.Exception.Message }
  return $res
}

# ---------------- 肉鸽等级查询（asst.log / debug\roguelike 截图 OCR） ----------------
function Get-MaaLevelFromTokens {
  param([string[]]$Texts, [string]$LevelName)
  $norm = @()
  foreach ($t in $Texts) { $norm += (([string]$t).Replace(' ', '').Replace('　', '')) }
  $idx = -1
  for ($i = 0; $i -lt $norm.Count; $i++) {
    if ($norm[$i] -eq $LevelName) { $idx = $i; break }
    if ($norm[$i].Length -gt 0 -and $norm[$i].Contains($LevelName)) { $idx = $i; break }
  }
  if ($idx -lt 0) { return $null }
  $lvl = $null
  for ($d = 1; $d -le 4; $d++) {
    $j = $idx - $d
    if ($j -ge 0 -and $norm[$j] -match '^(\d{1,3})[^\d/]*$') { $lvl = [int]$Matches[1]; break }
  }
  if ($null -eq $lvl) {
    for ($d = 1; $d -le 3; $d++) {
      $j = $idx + $d
      if ($j -lt $norm.Count -and $norm[$j] -match '^(\d{1,3})[^\d/]*$') { $lvl = [int]$Matches[1]; break }
    }
  }
  if ($null -eq $lvl) { return $null }
  $prog = ''
  foreach ($t in $norm) { if ($t -match '^\d{1,4}/\d{1,4}$') { $prog = $t; break } }
  return @{ Level = $lvl; Progress = $prog }
}

function Get-MaaRoguelikeLevelInfo {
  param($Cfg, [int]$MaxOcrFiles = 40)
  $res = @{ Ok = $false; Source = ''; Time = ''; Level = $null; LevelName = ''; Progress = ''; Image = ''; Error = '' }
  try {
    $levelNames = @($script:ThemeMeta | ForEach-Object { [string]$_.LevelName })
    $path = [string]$Cfg.AsstLog
    if ($path -and (Test-Path -LiteralPath $path)) {
      $text = ''
      $fs = [System.IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
      try {
        $len = $fs.Length
        [void]$fs.Seek([Math]::Max(0, $len - 67108864), 'Begin')
        $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
        $text = $sr.ReadToEnd(); $sr.Dispose()
      } finally { $fs.Dispose() }
      $lines = $text -split "`r?`n"
      for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        $line = $lines[$i]
        if ($line -notmatch 'asst::WordOcr') { continue }
        $name = ''
        foreach ($ln in $levelNames) { if ($line.Contains($ln)) { $name = $ln; break } }
        if (-not $name) { continue }
        $texts = @()
        foreach ($m in [regex]::Matches($line, 'text:\s*(.*?),\s*rect:')) { $texts += $m.Groups[1].Value.Trim() }
        if ($texts.Count -eq 0) { continue }
        $h = Get-MaaLevelFromTokens -Texts $texts -LevelName $name
        if (-not $h) { continue }
        $res.Ok = $true; $res.Level = $h.Level; $res.LevelName = $name; $res.Progress = $h.Progress
        $res.Source = 'MAA asst.log 最近一次等级 OCR'
        if ($line -match '^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})') { $res.Time = $Matches[1] }
        if (-not $res.Progress) {
          for ($k = $i - 1; $k -ge [Math]::Max(0, $i - 45); $k--) {
            $pl = $lines[$k]
            if ($pl -notmatch 'asst::WordOcr') { continue }
            if (-not $pl.Contains($name)) { continue }
            foreach ($pm in [regex]::Matches($pl, 'text:\s*(\d{1,4}/\d{1,4}),')) { $res.Progress = $pm.Groups[1].Value; break }
            if ($res.Progress) { break }
          }
        }
        break
      }
    }
    if (-not $res.Ok) {
      $dir = Join-Path (Split-Path -Parent ([string]$Cfg.MaaExe)) 'debug\roguelike'
      if (Test-Path -LiteralPath $dir) {
        $files = @(Get-ChildItem -LiteralPath $dir -File -Filter '*.png' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First $MaxOcrFiles)
        foreach ($f in $files) {
          $lines = @(Get-GameOcrLines -Path $f.FullName)
          if ($lines.Count -eq 0) { continue }
          $nameLine = $null; $name = ''
          foreach ($l in $lines) {
            $n = ([string]$l.Text).Replace(' ', '').Replace('　', '')
            foreach ($ln in $levelNames) { if ($n -eq $ln -or $n.Contains($ln)) { $nameLine = $l; $name = $ln; break } }
            if ($nameLine) { break }
          }
          if (-not $nameLine) { continue }
          $lvl = $null; $best = 1e9
          foreach ($l in $lines) {
            $n = ([string]$l.Text).Replace(' ', '').Replace('　', '')
            if ($n -match '^(\d{1,3})[^\d/]*$') {
              $lv = [int]$Matches[1]
              $dy = [Math]::Abs([int]$l.CY - [int]$nameLine.CY)
              $dx = [Math]::Abs([int]$l.CX - [int]$nameLine.CX)
              if ($dy -le 90) { $d = $dy + $dx / 8.0; if ($d -lt $best) { $best = $d; $lvl = $lv } }
            }
          }
          if ($null -eq $lvl) { continue }
          $prog = ''
          $bestP = 1e9
          foreach ($l in $lines) {
            $n = ([string]$l.Text).Replace(' ', '').Replace('　', '')
            if ($n -match '^(\d{1,4})/(\d{1,4})$') {
              $dy = [Math]::Abs([int]$l.CY - [int]$nameLine.CY)
              if ($dy -le 110) { $d = $dy; if ($d -lt $bestP) { $bestP = $d; $prog = $n } }
            }
          }
          $res.Ok = $true; $res.Level = $lvl; $res.LevelName = $name; $res.Progress = $prog
          $res.Source = 'MAA debug\roguelike 截图 OCR'
          $res.Image = $f.FullName
          $res.Time = $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
          break
        }
      }
    }
    if (-not $res.Ok) { $res.Error = 'MAA asst.log 和 debug\roguelike 最近 ' + $MaxOcrFiles + ' 张截图里都没有找到带等级的识别结果' }
  } catch { $res.Error = $_.Exception.Message }
  return $res
}

function Get-MaaRoguelikeLevelReport {
  param($Cfg, [int]$MaxOcrFiles = 40)
  $i = Get-MaaRoguelikeLevelInfo -Cfg $Cfg -MaxOcrFiles $MaxOcrFiles
  if (-not $i.Ok) { return ('肉鸽等级查询失败: ' + $i.Error) }
  $meta = @($script:ThemeMeta | Where-Object { $_.LevelName -eq $i.LevelName } | Select-Object -First 1)
  $out = @()
  $out += '=== 肉鸽等级查询 ==='
  $out += ('等级: LV ' + $i.Level + '  ' + $i.LevelName + $(if ($meta.Count -gt 0) { '（' + $meta[0].Name + '）' } else { '' }))
  if ($i.Progress) { $out += ('进度: ' + $i.Progress) }
  if ($i.Time) { $out += ('时间: ' + $i.Time) }
  $out += ('来源: ' + $i.Source)
  if ($i.Image) { $out += ('文件: ' + $i.Image) }
  return ($out -join "`r`n")
}

function Get-MaaLogLineAnnotation {
  param([string]$Line = '')
  $s = [string]$Line
  if (-not $s -or -not $s.Trim()) { return '未知事件' }
  if ($s -match '任务出错[:：]\s*(.+?)\s*$') {
    $task = $Matches[1].Trim()
    return ('MAA 的『' + $task + '』任务出错并停止；监控会据此生成报告并触发自动接管。')
  }
  if ($s -match '任务已结束，以下任务出现错误') { return 'MAA 本轮任务链结束，并列出出错的子任务；通常表示任务异常终止。' }
  if ($s -match '任务已全部完成') { return 'MAA 所有启用的任务已完成；监控通常会重新点 Link Start 开始下一轮挂机。' }
  if ($s -match '开始任务[:：]\s*(.+?)\s*$') { return ('MAA 开始执行任务『' + $Matches[1].Trim() + '』。') }
  if ($s -match '完成任务[:：]\s*(.+?)\s*$') { return ('MAA 完成任务『' + $Matches[1].Trim() + '』。') }
  if ($s -match '开始战斗[:：]\s*(.+?)\s*$') { return ('MAA 进入关卡『' + $Matches[1].Trim() + '』战斗。') }
  if ($s -match '战斗失败') { return 'MAA 报告战斗失败。' }
  if ($s -match '战斗完成') { return 'MAA 报告战斗完成（战斗本身结束，不代表任务链成功）。' }
  if ($s -match '游戏掉线') { return '游戏与 MAA 的连接掉线，MAA 会停止当前任务。' }
  if ($s -match '连接错误|连接失败|已断开|正在连接|重连') { return 'MAA 与模拟器/游戏的连接状态变化或连接异常。' }
  if ($s -match '任务日志输出已超过') { return 'MAA 任务日志长时间没有新输出，疑似卡住；停滞监控会触发自动接管。' }
  if ($s -match 'Successfully sent Email notification|External notification provider') { return 'MAA 自带邮件通知已发送（这是 MAA 自己的通知，不是本监控工具发出的）。' }
  if ($s -match 'Idle: (true|false) to (true|false)') { return 'MAA 运行状态切换（Idle true=空闲，false=运行中）。' }
  if ($s -match '任务已结束') { return 'MAA 本轮任务已结束。' }
  if ($s -match '正在运行中') { return 'MAA 开始运行任务队列。' }
  if ($s -match '已停止') { return 'MAA 任务或监控被停止。' }
  return '未知事件'
}

function Get-MaaEventAnnotation {
  param([string]$Type = '', [string]$Detail = '', [string[]]$Lines = @())
  $t = ([string]$Type).Trim().ToLowerInvariant()
  $combined = ([string]$Detail) + "`n" + (@($Lines) -join "`n")
  if ($combined -match '等级满级|肉鸽满级|max.?level|记录归档达到上限|CheckLevelMax') {
    return '自动肉鸽因当前主题等级达到上限而停止；监控会转入满级待机、发邮件通知用户，并只保留邮件应答。'
  }
  if ($combined -match '开局分队未解锁|分队未解锁|未解锁的分队') {
    return '自动肉鸽启动失败原因是开局分队未解锁；监控会停止 MAA、发邮件列出已解锁分队，等待用户手动修改配置。'
  }
  if ($combined -match 'repeat-error-l3|连续.*无进展.*L3|escalating to L3|forceLevel=3') {
    return '连续多次出现无进展的错误事件，监控升级为 L3 级自动接管（重启游戏和 MAA 后再点 Link Start）。'
  }
  if ($t -eq 'maa-event') {
    $lineNote = ''
    $first = @($Lines | Where-Object { $_ -and $_.Trim() } | Select-Object -First 1)
    if ($first.Count -gt 0) { $lineNote = Get-MaaLogLineAnnotation -Line ([string]$first[0]) }
    if ($lineNote -and $lineNote -ne '未知事件') { return ('MAA 日志触发了监控事件。' + $lineNote) }
    return 'MAA 日志出现监控触发词，事件监控已生成报告并发起后续处理。'
  }
  if ($t -eq 'maa-stall') { return 'MAA 在运行状态下日志长时间没有更新，疑似卡死或无响应；停滞监控触发自动接管。' }
  if ($t -eq 'auto-recover-start') { return '监控开始执行自动接管：检查游戏并重新点 MAA 的 Link Start，让任务恢复运行。' }
  if ($t -eq 'auto-recover-end') {
    if ($combined -match 'success=True') { return '自动接管脚本已结束，脚本报告执行成功；可继续观察后续日志确认任务是否恢复。' }
    return '自动接管脚本已结束；如 success=False 或 error 非空，说明接管没有完全成功，需要查看报告。'
  }
  if ($t -eq 'repeat-error-l3') { return '连续多次错误且期间没有有效进展，监控升级为 L3 级接管（重启游戏、MAA 并重新点 Link Start）。' }
  if ($t -eq 'service-start') { return '监控服务已启动。' }
  if ($t -eq 'service-stop') { return '监控服务已被用户或关机命令停止。' }
  if ($t -eq 'max-level-standby') { return '监控检测到肉鸽满级停止，已进入满级待机：停止自动接管和其它监控，只保留邮件应答。' }
  if ($t -eq 'max-level-resume' -or $t -eq 'max-level-manual-resume') { return '满级待机已解除，监控子进程和自动接管恢复。' }
  if ($t -eq 'net-sleep-prompt') { return '校园网断网时段到达，监控弹出提示询问用户是否进入睡眠模式。' }
  if ($t -eq 'maint-recover') { return '维护窗口结束后 MAA 长时间没有日志活动，维护后恢复监控已触发检查/恢复。' }
  if ($t -eq 'deploy-stuck') { return '检测到战斗画面近似静止且 MAA 长时间未点击，疑似部署/选中干员卡住，部署卡住监控已尝试点击空白区域。' }
  if ($t -eq 'net-report' -or $combined -match '网络状态报告') { return '网络状态变化报告：记录了断网与恢复联网的时间和持续时长。' }
  if ($t -match 'net') { return '网络监控事件：记录校园网/家用网连接状态变化或相关提醒。' }
  if ($t -eq 'inbox') { return '邮件应答事件：处理了用户发来的邮件命令或状态查询。' }
  return '未知事件'
}