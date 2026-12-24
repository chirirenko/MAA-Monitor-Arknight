param(
  [string]$ProcessName = 'MAA',
  [double]$RelX = 0.1975,
  [double]$RelY = 0.869,
  [string]$OutFile = ''
)
Add-Type @'
using System; using System.Runtime.InteropServices; using System.Text;
public class TcClick {
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint dx, uint dy, uint data, UIntPtr extra);
  [DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);
  [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
  public struct RECT { public int L,T,R,B; }
  public static void ForceForeground(IntPtr h) {
    if (IsIconic(h)) { ShowWindow(h, 9); }
    // Alt tap to satisfy foreground lock
    keybd_event(0x12, 0, 0, UIntPtr.Zero);
    keybd_event(0x12, 0, 2, UIntPtr.Zero);
    uint fgPid; GetWindowThreadProcessId(GetForegroundWindow(), out fgPid);
    uint cur = GetCurrentThreadId();
    AttachThreadInput(cur, fgPid, true);
    ShowWindow(h, 6); // minimize
    System.Threading.Thread.Sleep(150);
    ShowWindow(h, 9); // restore -> activates
    SetForegroundWindow(h);
    AttachThreadInput(cur, fgPid, false);
    System.Threading.Thread.Sleep(400);
    SetForegroundWindow(h);
    System.Threading.Thread.Sleep(300);
  }
}
'@
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
$p = Get-Process -Name $ProcessName -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
if (-not $p) { 'MAA_PROCESS_NOT_FOUND'; exit 1 }
$h = $p.MainWindowHandle
[TcClick]::ForceForeground($h)
$fg = [TcClick]::GetForegroundWindow()
"fg_is_target=$($fg -eq $h) fg=$fg target=$h"
$r = New-Object TcClick+RECT
[void][TcClick]::GetWindowRect($h, [ref]$r)
$w = $r.R - $r.L; $hh = $r.B - $r.T
$x = [int]($r.L + $w * $RelX); $y = [int]($r.T + $hh * $RelY)
[void][TcClick]::SetCursorPos($x, $y)
Start-Sleep -Milliseconds 200
[TcClick]::mouse_event(2, 0, 0, 0, [UIntPtr]::Zero)
Start-Sleep -Milliseconds 60
[TcClick]::mouse_event(4, 0, 0, 0, [UIntPtr]::Zero)
"clicked $x,$y rel=$RelX,$RelY rect=$($r.L),$($r.T),$($r.R),$($r.B) size=${w}x${hh}"
Start-Sleep -Milliseconds 800
if ($OutFile) {
  $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
  $bmp = New-Object System.Drawing.Bitmap $b.Width, $b.Height
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.CopyFromScreen($b.Location, [System.Drawing.Point]::Empty, $b.Size)
  $bmp.Save($OutFile, [System.Drawing.Imaging.ImageFormat]::Png)
  $g.Dispose(); $bmp.Dispose()
  "saved $OutFile"
}
