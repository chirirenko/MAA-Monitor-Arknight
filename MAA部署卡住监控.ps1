param(
  [string]$AdbPath = '',
  [string]$MuMuManager = '',
  [string]$AsstLog = '',
  [int]$PollSeconds = 6,
  [int]$StaticNeed = 8,
  [int]$StaticWindow = 10,
  [double]$MadThreshold = 6.0,
  [double]$OrangeMin = 0.7,
  [double]$YellowMin = 0.55,
  [int]$MaaIdleSeconds = 20,
  [int]$CooldownSeconds = 90,
  [string]$ReportDir = '',
  [string]$ConfigFile = '',
  [string]$NotifyScript = (Join-Path $PSScriptRoot 'send_alert_mail.ps1'),
  [switch]$Once
)

$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot 'MAA监控配置.ps1')
$ConfigFile = Get-MonitorConfigPath -ConfigFile $ConfigFile
$cfg = Get-MonitorConfig -ConfigFile $ConfigFile
if (-not $AdbPath) { $AdbPath = [string]$cfg.AdbPath }
if (-not $MuMuManager) { $MuMuManager = [string]$cfg.MuMuManager }
if (-not $AsstLog) { $AsstLog = [string]$cfg.AsstLog }
if (-not $ReportDir) { $ReportDir = [string]$cfg.Workspace }
. (Join-Path $PSScriptRoot 'maa-network-schedule.ps1')
$stateDirForPause = [string]$cfg.StateDir
if (-not $stateDirForPause) { $stateDirForPause = Join-Path $PSScriptRoot 'maa-monitor-state' }
$PauseFlag = Join-Path $stateDirForPause 'paused.flag'
Add-Type -AssemblyName System.Drawing
Add-Type -ReferencedAssemblies System.Drawing @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Text;

