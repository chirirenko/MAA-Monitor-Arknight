# MAA监控配置.ps1 — 共享配置 / 自动探测 / 邮件授权码加密 / 清理轮转 / 开机自启
# 所有监控脚本 dot-source 本文件（同目录）。
$script:MonitorRoot = $PSScriptRoot

function Get-MonitorConfigPath {
  param([string]$ConfigFile = '')
  if ($ConfigFile) { return $ConfigFile }
  return (Join-Path $script:MonitorRoot 'maa-monitor-config.json')
}

function Get-EmulatorWindowMatch {
  try {
    if (-not ('MaaWinEnum' -as [type])) {
      Add-Type @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public class MaaWinEnum {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  public struct RECT { public int L,T,R,B; }
  public static string FindEmulator() {
    string best = ""; long bestArea = 0;
    string[] kws = new string[] { "安卓设备", "雷电模拟器", "LDPlayer", "BlueStacks", "NoxPlayer", "夜神模拟器", "MEmu", "逍遥模拟器", "MuMu模拟器", "模拟器" };
    EnumWindows((h,l)=>{
      if (!IsWindowVisible(h)) return true;
      var sb = new StringBuilder(256); GetWindowText(h, sb, 256);
      string t = sb.ToString();
      if (string.IsNullOrEmpty(t)) return true;
      RECT r; if (!GetWindowRect(h, out r)) return true;
      long area = (long)(r.R - r.L) * (r.B - r.T);
      if (area < 100000) return true;
      for (int i = 0; i < kws.Length; i++) {
        if (t.IndexOf(kws[i], StringComparison.OrdinalIgnoreCase) >= 0) {
          if (area > bestArea) { bestArea = area; best = kws[i]; }
          break;
        }
      }
      return true;
    }, IntPtr.Zero);
    return best;
  }
}
'@
    }
    return [MaaWinEnum]::FindEmulator()
  } catch { return '' }
}

function Get-MaaSearchRoots {
  $roots = New-Object System.Collections.Generic.List[string]
  # 便携版 MAA 可以放在任意盘符，不能只猜 C/D 盘。
  try {
    foreach ($drive in [System.IO.DriveInfo]::GetDrives()) {
      try {
        if ($drive.DriveType -eq [System.IO.DriveType]::Fixed -and $drive.IsReady) {
          [void]$roots.Add($drive.RootDirectory.FullName)
        }
      } catch {}
    }
  } catch {}
  foreach ($base in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, (Join-Path $env:LOCALAPPDATA 'Programs'))) {
    if ($base -and (Test-Path -LiteralPath $base -PathType Container)) { [void]$roots.Add($base) }
  }
  $out = @()
  foreach ($root in $roots) {
    if ($out -notcontains $root) { $out += $root }
  }
  return $out
}

function Find-MaaExeInRoots {
  param([string[]]$Roots = @())
  foreach ($root in @($Roots)) {
    if (-not $root -or -not (Test-Path -LiteralPath $root -PathType Container)) { continue }
    try {
      # 不只匹配 MAA* 目录：用户也可能把便携版放在自定义名称的文件夹里。
      foreach ($dir in @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)) {
        $exe = Join-Path $dir.FullName 'MAA.exe'
        if (Test-Path -LiteralPath $exe -PathType Leaf) { return $exe }
      }
    } catch {}
  }
  return ''
}

