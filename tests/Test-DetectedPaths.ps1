$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $repoRoot 'MAA监控配置.ps1')

$script:checkCount = 0
$script:failures = New-Object System.Collections.Generic.List[string]

function Assert-True {
  param([bool]$Condition, [string]$Message)
  $script:checkCount++
  if ($Condition) {
    Write-Host ('PASS: ' + $Message)
  } else {
    $script:failures.Add($Message)
    Write-Host ('FAIL: ' + $Message)
  }
}

$sandbox = Join-Path ([IO.Path]::GetTempPath()) ('maa-monitor-detect-test-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($sandbox)

try {
  # A custom-named directory on an arbitrary drive root must still be found.
  $rootA = Join-Path $sandbox 'rootA'
  $rootB = Join-Path $sandbox 'rootB'
  $customDir = Join-Path $rootB 'PortableTools'
  [void][IO.Directory]::CreateDirectory($rootA)
  [void][IO.Directory]::CreateDirectory($customDir)
  $expectedExe = Join-Path $customDir 'MAA.exe'
  [IO.File]::WriteAllText($expectedExe, 'test stub')

  $found = Find-MaaExeInRoots -Roots @($rootA, $rootB)
  Assert-True ($found -eq $expectedExe) 'finds MAA.exe in a custom-named top-level directory'

  $notFound = Find-MaaExeInRoots -Roots @($rootA)
  Assert-True ([string]::IsNullOrEmpty($notFound)) 'returns empty when the supplied roots contain no MAA.exe'

  $roots = @(Get-MaaSearchRoots)
  $fixedRoots = @([IO.DriveInfo]::GetDrives() | Where-Object {
    $_.DriveType -eq [IO.DriveType]::Fixed -and $_.IsReady
  } | ForEach-Object { $_.RootDirectory.FullName })
  $missingRoots = @($fixedRoots | Where-Object { $roots -notcontains $_ })
  Assert-True ($missingRoots.Count -eq 0) 'includes every ready fixed-drive root'
  Assert-True ($roots.Count -eq @($roots | Select-Object -Unique).Count) 'returns deduplicated search roots'

  # If the process path is unreadable (for example, MAA is elevated), a valid
  # existing value from the wizard must be reused to derive both log paths.
  $manualDir = Join-Path $sandbox 'ManualMAA'
  $debugDir = Join-Path $manualDir 'debug'
  [void][IO.Directory]::CreateDirectory($debugDir)
  $manualExe = Join-Path $manualDir 'MAA.exe'
  $manualGui = Join-Path $debugDir 'gui.log'
  $manualAsst = Join-Path $debugDir 'asst.log'
  [IO.File]::WriteAllText($manualExe, 'test stub')
  [IO.File]::WriteAllText($manualGui, 'gui stub')
  [IO.File]::WriteAllText($manualAsst, 'asst stub')

  $processPaths = @(Get-Process -Name 'MAA' -ErrorAction SilentlyContinue | ForEach-Object {
    try { [string]$_.Path } catch { '' }
  } | Where-Object { $_ })
  if ($processPaths.Count -eq 0) {
    $detected = Get-DetectedPaths -ExistingMaaExe ('"' + $manualExe + '"')
    Assert-True ($detected.MaaExe -eq $manualExe) 'reuses a valid quoted MAA.exe path from the wizard'
    Assert-True ($detected.GuiLog -eq $manualGui) 'derives gui.log from the existing MAA.exe path'
    Assert-True ($detected.AsstLog -eq $manualAsst) 'derives asst.log from the existing MAA.exe path'
  } else {
    Write-Host 'SKIP: running MAA exposes its path in this process, so the existing-path fallback cannot be isolated'
  }
} finally {
  Remove-Item -LiteralPath $sandbox -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ('Checks: ' + $script:checkCount + ', failures: ' + $script:failures.Count)
if ($script:failures.Count -gt 0) {
  $script:failures | ForEach-Object { Write-Host ('  - ' + $_) }
  exit 1
}
exit 0