public class DeployWatch {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr h, IntPtr hdc, uint flags);
  public struct RECT { public int L,T,R,B; }

  static double[] lastSig = null;
  public static void Reset() { lastSig = null; }

  public static IntPtr FindGame(uint pid, string match) {
    IntPtr found = IntPtr.Zero;
    EnumWindows((h,l)=>{
      uint p; GetWindowThreadProcessId(h, out p);
      if (p == pid && IsWindowVisible(h)) {
        var sb = new StringBuilder(256); GetWindowText(h, sb, 256);
        if (sb.ToString().IndexOf(match, StringComparison.OrdinalIgnoreCase) >= 0) { found = h; return false; }
      }
      return true;
    }, IntPtr.Zero);
    return found;
  }

  public static string Title(IntPtr h) { var sb = new StringBuilder(256); GetWindowText(h, sb, 256); return sb.ToString(); }

  public static IntPtr FindAny(string match) {
    IntPtr found = IntPtr.Zero; long best = 0;
    EnumWindows((h,l)=>{
      if (!IsWindowVisible(h)) return true;
      var sb = new StringBuilder(256); GetWindowText(h, sb, 256); string t = sb.ToString();
      if (t.Length > 0 && t.IndexOf(match, StringComparison.OrdinalIgnoreCase) >= 0) {
        RECT r; if (GetWindowRect(h, out r)) {
          long a = (long)(r.R - r.L) * (r.B - r.T);
          if (a > best) { best = a; found = h; }
        }
      }
      return true;
    }, IntPtr.Zero);
    return found;
  }
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int n);
  public static bool EnsureVisible(IntPtr h) {
    RECT r; if (!GetWindowRect(h, out r)) return false;
    if (r.L <= -30000 || r.R <= r.L + 200) { ShowWindow(h, 4); return true; }
    return false;
  }

  public static Bitmap Capture(IntPtr h) {
    RECT r; if (!GetWindowRect(h, out r)) return null;
    int w = r.R - r.L, hh = r.B - r.T;
    if (w <= 0 || hh <= 0) return null;
    var bmp = new Bitmap(w, hh, PixelFormat.Format32bppArgb);
    using (var g = Graphics.FromImage(bmp)) {
      IntPtr hdc = g.GetHdc();
      bool ok = PrintWindow(h, hdc, 2);
      g.ReleaseHdc(hdc);
      if (!ok) { hdc = g.GetHdc(); PrintWindow(h, hdc, 0); g.ReleaseHdc(hdc); }
    }
    return bmp;
  }

  public static double[] Step(IntPtr h, int gw, int gh, int topSkip) {
    var bmp = Capture(h);
    if (bmp == null) return null;
    return StepBitmap(bmp, gw, gh, topSkip);
  }

  public static double[] StepBitmap(Bitmap bmp, int gw, int gh, int topSkip) {
    int w = bmp.Width, h = bmp.Height;
    if (w < 200 || h < 100) return new double[] { -1, 0, 0 };
    if (topSkip < 0 || topSkip > h - 50) topSkip = 0;
    var rect = new Rectangle(0, 0, w, h);
    var data = bmp.LockBits(rect, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
    int stride = data.Stride;
    byte[] bytes = new byte[stride * h];
    Marshal.Copy(data.Scan0, bytes, 0, bytes.Length);
    bmp.UnlockBits(data);

    double[] sig = new double[gw * gh];
    for (int by = 0; by < gh; by++) {
      int y0 = by * h / gh, y1 = (by + 1) * h / gh;
      for (int bx = 0; bx < gw; bx++) {
        int x0 = bx * w / gw, x1 = (bx + 1) * w / gw;
        long sum = 0; int n = 0;
        for (int y = y0; y < y1; y += 2) {
          int off = y * stride + x0 * 4;
          for (int x = x0; x < x1; x += 2) {
            byte b = bytes[off], g = bytes[off + 1], r = bytes[off + 2];
            sum += (r * 30 + g * 59 + b * 11) / 100;
            n++; off += 8;
          }
        }
        sig[by * gw + bx] = n > 0 ? (double)sum / n : 0;
      }
    }
    double mad = -1;
    if (lastSig != null) {
      double s = 0;
      for (int i = 0; i < sig.Length; i++) s += Math.Abs(sig[i] - lastSig[i]);
      mad = s / sig.Length;
    }
    lastSig = sig;

    int ch = h - topSkip; if (ch < 10) ch = h;
    int ox0 = (int)(w * 0.30), ox1 = (int)(w * 0.60);
    int oy0 = topSkip, oy1 = topSkip + (int)(ch * 0.14);
    long oCnt = 0, oN = 0;
    for (int y = oy0; y < oy1; y++) {
      int off = y * stride + ox0 * 4;
      for (int x = ox0; x < ox1; x++) {
        byte b = bytes[off], g = bytes[off + 1], r = bytes[off + 2];
        if (r > 120 && g > 60 && b < 95 && r > b + 40) oCnt++;
        oN++; off += 4;
      }
    }
    double orangePct = oN > 0 ? 100.0 * oCnt / oN : 0;

    int yx0 = (int)(w * 0.15), yx1 = (int)(w * 0.92);
    int yy0 = topSkip + (int)(ch * 0.13), yy1 = topSkip + (int)(ch * 0.88);
    long yCnt = 0, yN = 0;
    for (int y = yy0; y < yy1; y += 2) {
      int off = y * stride + yx0 * 4;
      for (int x = yx0; x < yx1; x += 2) {
        byte b = bytes[off], g = bytes[off + 1], r = bytes[off + 2];
        if (r > 150 && g > 110 && b < 100 && r > b + 60) yCnt++;
        yN++; off += 8;
      }
    }
    double yellowPct = yN > 0 ? 100.0 * yCnt / yN : 0;

    // paused overlay: big centered "PAUSE" text, dimmed map (band contrast)
    int px0 = (int)(w * 0.37), px1 = (int)(w * 0.60);
    int py0 = topSkip + (int)(ch * 0.405), py1 = topSkip + (int)(ch * 0.50);
    int uy0 = topSkip + (int)(ch * 0.30), uy1 = topSkip + (int)(ch * 0.385);
    int dy0 = topSkip + (int)(ch * 0.52), dy1 = topSkip + (int)(ch * 0.62);
    double cBand = NeutralBright(bytes, stride, px0, px1, py0, py1);
    double uBand = NeutralBright(bytes, stride, px0, px1, uy0, uy1);
    double dBand = NeutralBright(bytes, stride, px0, px1, dy0, dy1);
    bool paused = (cBand >= 20.0) && ((uBand + dBand) <= 10.0);
    double pauseScore = cBand / (uBand + dBand + 1.0);
    return new double[] { mad, orangePct, yellowPct, paused ? 1 : 0, pauseScore, cBand };
  }

  static double NeutralBright(byte[] bytes, int stride, int x0, int x1, int y0, int y1) {
    long cnt = 0, n = 0;
    for (int y = y0; y < y1; y += 2) {
      int off = y * stride + x0 * 4;
      for (int x = x0; x < x1; x += 2) {
        byte b = bytes[off], g = bytes[off + 1], r = bytes[off + 2];
        if (r > 135 && g > 135 && b > 135) {
          int mx = Math.Max(r, Math.Max(g, b)), mn = Math.Min(r, Math.Min(g, b));
          if (mx - mn < 30) cnt++;
        }
        n++; off += 8;
      }
    }
    return n > 0 ? 100.0 * cnt / n : 0;
  }
}
'@