function Get-DetectedPaths {
  param([string]$ExistingMaaExe = '')
  $res = [ordered]@{ MaaExe = ''; AdbPath = ''; MuMuManager = ''; AdbAddress = ''; GuiLog = ''; AsstLog = ''; GameWindowMatch = '' }
  # MAA 可执行文件
  try {
    $p = Get-Process -Name 'MAA' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($p -and $p.Path) { $res.MaaExe = [string]$p.Path }
  } catch {}
  # MAA 以管理员身份运行时，普通权限面板读不到进程的 Path；此时沿用向导里已经填好的有效 MAA 路径。
  if (-not $res.MaaExe -and $ExistingMaaExe) {
    try {
      $candidate = ([string]$ExistingMaaExe).Trim()
      if ($candidate.Length -ge 2 -and $candidate.StartsWith('"') -and $candidate.EndsWith('"')) {
        $candidate = $candidate.Substring(1, $candidate.Length - 2).Trim()
      }
      if ($candidate -and (Split-Path -Leaf $candidate) -ieq 'MAA.exe' -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
        $res.MaaExe = $candidate
      }
    } catch {}
  }
  if (-not $res.MaaExe) {
    $res.MaaExe = Find-MaaExeInRoots -Roots (Get-MaaSearchRoots)
  }
  if (-not $res.MaaExe) {
    try {
      $keys = @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*','HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*','HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*')
      foreach ($k in $keys) {
        Get-ItemProperty $k -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -match 'MAA|MaaAssistant' -and $_.InstallLocation } | ForEach-Object {
          $exe = Join-Path $_.InstallLocation 'MAA.exe'
          if (-not $res.MaaExe -and (Test-Path -LiteralPath $exe)) { $res.MaaExe = $exe }
        }
      }
    } catch {}
  }
  if ($res.MaaExe) {
    $dir = Split-Path -Parent $res.MaaExe
    $g = Join-Path $dir 'debug\gui.log'; $a = Join-Path $dir 'debug\asst.log'
    if (Test-Path -LiteralPath $g) { $res.GuiLog = $g }
    if (Test-Path -LiteralPath $a) { $res.AsstLog = $a }
  }
  # 模拟器 adb.exe（MuMu / 雷电 / 蓝叠 / 夜神 / MEmu 等）
  try {
    $emuNames = @('MuMuNxDevice','MuMuPlayer','MuMuNxMain','dnplayer','LDPlayer','LDPlayer9','HD-Player','Nox','NoxPlayer','MEmu','MEmuHeadless','MEmuConsole')
    foreach ($pn in $emuNames) {
      Get-Process -Name $pn -ErrorAction SilentlyContinue | ForEach-Object {
        if ($res.AdbPath -or -not $_.Path) { return }
        $dir = Split-Path -Parent $_.Path
        foreach ($cand in @((Join-Path $dir 'adb.exe'), (Join-Path (Split-Path -Parent $dir) 'adb.exe'))) {
          if (-not $res.AdbPath -and (Test-Path -LiteralPath $cand)) { $res.AdbPath = $cand }
        }
        if (-not $res.AdbPath) {
          try {
            $hit = Get-ChildItem -LiteralPath $dir -Recurse -Depth 3 -Filter 'adb.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($hit) { $res.AdbPath = [string]$hit.FullName }
          } catch {}
        }
      }
      if ($res.AdbPath) { break }
    }
  } catch {}
  if (-not $res.AdbPath) {
    $roots = @()
    foreach ($base in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:LOCALAPPDATA, (Join-Path $env:LOCALAPPDATA 'Programs'))) {
      if ($base -and (Test-Path -LiteralPath $base)) { $roots += $base }
    }
    foreach ($root in @('E:\Program Files\Netease\MuMu', 'C:\Program Files\Netease\MuMu', 'D:\Program Files\Netease\MuMu')) {
      if (Test-Path -LiteralPath $root) { $roots += $root }
    }
    foreach ($base in $roots) {
      if ($res.AdbPath) { break }
      try {
        $dirs = @()
        if ((Split-Path -Leaf $base) -match 'MuMu') { $dirs = @(Get-Item -LiteralPath $base) }
        else {
          $dirs = @(Get-ChildItem -LiteralPath $base -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match 'MuMu|LDPlayer|BlueStacks|Nox|MEmu|雷电|夜神|逍遥' })
        }
        foreach ($d in $dirs) {
          $hit = Get-ChildItem -LiteralPath $d.FullName -Recurse -Depth 4 -Filter 'adb.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
          if (-not $res.AdbPath -and $hit) { $res.AdbPath = [string]$hit.FullName }
        }
      } catch {}
    }
  }
  if (-not $res.AdbPath) {
    try {
      $cmd = Get-Command 'adb.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
      if ($cmd -and $cmd.Source) { $res.AdbPath = [string]$cmd.Source }
    } catch {}
  }
  # MuMuManager（仅 MuMu 需要，可为空）
  try {
    $m = Get-Process -Name 'MuMuNxMain' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($m -and $m.Path) {
      $cand = Join-Path (Split-Path -Parent $m.Path) 'MuMuManager.exe'
      if (Test-Path -LiteralPath $cand) { $res.MuMuManager = $cand }
    }
  } catch {}
  if (-not $res.MuMuManager -and $res.AdbPath) {
    try {
      $nx = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $res.AdbPath))
      $cand = Join-Path $nx 'nx_main\MuMuManager.exe'
      if (Test-Path -LiteralPath $cand) { $res.MuMuManager = $cand }
    } catch {}
  }
  # 当前 adb 设备地址
  if ($res.AdbPath) {
    try {
      $out = Join-Path $env:TEMP ('maa_adb_' + [guid]::NewGuid().ToString('N') + '.txt')
      $err = $out + '.err'
      $p = Start-Process -FilePath $res.AdbPath -ArgumentList 'devices' -WindowStyle Hidden -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
      if ($p.WaitForExit(6000)) {
        if (Test-Path -LiteralPath $out) {
          $lines = @(Get-Content -LiteralPath $out -ErrorAction SilentlyContinue)
          $devs = @()
          foreach ($ln in $lines) { if ($ln -match '^(\S+)\s+device\b') { $devs += $Matches[1] } }
          $addr = ($devs | Where-Object { $_ -match '^127\.0\.0\.1:\d+$' } | Select-Object -First 1)
          if (-not $addr) { $addr = ($devs | Where-Object { $_ -match '^emulator-\d+$' } | Select-Object -First 1) }
          if (-not $addr) { $addr = ($devs | Select-Object -First 1) }
          if ($addr) { $res.AdbAddress = $addr }
        }
      } else { try { $p.Kill() } catch {} }
      Remove-Item -LiteralPath $out, $err -Force -ErrorAction SilentlyContinue
    } catch {}
  }
  # 模拟器窗口标题关键字（自动探测当前显示中的模拟器窗口）
  $res.GameWindowMatch = Get-EmulatorWindowMatch
  return [pscustomobject]$res
}

