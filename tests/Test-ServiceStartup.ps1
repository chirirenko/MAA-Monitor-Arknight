$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$script:checkCount = 0
$script:failures = New-Object System.Collections.Generic.List[string]
function Assert-True([bool]$Condition, [string]$Message) {
  $script:checkCount++
  if ($Condition) { Write-Host ('PASS ' + $Message) }
  else { Write-Host ('FAIL ' + $Message); $script:failures.Add($Message) }
}
function Assert-Equal($Actual, $Expected, [string]$Message) {
  $ok = ($null -eq $Actual -and $null -eq $Expected) -or ($null -ne $Actual -and $null -ne $Expected -and [string]$Actual -ceq [string]$Expected)
  Assert-True $ok ($Message + ' (expected=[' + [string]$Expected + '] actual=[' + [string]$Actual + '])')
}

# This launches the real service and its real child scripts, but every path is
# redirected to an isolated temporary sandbox. No mailbox or MAA is available
# there, so no real email or game action can be triggered.
$sandbox = Join-Path ([IO.Path]::GetTempPath()) ('maa-monitor-startup-test-' + [guid]::NewGuid().ToString('N'))
$serviceProc = $null
try {
  $state = Join-Path $sandbox 'state'
  $workspace = Join-Path $sandbox 'workspace'
  $logs = Join-Path $state 'logs'
  New-Item -ItemType Directory -Path $workspace,$logs -Force | Out-Null
  $utf8 = New-Object System.Text.UTF8Encoding($false)
  $guiLog = Join-Path $sandbox 'gui.log'
  $asstLog = Join-Path $sandbox 'asst.log'
  [IO.File]::WriteAllText($guiLog, '', $utf8)
  [IO.File]::WriteAllText($asstLog, '', $utf8)
  $receipt = Join-Path $sandbox 'mail-config.json'
  $sandboxCfg = [ordered]@{
    Workspace = $workspace
    StateDir = $state
    MaaExe = (Join-Path $sandbox 'no-MAA.exe')
    MaaProcessName = '__MAA_MONITOR_TEST_NO_PROCESS__'
    GuiLog = $guiLog
    AsstLog = $asstLog
    AdbPath = ''
    MuMuManager = ''
    AdbAddress = '127.0.0.1:65530'
    AutoStartEmulator = $false
    AutoRestartGame = $false
    AutoRestartMaa = $false
    MailConfigFile = $receipt
    MailPollSeconds = 1
    CheckIntervalSeconds = 1
    NetworkMode = 'home'
    NetworkCutDays = @()
    NetworkSleepAsk = $false
    NetworkWakeAsk = $false
    IdleAutoRecoverSeconds = 99999
    MissingMaaSeconds = 99999
    MaaHungSeconds = 99999
    MonitorStallMinutes = 99999
    StallAsstMinutes = 99999
    MaintenanceStart = '04:00'
    MaintenanceEnd = '04:10'
    MaintenanceRecoverTime = '04:10'
  }
  $configPath = Join-Path $sandbox 'monitor.json'
  [IO.File]::WriteAllText($configPath, ($sandboxCfg | ConvertTo-Json -Depth 5), $utf8)
  $servicePath = Join-Path $repo 'MAA监控服务.ps1'
  $stdout = Join-Path $sandbox 'service.stdout.txt'
  $stderr = Join-Path $sandbox 'service.stderr.txt'
  $serviceProc = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $servicePath, '-ConfigFile', $configPath) -WindowStyle Hidden -PassThru -RedirectStandardOutput $stdout -RedirectStandardError $stderr
  $heartbeatFile = Join-Path $state 'heartbeat.json'
  $first = $null
  $deadline = (Get-Date).AddSeconds(20)
  while ((Get-Date) -lt $deadline) {
    if ($serviceProc.HasExited) { break }
    if (Test-Path -LiteralPath $heartbeatFile) {
      try { $first = Get-Content -LiteralPath $heartbeatFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch {}
      if ($first) { break }
    }
    Start-Sleep -Milliseconds 300
  }
  Assert-True (-not $serviceProc.HasExited) 'real service stays alive on a fresh package without mail-config.json'
  Assert-True ($null -ne $first) 'service writes a heartbeat with mailbox preflight results'
  if (-not $first -or $serviceProc.HasExited) {
    if (Test-Path -LiteralPath $stderr) { Write-Host ('SERVICE STDERR: ' + [IO.File]::ReadAllText($stderr)) }
    throw 'service did not become healthy in the sandbox'
  }
  $servicePid = [int]$first.pid
  Assert-True ($servicePid -gt 0) 'heartbeat identifies the service process'
  Assert-True (-not [bool]$first.mailConfigured) 'heartbeat reports missing mailbox configuration'
  Assert-True ([string]$first.mailMessage -like '*mail-config.json*') 'heartbeat explains missing mail-config.json'
  $inbox1 = $first.children.inbox
  Assert-True ([bool]$inbox1.disabled) 'inbox child is marked disabled'
  Assert-Equal $inbox1.state 'disabled' 'inbox heartbeat state is disabled'
  Assert-True (-not [bool]$inbox1.alive) 'disabled inbox is not alive'
  Assert-Equal $inbox1.pid 0 'disabled inbox has no pid'
  Assert-Equal $inbox1.nextRetry '' 'disabled inbox has no retry time'
  foreach ($name in @('event', 'stall', 'maint', 'deploy', 'net')) {
    $child = $first.children.$name
    Assert-True ([bool]$child.alive) ($name + ' child is alive when inbox config is missing')
    Assert-Equal $child.state 'running' ($name + ' child heartbeat state is running')
    Assert-True ([int]$child.pid -gt 0) ($name + ' child has a pid')
  }
  $otherPids = @{}
  foreach ($name in @('event', 'stall', 'maint', 'deploy', 'net')) { $otherPids[$name] = [int]$first.children.$name.pid }

  Start-Sleep -Seconds 7
  Assert-True (-not $serviceProc.HasExited) 'service remains alive after multiple supervision ticks'
  $second = Get-Content -LiteralPath $heartbeatFile -Raw -Encoding UTF8 | ConvertFrom-Json
  Assert-Equal $second.children.inbox.state 'disabled' 'inbox stays disabled without restart attempt'
  Assert-True (-not [bool]$second.children.inbox.alive) 'inbox remains stopped'
  Assert-Equal $second.children.inbox.pid 0 'inbox pid remains zero'
  Assert-Equal $second.children.inbox.nextRetry '' 'inbox never enters retry backoff'
  foreach ($name in @('event', 'stall', 'maint', 'deploy', 'net')) {
    Assert-Equal $second.children.$name.pid $otherPids[$name] ($name + ' child was not restarted during inbox failure')
  }

  $serviceLog = ''
  $eventsText = ''
  if (Test-Path -LiteralPath (Join-Path $state 'service.log')) { $serviceLog = [IO.File]::ReadAllText((Join-Path $state 'service.log'), [Text.Encoding]::UTF8) }
  if (Test-Path -LiteralPath (Join-Path $state 'events.jsonl')) { $eventsText = [IO.File]::ReadAllText((Join-Path $state 'events.jsonl'), [Text.Encoding]::UTF8) }
  Assert-True (-not ($serviceLog -match 'started monitor inbox')) 'service never spawns inbox without mail configuration'
  Assert-Equal ([regex]::Matches($eventsText, '"type":"inbox-disabled"').Count) 1 'disabled inbox recorded once rather than every tick'
  Assert-True (-not (Test-Path -LiteralPath (Join-Path $logs 'inbox.log'))) 'no inbox stdout log is created'
  Assert-True (-not (Test-Path -LiteralPath (Join-Path $logs 'inbox.err.log'))) 'no unhandled inbox error log is created'
  Assert-True (-not ($eventsText -match 'inbox-exit')) 'disabled inbox is not reported as a transient exit'
  Assert-Equal ([regex]::Matches($eventsText, '"type":"service-start"').Count) 1 'service started only once'

  [IO.File]::WriteAllText((Join-Path $state 'stop.flag'), 'test cleanup', $utf8)
  $stopped = $false
  try { $stopped = $serviceProc.WaitForExit(15000) } catch {}
  Assert-True $stopped 'service exits cooperatively on stop.flag'
  if ($stopped) {
    Start-Sleep -Milliseconds 700
    $left = @()
    try { $left = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($sandbox) }) } catch {}
    Assert-Equal $left.Count 0 'service shutdown leaves no sandbox child processes'
    $serviceLog = ''
    if (Test-Path -LiteralPath (Join-Path $state 'service.log')) { $serviceLog = [IO.File]::ReadAllText((Join-Path $state 'service.log'), [Text.Encoding]::UTF8) }
    Assert-True ($serviceLog -match 'stop\.flag detected') 'service logged its cooperative shutdown'
    $errText = ''
    try { if (Test-Path -LiteralPath $stderr) { $errText = [IO.File]::ReadAllText($stderr, [Text.Encoding]::UTF8) } } catch {}
    Assert-True ([string]::IsNullOrWhiteSpace($errText)) ('service produced no unhandled stderr output: ' + $errText.Trim())
  }
} catch {
  Write-Host ('TEST ERROR: ' + $_.Exception.Message)
  Write-Host $_.ScriptStackTrace
  $script:failures.Add('unhandled test exception')
} finally {
  try { if (Test-Path -LiteralPath $state) { [IO.File]::WriteAllText((Join-Path $state 'stop.flag'), 'test cleanup', (New-Object System.Text.UTF8Encoding($false))) } } catch {}
  if ($serviceProc) {
    try { [void]$serviceProc.WaitForExit(10000) } catch {}
    try { if (-not $serviceProc.HasExited) { Stop-Process -Id $serviceProc.Id -Force -ErrorAction SilentlyContinue } } catch {}
  }
  try {
    $left = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($sandbox) })
    foreach ($lp in $left) { try { Stop-Process -Id $lp.ProcessId -Force -ErrorAction SilentlyContinue } catch {} }
  } catch {}
  if (Test-Path -LiteralPath $sandbox) {
    try { Remove-Item -LiteralPath $sandbox -Recurse -Force -ErrorAction Stop } catch { Write-Host ('WARN cleanup: ' + $_.Exception.Message) }
  }
}
Write-Host ('Checks: ' + $script:checkCount + ', failures: ' + $script:failures.Count)
if ($script:failures.Count -gt 0) { exit 1 }
exit 0