function Get-MumuInfo {
  if (-not $MuMuManager -or -not (Test-Path -LiteralPath $MuMuManager)) { return $null }
  $o = Join-Path $ReportDir '_mm_deploy_info.json'
  $e = Join-Path $ReportDir '_mm_deploy_err.txt'
  Remove-Item $o, $e -ErrorAction SilentlyContinue
  try {
    $p = Start-Process -FilePath $MuMuManager -ArgumentList 'info', '-v', '0' -NoNewWindow -PassThru -RedirectStandardOutput $o -RedirectStandardError $e
    if (-not $p.WaitForExit(8000)) { try { $p.Kill() } catch {}; return $null }
    if (Test-Path $o) {
      $raw = Get-Content -LiteralPath $o -Raw -Encoding UTF8
      if ($raw) { return ($raw | ConvertFrom-Json) }
    }
  } catch {}
  return $null
}

function Get-AdbTarget {
  $info = Get-MumuInfo
  if ($info -and $info.adb_port) { return ("127.0.0.1:" + $info.adb_port) }
  if ($cfg.AdbAddress) { return [string]$cfg.AdbAddress }
  return '127.0.0.1:16384'
}

function Invoke-AdbTap([string]$target, [int]$x, [int]$y) {
  $o = Join-Path $ReportDir '_adb_tap_out.txt'
  $e = Join-Path $ReportDir '_adb_tap_err.txt'
  Remove-Item $o, $e -ErrorAction SilentlyContinue
  try {
    $p = Start-Process -FilePath $AdbPath -ArgumentList @('-s', $target, 'shell', 'input', 'tap', "$x", "$y") -NoNewWindow -PassThru -RedirectStandardOutput $o -RedirectStandardError $e
    if (-not $p.WaitForExit(12000)) { try { $p.Kill() } catch {}; return 'TIMEOUT' }
  } catch { return ('ERROR ' + $_.Exception.Message) }
  $err = ''
  if (Test-Path $e) { $err = (Get-Content -LiteralPath $e -Raw -ErrorAction SilentlyContinue) }
  if ($err -and $err.Trim()) { return ('ERR ' + $err.Trim()) }
  return 'OK'
}