function Get-MonitorDefaults {
  $det = Get-DetectedPaths
  $root = $script:MonitorRoot
  $state = Join-Path $root 'maa-monitor-state'
  $addr = '127.0.0.1:16384'
  if ($det.AdbAddress) { $addr = $det.AdbAddress }
  return [ordered]@{
    Workspace = $root
    StateDir = $state
    MaaExe = $det.MaaExe
    MaaProcessName = 'MAA'
    GuiLog = $det.GuiLog
    AsstLog = $det.AsstLog
    AdbPath = $det.AdbPath
    AdbAddress = $addr
    MuMuManager = $det.MuMuManager
    MuMuDeviceIndex = ''
    MuMuDeviceName = ''
    EmulatorStartTimeoutSeconds = 180
    AutoStartEmulator = $true
    GamePackage = 'com.hypergryph.arknights.bilibili'
    GameWindowMatch = $(if ($det.GameWindowMatch) { $det.GameWindowMatch } else { '安卓设备' })
    StartTapX = 970
    StartTapY = 1035
    MaintenanceStart = '04:00'
    MaintenanceEnd = '04:10'
    MaintenanceRecoverTime = '04:10'
    IdleAutoRecoverSeconds = 120
    MissingMaaSeconds = 45
    MaaHungSeconds = 90
    StallAsstMinutes = 10
    MonitorStallMinutes = 30
    CheckIntervalSeconds = 10
    OwnerEmail = ''
    MailPollSeconds = 30
    MailConfigFile = ''
    NetworkMode = 'home'
    NetworkCutStart = '23:30'
    NetworkCutEnd = '06:30'
    NetworkCutDays = @(0, 1, 2, 3, 4)
    NetworkSleepAsk = $true
    NetworkWakeAsk = $true
    RetentionDays = 7
    MaxLogMB = 5
    AutoStartService = $false
    AutoRestartGame = $true
    AutoRestartMaa = $true
    RepeatedErrorL3Threshold = 3
    WizardCompleted = $false
  }
}

function Get-MonitorConfig {
  param([string]$ConfigFile = '')
  $path = Get-MonitorConfigPath -ConfigFile $ConfigFile
  $raw = $null
  if (Test-Path -LiteralPath $path) {
    try { $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $raw = $null }
  }
  $d = Get-MonitorDefaults
  if ($raw) {
    foreach ($p in $raw.PSObject.Properties) {
      if ($null -eq $p.Value) { continue }
      $d[$p.Name] = $p.Value
    }
  }
  return [pscustomobject]$d
}

function Save-MonitorConfig {
  param([object]$Config, [string]$ConfigFile = '')
  $path = Get-MonitorConfigPath -ConfigFile $ConfigFile
  $json = $Config | ConvertTo-Json -Depth 12
  [System.IO.File]::WriteAllText($path, $json, (New-Object System.Text.UTF8Encoding($true)))
  return $path
}

