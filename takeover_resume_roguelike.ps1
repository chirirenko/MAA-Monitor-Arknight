param(
  [string]$ProcessName = 'MAA',
  [int]$TaskIndex = -1,
  [int]$ExpectedTaskCount = -1,
  [string]$OutFile = '',
  [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
$result = [ordered]@{
  ok = $false
  stage = 'starting'
  message = ''
  time = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
  processId = 0
  windowHandle = 0
  taskIndex = $TaskIndex
  taskCount = 0
  taskName = ''
  toggle = ''
  menuItems = @()
  chosenMenu = ''
  invokeMethod = ''
}
$exitCode = 1

function Save-ResumeResult {
  if (-not $OutFile) { return }
  try {
    $dir = Split-Path -Parent $OutFile
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [System.IO.File]::WriteAllText($OutFile, ($result | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($true)))
  } catch {}
}

Add-Type @'
using System;
using System.Runtime.InteropServices;
public class TakeoverResumeNative {
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint dx, uint dy, uint data, UIntPtr extra);
  [DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);
  [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
  public static void ForceForeground(IntPtr h) {
    if (IsIconic(h)) { ShowWindow(h, 9); }
    keybd_event(0x12, 0, 0, UIntPtr.Zero);
    keybd_event(0x12, 0, 2, UIntPtr.Zero);
    uint fgPid; GetWindowThreadProcessId(GetForegroundWindow(), out fgPid);
    uint cur = GetCurrentThreadId();
    AttachThreadInput(cur, fgPid, true);
    ShowWindow(h, 6);
    System.Threading.Thread.Sleep(150);
    ShowWindow(h, 9);
    SetForegroundWindow(h);
    AttachThreadInput(cur, fgPid, false);
    System.Threading.Thread.Sleep(400);
    SetForegroundWindow(h);
    System.Threading.Thread.Sleep(300);
  }
  public static void RightClick(int x, int y) {
    SetCursorPos(x, y);
    System.Threading.Thread.Sleep(180);
    mouse_event(0x0008, 0, 0, 0, UIntPtr.Zero);
    System.Threading.Thread.Sleep(70);
    mouse_event(0x0010, 0, 0, 0, UIntPtr.Zero);
  }
  public static void LeftClick(int x, int y) {
    SetCursorPos(x, y);
    System.Threading.Thread.Sleep(180);
    mouse_event(0x0002, 0, 0, 0, UIntPtr.Zero);
    System.Threading.Thread.Sleep(70);
    mouse_event(0x0004, 0, 0, 0, UIntPtr.Zero);
  }
  public static void Escape() {
    keybd_event(0x1B, 0, 0, UIntPtr.Zero);
    keybd_event(0x1B, 0, 2, UIntPtr.Zero);
  }
}
'@
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes

try {
  $AE = [System.Windows.Automation.AutomationElement]
  $TS = [System.Windows.Automation.TreeScope]
  $CT = [System.Windows.Automation.ControlType]
  $result.stage = 'find-process'
  $proc = Get-Process -Name $ProcessName -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
  if (-not $proc) { throw 'process-not-found' }
  $result.processId = $proc.Id
  $hwnd = [IntPtr]$proc.MainWindowHandle
  $result.windowHandle = [long]$hwnd
  $root = $AE::FromHandle($hwnd)
  if (-not $root) { throw 'main-window-not-accessible' }

  $result.stage = 'find-task-list'
  $listCond = New-Object System.Windows.Automation.PropertyCondition($AE::AutomationIdProperty, 'TaskList')
  $taskList = $root.FindFirst($TS::Descendants, $listCond)
  if (-not $taskList) { throw 'task-list-not-found' }
  $itemCond = New-Object System.Windows.Automation.PropertyCondition($AE::ControlTypeProperty, $CT::ListItem)
  $items = $taskList.FindAll($TS::Children, $itemCond)
  $result.taskCount = $items.Count
  if ($ExpectedTaskCount -ge 0 -and $items.Count -ne $ExpectedTaskCount) { throw 'task-count-mismatch' }
  if ($TaskIndex -lt 0 -or $TaskIndex -ge $items.Count) { throw 'task-index-out-of-range' }
  $item = $items.Item($TaskIndex)

  $result.stage = 'check-target-toggle'
  $scroll = $null
  if ($item.TryGetCurrentPattern([System.Windows.Automation.ScrollItemPattern]::Pattern, [ref]$scroll)) {
    try { $scroll.ScrollIntoView(); Start-Sleep -Milliseconds 200 } catch {}
  }
  $checkCond = New-Object System.Windows.Automation.PropertyCondition($AE::ControlTypeProperty, $CT::CheckBox)
  $check = $item.FindFirst($TS::Descendants, $checkCond)
  if (-not $check) { throw 'target-checkbox-not-found' }
  $result.taskName = [string]$check.Current.Name
  $toggle = $null
  if (-not $check.TryGetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern, [ref]$toggle)) { throw 'target-toggle-pattern-unavailable' }
  $result.toggle = [string]$toggle.Current.ToggleState
  if ($result.toggle -ne 'On') { throw 'target-task-not-enabled-in-ui' }
  if ($DryRun) {
    $result.ok = $true
    $result.stage = 'verified'
    $result.invokeMethod = 'dry-run'
    $exitCode = 0
    return
  }

  $result.stage = 'bring-maa-foreground'
  if ([TakeoverResumeNative]::GetForegroundWindow() -ne $hwnd) { [TakeoverResumeNative]::ForceForeground($hwnd) }
  if ([TakeoverResumeNative]::GetForegroundWindow() -ne $hwnd) { throw 'foreground-failed' }
  Start-Sleep -Milliseconds 500

  $result.stage = 'open-task-context-menu'
  $menuCandidates = @('单次运行', 'Run Once', '單次執行', '1回実行', '1회 실행')
  $pidCond = New-Object System.Windows.Automation.PropertyCondition($AE::ProcessIdProperty, [int]$proc.Id)
  $menuTypeCond = New-Object System.Windows.Automation.PropertyCondition($AE::ControlTypeProperty, $CT::MenuItem)
  $menuCond = New-Object System.Windows.Automation.AndCondition($pidCond, $menuTypeCond)
  $enabledMenu = @()
  # 窗口刚激活时第一次右键偶尔不能弹出菜单；仅在确实没找到菜单时重试，不能重复触发已出现的菜单。
  for ($attempt = 1; $attempt -le 3 -and $enabledMenu.Count -eq 0; $attempt++) {
    $rect = $item.Current.BoundingRectangle
    $rx = [double]$rect.X; $ry = [double]$rect.Y; $rw = [double]$rect.Width; $rh = [double]$rect.Height
    if ($item.Current.IsOffscreen -or [double]::IsNaN($rx) -or [double]::IsInfinity($rx) -or $rw -le 0 -or $rh -le 0) { throw 'target-row-has-no-clickable-rect' }
    $cx = [int]($rx + $rw / 2.0)
    $cy = [int]($ry + $rh / 2.0)
    [TakeoverResumeNative]::RightClick($cx, $cy)

    $result.stage = 'find-single-run-menu-item'
    $deadline = (Get-Date).AddSeconds(3)
    while ((Get-Date) -lt $deadline) {
      $foundMenu = $AE::RootElement.FindAll($TS::Descendants, $menuCond)
      $tmp = @()
      foreach ($mi in $foundMenu) {
        try {
          $mr = $mi.Current.BoundingRectangle
          if ($mi.Current.IsEnabled -and (-not $mi.Current.IsOffscreen) -and $mr.Width -gt 0 -and $mr.Height -gt 0) { $tmp += $mi }
        } catch {}
      }
      if ($tmp.Count -gt 0) { $enabledMenu = $tmp; break }
      Start-Sleep -Milliseconds 120
    }
    if ($enabledMenu.Count -eq 0) {
      try { [TakeoverResumeNative]::Escape() } catch {}
      Start-Sleep -Milliseconds 350
    }
  }
  if ($enabledMenu.Count -eq 0) { throw 'context-menu-not-found' }
  $names = @()
  foreach ($mi in $enabledMenu) { $names += [string]$mi.Current.Name }
  $result.menuItems = @($names)
  $targetMenu = $null
  foreach ($mi in $enabledMenu) {
    if ($menuCandidates -contains ([string]$mi.Current.Name).Trim()) { $targetMenu = $mi; break }
  }
  # 只点明确识别为“单次运行”的菜单项；识别不到就失败并暂停，绝不能把其它菜单首项当成续跑。
  if (-not $targetMenu) { throw 'find-single-run-menu-item' }
  $result.chosenMenu = [string]$targetMenu.Current.Name
  $mr = $targetMenu.Current.BoundingRectangle
  $mx = [int]($mr.X + $mr.Width / 2.0); $my = [int]($mr.Y + $mr.Height / 2.0)

  $result.stage = 'invoke-single-run'
  $invoked = $false
  try {
    $invoke = $null
    if ($targetMenu.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$invoke)) {
      $invoke.Invoke()
      $result.invokeMethod = 'InvokePattern'
      $invoked = $true
    }
  } catch { $result.message = 'InvokePattern: ' + $_.Exception.Message }
  if (-not $invoked) {
    [TakeoverResumeNative]::LeftClick($mx, $my)
    $result.invokeMethod = 'left-click-fallback'
  }
  $result.ok = $true
  $result.stage = 'invoked'
  $exitCode = 0
} catch {
  $result.message = $_.Exception.Message
  if ($_.Exception.Message -eq 'context-menu-not-found' -or $_.Exception.Message -eq 'find-single-run-menu-item') {
    try { [TakeoverResumeNative]::Escape() } catch {}
  }
  $exitCode = 1
} finally {
  Save-ResumeResult
}
if ($exitCode -eq 0) { exit 0 } else { exit 1 }