function Get-LastMaaClick {
  if (-not (Test-Path -LiteralPath $AsstLog)) { return $null }
  try {
    $fs = [System.IO.File]::Open($AsstLog, 'Open', 'Read', 'ReadWrite')
    try {
      $start = [Math]::Max(0, [long]$fs.Length - 4000000)
      [void]$fs.Seek($start, 'Begin')
      $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
      $tail = $sr.ReadToEnd(); $sr.Dispose()
    } finally { $fs.Dispose() }
    $lines = $tail -split "`r?`n"
    $re = '^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})\.\d+\].*Click with scaled coordinates'
    $last = $null
    foreach ($ln in $lines) {
      if ($ln -match $re) { $last = $Matches[1] }
    }
    if ($last) { return [datetime]::ParseExact($last, 'yyyy-MM-dd HH:mm:ss', $null) }
  } catch {}
  return $null
}

function Get-GameWindow([uint32]$procId) {
  $match = '安卓设备'
  if ($cfg.GameWindowMatch) { $match = [string]$cfg.GameWindowMatch }
  if ($procId) {
    $h = [DeployWatch]::FindGame($procId, $match)
    if ($h -ne [IntPtr]::Zero) { return $h }
    $h = [DeployWatch]::FindGame($procId, 'MuMu安卓设备')
    if ($h -ne [IntPtr]::Zero) { return $h }
  }
  return [DeployWatch]::FindAny($match)
}

function Log([string]$msg) {
  Write-Output ("[" + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + "] " + $msg)
}

# click candidates in 1920x1080 game coordinates (outside the diamond, away from center and bottom card area)
$candidates = @(@(1651, 594), @(1536, 324), @(1670, 864))

$shotDir = Join-Path $ReportDir 'deploy_watch_shots'
if (-not (Test-Path $shotDir)) { New-Item -ItemType Directory -Path $shotDir -Force | Out-Null }

$staticCount = 0
$staticHist = New-Object System.Collections.ArrayList
$clickIndex = 0
$lastClickAt = [datetime]::MinValue
$lastEmailAt = [datetime]::MinValue
$pauseStreak = 0
$pollCount = 0
[DeployWatch]::Reset()