function ConvertTo-ProtectedString {
  param([string]$Plain)
  Add-Type -AssemblyName System.Security
  $bytes = [System.Text.Encoding]::UTF8.GetBytes([string]$Plain)
  $prot = [System.Security.Cryptography.ProtectedData]::Protect($bytes, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
  return [Convert]::ToBase64String($prot)
}

function ConvertFrom-ProtectedString {
  param([string]$Protected)
  Add-Type -AssemblyName System.Security
  $bytes = [Convert]::FromBase64String([string]$Protected)
  $plain = [System.Security.Cryptography.ProtectedData]::Unprotect($bytes, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
  return [System.Text.Encoding]::UTF8.GetString($plain)
}

function Get-MonitorMailConfigPath {
  param([object]$Config)
  $path = Join-Path $script:MonitorRoot 'mail-config.json'
  if ($Config -and $Config.PSObject.Properties['MailConfigFile'] -and $Config.MailConfigFile) {
    $path = [string]$Config.MailConfigFile
  }
  return $path
}

function Get-MailConfigReadiness {
  param([string]$ConfigFile = '')
  if (-not $ConfigFile) { $ConfigFile = Join-Path $script:MonitorRoot 'mail-config.json' }
  $result = [ordered]@{ Available = $false; Path = $ConfigFile; Reason = ''; Message = '' }
  if (-not (Test-Path -LiteralPath $ConfigFile -PathType Leaf)) {
    $result.Reason = 'missing'
    $result.Message = '未配置邮箱（缺少 mail-config.json）'
    return [pscustomobject]$result
  }
  $raw = ''
  try { $raw = [System.IO.File]::ReadAllText($ConfigFile, [System.Text.Encoding]::UTF8) } catch {
    $result.Reason = 'unreadable'
    $result.Message = '邮箱配置文件无法读取'
    return [pscustomobject]$result
  }
  if ([string]::IsNullOrWhiteSpace($raw)) {
    $result.Reason = 'empty'
    $result.Message = '邮箱配置为空'
    return [pscustomobject]$result
  }
  try { $null = $raw | ConvertFrom-Json } catch {
    $result.Reason = 'invalid-json'
    $result.Message = '邮箱配置不是有效的 JSON'
    return [pscustomobject]$result
  }
  $mail = $null
  try { $mail = Get-MailConfig -ConfigFile $ConfigFile } catch {
    $result.Reason = 'invalid-config'
    $result.Message = '邮箱配置损坏或授权码无法解密，请重新保存邮箱设置'
    return [pscustomobject]$result
  }
  $missing = New-Object System.Collections.Generic.List[string]
  if ($null -eq $mail) { $missing.Add('配置') }
  else {
    foreach ($name in @('Server', 'User', 'Password')) {
      $prop = $mail.PSObject.Properties[$name]
      if (-not $prop -or [string]::IsNullOrWhiteSpace([string]$prop.Value)) { $missing.Add($name) }
    }
    $port = 0
    $portProp = $mail.PSObject.Properties['Port']
    if (-not $portProp -or -not [int]::TryParse([string]$portProp.Value, [ref]$port) -or $port -lt 1 -or $port -gt 65535) {
      $missing.Add('Port')
    }
  }
  if ($missing.Count -gt 0) {
    $result.Reason = 'incomplete'
    $result.Message = '邮箱配置不完整：缺少有效的 ' + ($missing -join ', ')
    return [pscustomobject]$result
  }
  $result.Available = $true
  $result.Reason = 'ready'
  $result.Message = '邮箱应答已配置'
  return [pscustomobject]$result
}

function Get-MailConfig {
  param([string]$ConfigFile = '')
  if (-not $ConfigFile) { $ConfigFile = Join-Path $script:MonitorRoot 'mail-config.json' }
  if (-not (Test-Path -LiteralPath $ConfigFile)) { throw "config not found: $ConfigFile" }
  $c = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
  if ($c.PSObject.Properties.Name -contains 'PasswordEncrypted' -and $c.PasswordEncrypted) {
    $plain = ConvertFrom-ProtectedString ([string]$c.PasswordEncrypted)
    if ($c.PSObject.Properties.Name -contains 'Password') { $c.Password = $plain }
    else { $c | Add-Member -NotePropertyName Password -NotePropertyValue $plain }
  }
  return $c
}

function Save-MailConfig {
  param([object]$MailConfig, [string]$ConfigFile = '')
  if (-not $ConfigFile) { $ConfigFile = Join-Path $script:MonitorRoot 'mail-config.json' }
  $plain = ''
  if ($MailConfig.PSObject.Properties.Name -contains 'Password' -and $MailConfig.Password) { $plain = [string]$MailConfig.Password }
  elseif ($MailConfig.PSObject.Properties.Name -contains 'PasswordEncrypted' -and $MailConfig.PasswordEncrypted) { $plain = ConvertFrom-ProtectedString ([string]$MailConfig.PasswordEncrypted) }
  $imapServer = ''
  if ($MailConfig.PSObject.Properties.Name -contains 'ImapServer') { $imapServer = [string]$MailConfig.ImapServer }
  $imapPort = 993
  if ($MailConfig.PSObject.Properties.Name -contains 'ImapPort' -and $MailConfig.ImapPort) { $imapPort = [int]$MailConfig.ImapPort }
  $obj = [ordered]@{
    Server = [string]$MailConfig.Server
    Port = [int]$MailConfig.Port
    User = [string]$MailConfig.User
    PasswordEncrypted = (ConvertTo-ProtectedString $plain)
    From = [string]$MailConfig.From
    To = [string]$MailConfig.To
    ImapServer = $imapServer
    ImapPort = $imapPort
    RequiresAuthentication = $true
  }
  [System.IO.File]::WriteAllText($ConfigFile, ($obj | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
  try {
    & icacls.exe $ConfigFile /inheritance:r /grant:r ($env:USERDOMAIN + '\' + $env:USERNAME + ':F') /grant:r 'BUILTIN\Administrators:F' /grant:r 'NT AUTHORITY\SYSTEM:F' | Out-Null
  } catch {}
  return $ConfigFile
}

function Invoke-MonitorCleanup {
  param([string]$ConfigFile = '')
  $c = Get-MonitorConfig -ConfigFile $ConfigFile
  $ret = 7.0
  try { $ret = [double]$c.RetentionDays } catch {}
  if ($ret -le 0) { $ret = 7.0 }
  $cutoff = (Get-Date).AddDays(-$ret)
  $ws = [string]$c.Workspace
  $sd = [string]$c.StateDir
  foreach ($pat in @('report_maa_watch_*.txt', 'report_stall_watch_*.txt', 'report_maint_recover_*.txt', 'report_deploy_stuck_*.txt', 'deploy_subject_*.txt', 'deploy_body_*.txt')) {
    try {
      Get-ChildItem -LiteralPath $ws -Filter $pat -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt $cutoff } | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
    } catch {}
  }
  foreach ($dir in @((Join-Path $sd 'screenshots'), (Join-Path $ws 'deploy_watch_shots'))) {
    try {
      if (Test-Path -LiteralPath $dir) {
        Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt $cutoff } | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
      }
    } catch {}
  }
  $maxMB = 5.0
  try { $maxMB = [double]$c.MaxLogMB } catch {}
  if ($maxMB -le 0) { $maxMB = 5.0 }
  $max = [long]($maxMB * 1048576)
  $logFiles = New-Object System.Collections.ArrayList
  [void]$logFiles.Add((Join-Path $sd 'service.log'))
  try {
    if (Test-Path -LiteralPath (Join-Path $sd 'logs')) {
      Get-ChildItem -LiteralPath (Join-Path $sd 'logs') -Filter '*.log' -File -ErrorAction SilentlyContinue | ForEach-Object { [void]$logFiles.Add($_.FullName) }
    }
  } catch {}
  foreach ($lf in $logFiles) {
    try {
      if (Test-Path -LiteralPath $lf) {
        if ((Get-Item -LiteralPath $lf).Length -gt $max) {
          $old = $lf + '.old'
          if (Test-Path -LiteralPath $old) { Remove-Item -LiteralPath $old -Force -ErrorAction SilentlyContinue }
          Move-Item -LiteralPath $lf -Destination $old -Force -ErrorAction Stop
        }
      }
    } catch {}
  }
  try {
    $ev = Join-Path $sd 'events.jsonl'
    if (Test-Path -LiteralPath $ev) {
      if ((Get-Item -LiteralPath $ev).Length -gt 2097152) {
        $lines = @(Get-Content -LiteralPath $ev -Encoding UTF8 -ErrorAction Stop)
        $lines | Select-Object -Last 2000 | Set-Content -LiteralPath $ev -Encoding UTF8
      }
    }
  } catch {}
}

function Get-MonitorStartupShortcut {
  return (Join-Path ([Environment]::GetFolderPath('Startup')) 'MAA监控服务.lnk')
}

function Test-MonitorAutoStart {
  return (Test-Path -LiteralPath (Get-MonitorStartupShortcut))
}

function Set-MonitorAutoStart {
  param([bool]$Enabled)
  $lnk = Get-MonitorStartupShortcut
  if (-not $Enabled) {
    Remove-Item -LiteralPath $lnk -Force -ErrorAction SilentlyContinue
    return $false
  }
  $ws = New-Object -ComObject WScript.Shell
  $sc = $ws.CreateShortcut($lnk)
  $sc.TargetPath = (Join-Path $PSHOME 'powershell.exe')
  $sc.Arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + (Join-Path $script:MonitorRoot 'MAA监控中心.ps1') + '" start'
  $sc.WorkingDirectory = $script:MonitorRoot
  $sc.WindowStyle = 7
  $sc.Description = 'MAA 监控服务（登录时自动启动）'
  $sc.Save()
  return $true
}

function Get-NextDailyTimeHHmm {
  param([string]$HHmm, [datetime]$Now = (Get-Date))
  $parts = ([string]$HHmm).Split(':')
  if ($parts.Count -lt 2) { $parts = @('04', '10') }
  $target = Get-Date -Year $Now.Year -Month $Now.Month -Day $Now.Day -Hour ([int]$parts[0]) -Minute ([int]$parts[1]) -Second 0
  if ($target -le $Now.AddSeconds(5)) { $target = $target.AddDays(1) }
  return $target
}

# ---- 恢复进程的协作取消与状态读取 ----
function Get-RecoveryCancelPath {
  param([string]$StateDir)
  return (Join-Path $StateDir 'recovery.cancel')
}

function Set-RecoveryCancelSignal {
  param([string]$StateDir, [string]$Reason = 'user')
  try {
    if ($StateDir -and -not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }
    $p = Get-RecoveryCancelPath -StateDir $StateDir
    [System.IO.File]::WriteAllText($p, ([string]$Reason + ' ' + (Get-Date).ToString('o')), [System.Text.Encoding]::UTF8)
    return $true
  } catch { return $false }
}

function Clear-RecoveryCancelSignal {
  param([string]$StateDir)
  try { Remove-Item -LiteralPath (Get-RecoveryCancelPath -StateDir $StateDir) -Force -ErrorAction SilentlyContinue } catch {}
}

function Get-RecoveryWorkerLease {
  param([string]$StateDir)
  try {
    $p = Join-Path $StateDir 'recovery-worker.json'
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    $j = Get-Content -LiteralPath $p -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    $n = [int]$j.pid
    if ($n -le 0) { return $null }
    $proc = Get-Process -Id $n -ErrorAction SilentlyContinue
    if (-not $proc) { return $null }
    if ($j.startedIso) {
      try {
        $expected = [datetime]::Parse([string]$j.startedIso).ToUniversalTime()
        $actual = $proc.StartTime.ToUniversalTime()
        if ([Math]::Abs(($actual - $expected).TotalSeconds) -gt 3) { return $null }
      } catch {}
    }
    $lp = 0
    try { $lp = [int]$j.launcherPid } catch {}
    return [pscustomobject]@{ Pid = $n; StartedIso = [string]$j.startedIso; Trigger = [string]$j.trigger; LauncherPid = $lp; Process = $proc }
  } catch { return $null }
}

function ConvertTo-RecoveryHistoryArray {
  param([AllowNull()][object]$InputObject, [int]$Depth = 0)
  # 兼容 v1.2.0 曾把单条记录追加为 @($hist2)+$entry，PowerShell 将数组包进 value 的历史文件。
  $out = New-Object System.Collections.ArrayList
  if ($null -eq $InputObject -or $Depth -gt 4) { return @() }
  if ($InputObject -is [System.Array]) {
    foreach ($child in $InputObject) {
      foreach ($rec in @(ConvertTo-RecoveryHistoryArray -InputObject $child -Depth ($Depth + 1))) { [void]$out.Add($rec) }
    }
    return @($out.ToArray())
  }
  $valueProp = $InputObject.PSObject.Properties['value']
  $countProp = $InputObject.PSObject.Properties['Count']
  if ($valueProp -and $countProp -and $null -ne $valueProp.Value) {
    foreach ($child in @($valueProp.Value)) {
      foreach ($rec in @(ConvertTo-RecoveryHistoryArray -InputObject $child -Depth ($Depth + 1))) { [void]$out.Add($rec) }
    }
  } elseif ($InputObject.PSObject.Properties['time'] -or $InputObject.PSObject.Properties['success']) {
    [void]$out.Add($InputObject)
  }
  return @($out.ToArray())
}
