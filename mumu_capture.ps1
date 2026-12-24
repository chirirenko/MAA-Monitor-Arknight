param([string]$OutFile = '', [int]$ProcessId = 0, [string]$TitleMatch = '', [int]$Pick = 0)
Add-Type -AssemblyName System.Drawing
Add-Type -ReferencedAssemblies System.Drawing @'
using System; using System.Collections.Generic; using System.Runtime.InteropServices; using System.Text;
public class MuCap {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr h, IntPtr hdc, uint flags);
  public struct RECT { public int L,T,R,B; }
  public static IntPtr[] Find(uint pid, string match){
    var list = new List<IntPtr>();
    EnumWindows((h,l)=>{
      uint p; GetWindowThreadProcessId(h, out p);
      if ((pid == 0 || p == pid) && IsWindowVisible(h)) {
        var t = new StringBuilder(256); GetWindowText(h, t, 256); string s = t.ToString();
        if (s.Length > 0 && (string.IsNullOrEmpty(match) || s.IndexOf(match, StringComparison.OrdinalIgnoreCase) >= 0)) list.Add(h);
      }
      return true;
    }, IntPtr.Zero);
    return list.ToArray();
  }
  public static uint PidOf(IntPtr h){ uint p; GetWindowThreadProcessId(h, out p); return p; }
  public static string Title(IntPtr h){ var t = new StringBuilder(256); GetWindowText(h, t, 256); return t.ToString(); }
  public static bool Shot(IntPtr h, string path){
    RECT r; GetWindowRect(h, out r); int w=r.R-r.L, hh=r.B-r.T; if(w<=0||hh<=0) return false;
    using(var bmp=new System.Drawing.Bitmap(w,hh, System.Drawing.Imaging.PixelFormat.Format32bppArgb)){
      using(var g=System.Drawing.Graphics.FromImage(bmp)){ IntPtr hdc=g.GetHdc(); bool ok=PrintWindow(h,hdc,2); g.ReleaseHdc(hdc); if(!ok){ hdc=g.GetHdc(); PrintWindow(h,hdc,0); g.ReleaseHdc(hdc);} }
      bmp.Save(path, System.Drawing.Imaging.ImageFormat.Png);
    }
    return true;
  }
}
'@

$match = $TitleMatch
if (-not $match) { $match = '安卓设备' }
$handles = @()
if ($ProcessId -ne 0) { $handles = @([MuCap]::Find([uint32]$ProcessId, $match)) }
else { $handles = @([MuCap]::Find(0, $match)) }

$items = @()
foreach ($h in $handles) {
  $r = New-Object MuCap+RECT
  [void][MuCap]::GetWindowRect($h, [ref]$r)
  $area = [long]($r.R - $r.L) * ($r.B - $r.T)
  $items += [pscustomobject]@{
    Hwnd = $h; Area = $area; Title = [MuCap]::Title($h)
    L = $r.L; T = $r.T; R = $r.R; B = $r.B; Pid = [MuCap]::PidOf($h)
  }
}
$items = @($items | Sort-Object Area -Descending)

$i = 0
foreach ($it in $items) {
  $pn = ''
  try { $pn = (Get-Process -Id ([int]$it.Pid) -ErrorAction SilentlyContinue).ProcessName } catch {}
  $desc = "$pn pid=$($it.Pid) hwnd=$($it.Hwnd) title=$($it.Title) rect=$($it.L),$($it.T),$($it.R),$($it.B)"
  if ($OutFile -and $i -eq $Pick) {
    $ok = [MuCap]::Shot($it.Hwnd, $OutFile); "$desc shot=$ok path=$OutFile"
  } else { $desc }
  $i++
}
if ($items.Count -eq 0) { "no window matched title '$match'" }