while ($true) {
  if (-not $Once) { Start-Sleep -Seconds $PollSeconds }
  if (-not $Once -and (Test-Path -LiteralPath $PauseFlag)) {
    if ($staticCount -ne 0) { Log 'auto takeover paused, skip deploy watch' }
    $staticCount = 0; $staticHist.Clear(); [DeployWatch]::Reset()
    continue
  }
  if (-not $Once -and (Test-NetworkCut -ConfigFile $ConfigFile)) {
    if ($staticCount -ne 0) { Log 'network cut window, skip deploy watch' }
    $staticCount = 0; $staticHist.Clear(); [DeployWatch]::Reset()
    continue
  }
  $info = Get-MumuInfo
  $mumuPid = 0
  if ($info -and $info.pid) { $mumuPid = [uint32]$info.pid }
  if (-not $mumuPid) {
    $proc = Get-Process -Name 'MuMuNxDevice' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($proc) { $mumuPid = [uint32]$proc.Id }
  }
  $hwnd = Get-GameWindow $mumuPid
  if ($hwnd -eq [IntPtr]::Zero) {
    if ($staticCount -ne 0) { Log 'game window not found, reset' }
    if ($Once) { Log ("game window not found: mumuPid=" + $mumuPid) }
    $staticCount = 0; $staticHist.Clear(); [DeployWatch]::Reset()
    if ($Once) { break }
    continue
  }
  try { if ([DeployWatch]::EnsureVisible($hwnd)) { Start-Sleep -Milliseconds 400 } } catch {}
  $m = [DeployWatch]::Step($hwnd, 96, 54, 40)
  if ($m -eq $null) { if ($Once) { Log ("capture failed: hwnd=" + $hwnd) }; $staticCount = 0; $staticHist.Clear(); if ($Once) { break }; continue }
  $mad = $m[0]; $orange = $m[1]; $yellow = $m[2]
  $paused = ($m.Count -ge 4 -and $m[3] -ge 0.5)
  $pauseScore = 0.0; $pauseBand = 0.0
  if ($m.Count -ge 6) { $pauseScore = $m[4]; $pauseBand = $m[5] }
  $inBattle = ($orange -ge $OrangeMin)
  $deployUi = ($yellow -ge $YellowMin)
  $static = ($mad -ge 0) -and ($mad -lt $MadThreshold) -and (-not $paused)
  $maaAge = 9999.0
  if ($inBattle -and ($static -or $paused)) {
    $lastClickProbe = Get-LastMaaClick
    if ($lastClickProbe) { $maaAge = ((Get-Date) - $lastClickProbe).TotalSeconds }
  }
  $maaIdle = ($maaAge -gt $MaaIdleSeconds)
  [void]$staticHist.Add([bool]($static -and $inBattle -and $maaIdle))
  if ($staticHist.Count -gt $StaticWindow) { $staticHist.RemoveAt(0) }
  $staticCount = 0
  foreach ($q in $staticHist) { if ($q) { $staticCount++ } }
  if ($paused -and $inBattle) { $pauseStreak++ } else { $pauseStreak = 0 }
  $pollCount++

  if ($Once) {
    Log ("mad={0:N2} orange={1:N3}% yellow={2:N3}% battle={3} deployUi={4} static={5} staticCount={6} maaAge={7:N0}s paused={8} pauseScore={9:N1} pauseBand={10:N1}% hwnd={11}" -f $mad, $orange, $yellow, $inBattle, $deployUi, $static, $staticCount, $maaAge, $paused, $pauseScore, $pauseBand, $hwnd)
    break
  }

  if (($pollCount % 25) -eq 0) {
    Log ("heartbeat mad={0:N2} orange={1:N3}% yellow={2:N3}% battle={3} deployUi={4} staticCount={5} maaAge={6:N0}s paused={7} pauseScore={8:N1}" -f $mad, $orange, $yellow, $inBattle, $deployUi, $staticCount, $maaAge, $paused, $pauseScore)
  }

  if ($paused -and $inBattle -and $pauseStreak -ge 2 -and $maaIdle) {
    $nowP = Get-Date
    if (($nowP - $lastClickAt).TotalSeconds -ge $CooldownSeconds) {
      $lastClickAt = $nowP
      $stampP = $nowP.ToString('yyyyMMdd_HHmmss')
      $shotP1 = Join-Path $shotDir ("pause_resume_" + $stampP + ".png")
      $shotP2 = Join-Path $shotDir ("pause_resume_" + $stampP + "_after.png")
      try {
        $bp = [DeployWatch]::Capture($hwnd)
        if ($bp) { $bp.Save($shotP1, [System.Drawing.Imaging.ImageFormat]::Png); $bp.Dispose() }
      } catch {}
      $targetP = Get-AdbTarget
      Log ("PAUSE detected mad={0:N2} pauseScore={1:N1} pauseBand={2:N1}% -> clicking resume button at 1800,75 adb={3}" -f $mad, $pauseScore, $pauseBand, $targetP)
      $resP = Invoke-AdbTap $targetP 1800 75
      Log ("pause resume click result: " + $resP)
      Start-Sleep -Seconds 2
      $mp = [DeployWatch]::Step($hwnd, 96, 54, 40)
      $paused2 = ($mp -ne $null -and $mp.Count -ge 4 -and $mp[3] -ge 0.5)
      try {
        $bpa = [DeployWatch]::Capture($hwnd)
        if ($bpa) { $bpa.Save($shotP2, [System.Drawing.Imaging.ImageFormat]::Png); $bpa.Dispose() }
      } catch {}
      Log ("after resume-click: paused=" + $paused2)
      if (($nowP - $lastEmailAt).TotalSeconds -ge 600) {
        $psubj = Join-Path ([System.IO.Path]::GetTempPath()) ("pause_subject_" + $stampP + ".txt")
        $pbody = Join-Path ([System.IO.Path]::GetTempPath()) ("pause_body_" + $stampP + ".txt")
        $subjP = "MAA monitor: game paused, auto-resumed (" + $nowP.ToString('HH:mm:ss') + ")"
        $bodyP = "Game was PAUSED (Pause overlay detected while MAA idle " + $maaAge.ToString('N0') + "s).`r`n" +
                 ("Metrics: mad={0:N2} orange={1:N3}% pauseScore={2:N1} pauseBand={3:N1}%`r`n" -f $mad, $orange, $pauseScore, $pauseBand) +
                 "Action: clicked resume button at game coords (1800,75) target=" + $targetP + " result=" + $resP + "`r`n" +
                 ("Paused after click: " + $paused2 + "`r`n") +
                 "Screenshots attached.`r`n--- DSH deploy watch"
        [System.IO.File]::WriteAllText($psubj, $subjP, [System.Text.Encoding]::UTF8)
        [System.IO.File]::WriteAllText($pbody, $bodyP, [System.Text.Encoding]::UTF8)
        try {
          if (Test-Path -LiteralPath $NotifyScript) {
            $attachP = @($shotP1, $shotP2) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }
            & $NotifyScript -SubjectFile $psubj -BodyFile $pbody -Attach $attachP
            $lastEmailAt = $nowP
          }
        } catch { Log ("PAUSE EMAIL FAILED: " + $_.Exception.Message) }
        Remove-Item $psubj, $pbody -ErrorAction SilentlyContinue
      } else { Log 'pause email suppressed by throttle' }
      $pauseStreak = 0; $staticHist.Clear(); $staticCount = 0; [DeployWatch]::Reset()
      continue
    }
  }

  if (($staticCount -eq 1 -or $staticCount -eq 2) -and $static -and $inBattle) {
    $suspectPath = Join-Path $shotDir ("near_static_" + (Get-Date -Format 'yyyyMMdd_HHmmss') + ".png")
    try {
      $bmpS = [DeployWatch]::Capture($hwnd)
      if ($bmpS) { $bmpS.Save($suspectPath, [System.Drawing.Imaging.ImageFormat]::Png); $bmpS.Dispose() }
      Log ("near-static screenshot: " + $suspectPath)
    } catch {}
  }

  if ($staticCount -ge $StaticNeed) {
    $now = Get-Date
    if (($now - $lastClickAt).TotalSeconds -lt $CooldownSeconds) { continue }
    $pt = $candidates[$clickIndex % $candidates.Count]
    $clickIndex++
    $lastClickAt = $now
    $stamp = $now.ToString('yyyyMMdd_HHmmss')
    $shotBefore = Join-Path $shotDir ("deploy_stuck_" + $stamp + ".png")
    $shotAfter = Join-Path $shotDir ("deploy_stuck_" + $stamp + "_after.png")
    try {
      $bmp = [DeployWatch]::Capture($hwnd)
      if ($bmp) { $bmp.Save($shotBefore, [System.Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose() }
    } catch {}

    $lastClick = Get-LastMaaClick
    $lastClickStr = 'unknown'
    if ($lastClick) { $lastClickStr = $lastClick.ToString('yyyy-MM-dd HH:mm:ss') + " (age " + [int]($now - $lastClick).TotalSeconds + "s)" }

    $target = Get-AdbTarget
    Log ("TRIGGER mad={0:N2} orange={1:N3}% yellow={2:N3}% staticCount={3} clickAt={4},{5} adb={6}" -f $mad, $orange, $yellow, $staticCount, $pt[0], $pt[1], $target)
    $res = Invoke-AdbTap $target $pt[0] $pt[1]
    Log ("adb tap result: " + $res)

    Start-Sleep -Seconds 2
    $m2 = [DeployWatch]::Step($hwnd, 96, 54, 40)
    $mad2 = -1; $orange2 = -1; $yellow2 = -1
    if ($m2 -ne $null) { $mad2 = $m2[0]; $orange2 = $m2[1]; $yellow2 = $m2[2] }
    try {
      $bmp2 = [DeployWatch]::Capture($hwnd)
      if ($bmp2) { $bmp2.Save($shotAfter, [System.Drawing.Imaging.ImageFormat]::Png); $bmp2.Dispose() }
    } catch {}
    Log ("after-click mad={0:N2} orange={1:N3}% yellow={2:N3}%" -f $mad2, $orange2, $yellow2)

    $reportPath = Join-Path $ReportDir ("report_deploy_stuck_" + $stamp + ".txt")
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("MAA deploy/selection stuck watch report - " + $now.ToString('yyyy-MM-dd HH:mm:ss'))
    [void]$sb.AppendLine("=== 报告注释 ===")
    [void]$sb.AppendLine("[注释] 本报告由部署卡住监控生成：检测到战斗画面近似静止且 MAA 长时间没有点击，判定为部署或选中干员后卡住。")
    [void]$sb.AppendLine("[字段说明] mad=连续截图差异（越小越静止）；orange=顶部战斗 HUD 的橙色占比；yellow=操作高亮区域黄色占比；deployUi=是否检测到部署界面高亮。")
    [void]$sb.AppendLine("[处理说明] 监控已尝试用 adb 点击空白区域取消选中；如仍未恢复，可能触发更高级别的自动接管。")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("Detected: battle HUD + near-identical frames for " + $staticCount + " of last " + $StaticWindow + " polls (deploy highlight=" + $deployUi + ", MAA idle=" + $maaAge.ToString('N0') + "s)")
    [void]$sb.AppendLine(("Metrics before click: mad={0:N2} orange={1:N3}% yellow={2:N3}%" -f $mad, $orange, $yellow))
    [void]$sb.AppendLine("Last MAA click: " + $lastClickStr)
    [void]$sb.AppendLine("Action: adb tap at game coords (" + $pt[0] + "," + $pt[1] + ") target=" + $target + " result=" + $res)
    [void]$sb.AppendLine(("Metrics after click: mad={0:N2} orange={1:N3}% yellow={2:N3}%" -f $mad2, $orange2, $yellow2))
    [void]$sb.AppendLine("Screenshot before: " + $shotBefore)
    [void]$sb.AppendLine("Screenshot after: " + $shotAfter)
    [System.IO.File]::WriteAllText($reportPath, $sb.ToString(), [System.Text.Encoding]::UTF8)

    $subjFile = Join-Path $ReportDir ("deploy_subject_" + $stamp + ".txt")
    $bodyFile = Join-Path $ReportDir ("deploy_body_" + $stamp + ".txt")
    $subj = "MAA deploy/selection stuck - auto-clicked (" + $now.ToString('HH:mm:ss') + ")"
    $body = "DSH deploy watch detected near-static battle frames with MAA idle (likely 0.1x deploy/selection slow state) and clicked a safe area outside the diamond at game coords (" + $pt[0] + "," + $pt[1] + ").`r`n`r`n" +
            ("Metrics before: mad={0:N2} orange={1:N3}% yellow={2:N3}%`r`n" -f $mad, $orange, $yellow) +
            "Last MAA click: " + $lastClickStr + "`r`n" +
            "adb tap result: " + $res + "`r`n" +
            ("Metrics after: mad={0:N2} orange={1:N3}% yellow={2:N3}%`r`n`r`n" -f $mad2, $orange2, $yellow2) +
            "Report and screenshots are attached.`r`n--- DSH deploy watch"
    [System.IO.File]::WriteAllText($subjFile, $subj, [System.Text.Encoding]::UTF8)
    [System.IO.File]::WriteAllText($bodyFile, $body, [System.Text.Encoding]::UTF8)
    if (($now - $lastEmailAt).TotalSeconds -ge 600) {
      try {
        if (Test-Path -LiteralPath $NotifyScript) {
          $attach = @($reportPath, $shotBefore, $shotAfter) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }
          & $NotifyScript -SubjectFile $subjFile -BodyFile $bodyFile -Attach $attach
          $lastEmailAt = $now
        } else { Log ("NOTIFY SCRIPT MISSING: " + $NotifyScript) }
      } catch { Log ("EMAIL FAILED: " + $_.Exception.Message) }
    } else { Log 'deploy email suppressed by throttle' }
    $staticCount = 0
    $staticHist.Clear()
    [DeployWatch]::Reset()
  }
}
