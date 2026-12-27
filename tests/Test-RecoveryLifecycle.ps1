$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$configPath = Join-Path $repoRoot 'MAA监控配置.ps1'
$workerPath = Join-Path $repoRoot 'MAA自动接管.ps1'
$servicePath = Join-Path $repoRoot 'MAA监控服务.ps1'
$centerPath = Join-Path $repoRoot 'MAA监控中心.ps1'
$panelPath = Join-Path $repoRoot 'MAA监控面板.ps1'
$mailPath = Join-Path $repoRoot 'MAA邮件应答.ps1'
$uiHelperPath = Join-Path $repoRoot 'takeover_resume_roguelike.ps1'
. $configPath

$script:checkCount = 0
$script:failures = New-Object System.Collections.Generic.List[string]

function Assert-True {
  param([bool]$Condition, [string]$Message)
  $script:checkCount++
  if ($Condition) { Write-Host ('PASS: ' + $Message) }
  else {
    $script:failures.Add($Message)
    Write-Host ('FAIL: ' + $Message)
  }
}

function Assert-Equal {
  param($Actual, $Expected, [string]$Message)
  $old = [string]$Actual
  if ($old.Length -gt 180) { $old = $old.Substring(0, 180) + '...' }
  Assert-True ($Actual -eq $Expected) ($Message + ' (expected=' + [string]$Expected + ', actual=' + $old + ')')
}

function Get-FunctionAst {
  param([string]$Path, [string]$Name)
  $tokens = $null
  $errors = $null
  $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
  if ($errors.Count -gt 0) { throw ('parse errors in ' + $Path) }
  return @($ast.FindAll({
    param($n)
    $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $Name
  }, $true) | Select-Object -First 1)
}

$sandbox = Join-Path ([IO.Path]::GetTempPath()) ('maa-monitor-lifecycle-test-' + [guid]::NewGuid().ToString('N'))
$script:StateDir = Join-Path $sandbox 'state'
[void][IO.Directory]::CreateDirectory($script:StateDir)
$script:spawned = New-Object System.Collections.Generic.List[object]
$script:svcLogs = New-Object System.Collections.Generic.List[string]

function Start-DummyWorker {
  param([string]$Kind)
  $scriptPath = Join-Path $sandbox ('dummy-' + $Kind + '-' + [guid]::NewGuid().ToString('N') + '.ps1')
  if ($Kind -eq 'cooperative') {
    $code = @'
param([string]$CancelPath)
while (-not (Test-Path -LiteralPath $CancelPath)) { Start-Sleep -Milliseconds 100 }
exit 0
'@
  } else {
    $code = 'Start-Sleep -Seconds 30'
  }
  [IO.File]::WriteAllText($scriptPath, $code, (New-Object Text.UTF8Encoding($false)))
  $argLine = '-NoProfile -ExecutionPolicy Bypass -File "' + $scriptPath + '"'
  if ($Kind -eq 'cooperative') {
    $argLine += ' -CancelPath "' + (Get-RecoveryCancelPath -StateDir $script:StateDir) + '"'
  }
  $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $argLine -WindowStyle Hidden -PassThru
  $script:spawned.Add($p)
  Start-Sleep -Milliseconds 350
  return $p
}

function Write-TestLease {
  param([object]$Process, [int]$LauncherPid = 0)
  $lease = [ordered]@{
    pid = $Process.Id
    startedIso = $Process.StartTime.ToUniversalTime().ToString('o')
    trigger = 'test'
    launcherPid = $LauncherPid
  }
  [IO.File]::WriteAllText((Join-Path $script:StateDir 'recovery-worker.json'), ($lease | ConvertTo-Json -Compress), [Text.Encoding]::UTF8)
}

try {
  # ---- cancellation signal and worker lease helpers ----
  $cancelPath = Get-RecoveryCancelPath -StateDir $script:StateDir
  Assert-Equal (Split-Path -Leaf $cancelPath) 'recovery.cancel' 'cancel signal uses the documented state filename'
  Assert-True (-not (Test-Path -LiteralPath $cancelPath)) 'no cancel signal exists initially'
  Assert-Equal (Get-RecoveryWorkerLease -StateDir $script:StateDir) $null 'missing worker lease is reported as not running'
  Assert-True (Set-RecoveryCancelSignal -StateDir $script:StateDir -Reason 'unit-test') 'can write cancel signal'
  Assert-True ((Test-Path -LiteralPath $cancelPath) -and ((Get-Content -LiteralPath $cancelPath -Raw) -match '^unit-test ')) 'cancel signal contains reason and timestamp'
  Clear-RecoveryCancelSignal -StateDir $script:StateDir
  Assert-True (-not (Test-Path -LiteralPath $cancelPath)) 'can clear cancel signal'

  # Load the real worker helper functions only; do not run the worker's top-level actions.
  $workerFunctions = @()
  foreach ($fnName in @('Test-RecoveryCancelled','Assert-RecoveryActive','Wait-RecoverySleep','Write-RecoveryLease','Remove-OwnRecoveryLease')) {
    $astFn = @(Get-FunctionAst $workerPath $fnName)
    Assert-Equal $astFn.Count 1 ('worker defines ' + $fnName)
    $workerFunctions += $astFn[0].Extent.Text
  }
  . ([scriptblock]::Create(($workerFunctions -join "`n`n")))

  $script:RecoveryLauncherPid = $PID
  $script:RecoveryCancelled = $false
  $script:RecoveryCancelReason = ''
  $script:WorkerLeasePath = Join-Path $script:StateDir 'recovery-worker.json'
  $script:WorkerLeaseOwned = $false
  $script:Trigger = 'manual'

  Write-RecoveryLease
  Assert-True (Test-Path -LiteralPath $script:WorkerLeasePath) 'worker writes its lease'
  $writtenLease = Get-Content -LiteralPath $script:WorkerLeasePath -Raw -Encoding UTF8 | ConvertFrom-Json
  Assert-Equal ([int]$writtenLease.pid) $PID 'lease identifies the worker PID'
  Assert-Equal ([int]$writtenLease.launcherPid) $PID 'lease records the launcher PID'
  $leaseStart = [datetime]::Parse([string]$writtenLease.startedIso).ToUniversalTime()
  $processStart = (Get-Process -Id $PID).StartTime.ToUniversalTime()
  Assert-True ([Math]::Abs(($leaseStart - $processStart).TotalSeconds) -lt 1) 'lease timestamp is the real process start time, not delayed script-load time'
  $readLease = Get-RecoveryWorkerLease -StateDir $script:StateDir
  Assert-True ($null -ne $readLease -and $readLease.Pid -eq $PID -and $readLease.LauncherPid -eq $PID) 'a current process with matching start time is a live lease'

  $savedStarted = (Get-Content -LiteralPath $script:WorkerLeasePath -Raw -Encoding UTF8 | ConvertFrom-Json).startedIso
  $wrong = [ordered]@{ pid = $PID; startedIso = ([datetime]::UtcNow.AddMinutes(-20).ToString('o')); trigger = 'test'; launcherPid = $PID }
  [IO.File]::WriteAllText($script:WorkerLeasePath, ($wrong | ConvertTo-Json -Compress), [Text.Encoding]::UTF8)
  Assert-Equal (Get-RecoveryWorkerLease -StateDir $script:StateDir) $null 'a reused PID with mismatching start time is ignored'
  Write-RecoveryLease

  [void](Set-RecoveryCancelSignal -StateDir $script:StateDir -Reason 'cancel-during-wait')
  Assert-True (Test-RecoveryCancelled) 'cancel file is observed immediately'
  $cancelMessage = ''
  try { Assert-RecoveryActive } catch { $cancelMessage = $_.Exception.Message }
  Assert-True ($cancelMessage -eq 'RECOVERY_CANCELLED:cancel-signal') 'cancel becomes a typed recovery cancellation exception'
  $cancelWatch = [Diagnostics.Stopwatch]::StartNew()
  try { Wait-RecoverySleep 15000 } catch {}
  $cancelWatch.Stop()
  Assert-True ($cancelWatch.ElapsedMilliseconds -lt 2000) 'a long recovery sleep stops promptly when cancelled'
  Assert-True ($cancelWatch.ElapsedMilliseconds -lt 5000) 'cancel wait does not silently ignore the request'
  Remove-OwnRecoveryLease
  Assert-True (-not (Test-Path -LiteralPath $script:WorkerLeasePath)) 'worker removes only its own lease during cleanup'
  Assert-True (-not $script:WorkerLeaseOwned) 'worker forgets lease ownership after cleanup'

  Clear-RecoveryCancelSignal -StateDir $script:StateDir
  $script:RecoveryCancelled = $false
  $script:RecoveryCancelReason = ''
  $script:RecoveryLauncherPid = 2147483647
  Assert-True (Test-RecoveryCancelled) 'a vanished launcher also cancels the worker'
  Assert-Equal $script:RecoveryCancelReason 'launcher-exited' 'launcher disappearance has its own cancel reason'
  $script:RecoveryCancelled = $false
  $script:RecoveryCancelReason = ''
  $script:RecoveryLauncherPid = $PID

  # ---- history compatibility ----
  $legacy = '[{"value":[{"time":"a","success":true},{"time":"b","success":false}],"Count":2}]' | ConvertFrom-Json
  $flat = @(ConvertTo-RecoveryHistoryArray -InputObject $legacy)
  Assert-Equal $flat.Count 2 'legacy nested value arrays are flattened without losing entries'
  Assert-Equal ([string]$flat[0].time) 'a' 'flatten retains chronological first entry'
  $record = '{"time":"c","success":true,"mode":"roguelike-in-place"}' | ConvertFrom-Json
  $one = @(ConvertTo-RecoveryHistoryArray -InputObject $record)
  Assert-True ($one.Count -eq 1 -and $one[0].mode -eq 'roguelike-in-place') 'a single history record is retained'
  $emptyHist = @(ConvertTo-RecoveryHistoryArray -InputObject $null)
  Assert-Equal $emptyHist.Count 0 'null history is empty'

  # ---- Stop-RecoveryWorker, isolated with dummy processes and a temporary lease ----
  $stopAst = @(Get-FunctionAst $servicePath 'Stop-RecoveryWorker')
  Assert-Equal $stopAst.Count 1 'service defines Stop-RecoveryWorker'
  function Write-SvcLog([string]$m) { $script:svcLogs.Add([string]$m) }
  . ([scriptblock]::Create($stopAst[0].Extent.Text))
  $script:recoverProc = $null
  $script:RecoveryLauncherPid = $PID

  $none = Stop-RecoveryWorker -GraceMs 500 -Reason 'unit-none'
  Assert-True ($none.Ok -and -not $none.WasRunning) 'stopping with no worker and no lease is a confirmed no-op'

  Clear-RecoveryCancelSignal -StateDir $script:StateDir
  $coop = Start-DummyWorker 'cooperative'
  Write-TestLease $coop 0
  $script:recoverProc = $coop
  $coopStop = Stop-RecoveryWorker -GraceMs 5000 -Reason 'unit-coop'
  Assert-True ($coopStop.Ok -and $coopStop.WasRunning -and -not $coopStop.ForceKilled) 'cooperative worker cancellation is confirmed without force kill'
  Assert-True ((Test-Path -LiteralPath $cancelPath) -and $coop.HasExited -and -not $script:recoverProc) 'cancel file is set and the cooperative worker really exits'

  Clear-RecoveryCancelSignal -StateDir $script:StateDir
  $orphan = Start-DummyWorker 'cooperative'
  Write-TestLease $orphan 0
  $script:recoverProc = $null
  $orphanStop = Stop-RecoveryWorker -GraceMs 3000 -Reason 'unit-orphan'
  Assert-True ($orphanStop.Ok -and $orphanStop.WasRunning -and -not $orphanStop.ForceKilled -and $orphan.HasExited) 'a live lease alone is enough to cancel an orphaned worker'

  Clear-RecoveryCancelSignal -StateDir $script:StateDir
  $stubborn = Start-DummyWorker 'stubborn'
  Write-TestLease $stubborn 0
  $script:recoverProc = $stubborn
  $forceWatch = [Diagnostics.Stopwatch]::StartNew()
  $forceStop = Stop-RecoveryWorker -GraceMs 400 -Reason 'unit-force'
  $forceWatch.Stop()
  Assert-True ($forceStop.Ok -and $forceStop.WasRunning -and $forceStop.ForceKilled) 'a worker ignoring cancellation is force-killed and rechecked'
  Assert-True ($stubborn.HasExited -and -not $script:recoverProc) 'force path verifies the process really exited'
  Assert-True ($forceWatch.ElapsedMilliseconds -lt 8000) 'force path is bounded and does not wait forever'
  Remove-Item -LiteralPath $script:WorkerLeasePath -Force -ErrorAction SilentlyContinue

  # ---- Stop-RecoveryResidual is also tested through its real implementation with a stubbed process scan ----
  $resAst = @(Get-FunctionAst $centerPath 'Stop-RecoveryResidual')
  Assert-Equal $resAst.Count 1 'center defines Stop-RecoveryResidual'
  . ([scriptblock]::Create($resAst[0].Extent.Text))
  function Get-RecoveryMatchingPids { return @() }

  Clear-RecoveryCancelSignal -StateDir $script:StateDir
  $centerCoop = Start-DummyWorker 'cooperative'
  Write-TestLease $centerCoop 0
  $centerCoopResult = Stop-RecoveryResidual -GraceSec 5 -Reason 'unit-center-coop'
  Assert-True ($centerCoopResult.Ok -and $centerCoopResult.WasRunning -and $centerCoop.HasExited) 'center stop cooperatively cancels a leased worker and confirms exit'

  Clear-RecoveryCancelSignal -StateDir $script:StateDir
  Remove-Item -LiteralPath $script:WorkerLeasePath -Force -ErrorAction SilentlyContinue
  function Get-RecoveryMatchingPids { return @(2147483647) }
  $fakeResidual = Stop-RecoveryResidual -GraceSec 0 -Reason 'unit-center-residual'
  Assert-True (-not $fakeResidual.Ok -and $fakeResidual.Message -match '2147483647') 'center never reports success while a matching process remains'
  function Get-RecoveryMatchingPids { return @() }
  Remove-Item -LiteralPath $cancelPath -Force -ErrorAction SilentlyContinue
  $script:svcLogs.Clear()

  # ---- source-level invariants across UI, center, email, and service ----
  $workerText = [IO.File]::ReadAllText($workerPath, [Text.Encoding]::UTF8)
  $serviceText = [IO.File]::ReadAllText($servicePath, [Text.Encoding]::UTF8)
  $centerText = [IO.File]::ReadAllText($centerPath, [Text.Encoding]::UTF8)
  $panelText = [IO.File]::ReadAllText($panelPath, [Text.Encoding]::UTF8)
  $mailText = [IO.File]::ReadAllText($mailPath, [Text.Encoding]::UTF8)
  $uiText = [IO.File]::ReadAllText($uiHelperPath, [Text.Encoding]::UTF8)

  Assert-True ($workerText -match '\[int\]\$LauncherPid' -and $workerText -match "-LauncherPid") 'un-elevated wrapper hands its PID to the elevated worker'
  Assert-True ($workerText -match 'while \(-not \$p\.HasExited\)' -and $workerText -notmatch 'WaitForExit\(\d+\)') 'wrapper waits for the elevated worker instead of timing out into an orphan'
  Assert-True ($workerText -match 'exit 125') 'wrapper reports cooperative cancellation distinctly'
  Assert-True ($workerText -match '\[switch\]\$NoEmail' -and $workerText -match 'error.*cancelled' -and $workerText -match 'Remove-OwnRecoveryLease') 'cancelled workers skip mail and still release the lease'
  Assert-True ($workerText -match 'Remove-OwnRecoveryLease\s*\r?\n\s*\}') 'lease cleanup is after the finally body, not skipped on early exits'
  Assert-True ($serviceText -match 'recovery wrapper exited pid=.*worker still alive' -and $serviceText -match 'stale-result') 'service refuses to finalize when only the wrapper exited or a stale result is present'
  Assert-True ($serviceText -match 'service-startup-cleanup' -and $serviceText -match 'priorLease') 'new service cancels an old leased worker before starting monitors'
  Assert-True ($serviceText -match 'Stop-RecoveryWorker' -and $serviceText -match 'max-level-standby') 'max-level standby uses the same confirmed worker stop'
  Assert-True ($serviceText -match 'pendingRecovery' -and $serviceText -match "lastErr -eq 'cancelled'") 'cancelled recovery is not retried as a pending failure'
  Assert-True ($centerText -match 'takeover_resume_roguelike\\\.ps1' -or $centerText -match 'takeover_resume_roguelike\.ps1') 'stop scans also recognize the elevated UI helper'
  Assert-True ($centerText -match '(?s)function Stop-StrayMonitors \{.*?return @\(\$still\)') 'stray monitor cleanup returns remaining PIDs instead of always claiming success'
  $stopAllBlock = [regex]::Match($centerText, '(?s)function Stop-All \{.*?(?=\r?\nfunction )').Value
  Assert-True ($stopAllBlock -match 'Set-RecoveryCancelSignal' -and $stopAllBlock -match 'Stop-RecoveryResidual' -and $stopAllBlock -match 'Stray|stray') 'stop-all sends cancel first and combines stray and worker cleanup'
  Assert-True ($stopAllBlock -match '仍有残留' -and $stopAllBlock -match '无法确认') 'stop-all fails closed when cleanup cannot be confirmed'
  Assert-True ($centerText -match '(?s)function Stop-RecoveryResidual \{.*?Stop-Process.*?Get-RecoveryWorkerLease') 'residual cleanup only force-kills after cooperative grace and then rechecks'
  Assert-True ($centerText -match '(?s)WriteAllText\(\$PauseFlag.*?Stop-RecoveryResidual') 'CLI pause cancels the worker as well as writing the pause flag'
  Assert-True ($centerText -match "(?s)'resume' \{.*?Get-RecoveryWorkerLease.*?Get-RecoveryMatchingPids") 'CLI resume refuses while a recovery or cancellation cleanup is still active'
  Assert-True ($centerText -match 'recoveryWorkerPid' -and $centerText -match 'Get-RecoveryWorkerLease') 'status and heartbeat can expose an elevated worker'
  $trayBlock = [regex]::Match($panelText, '(?s)\$script:trayPauseItem\.Add_Click\(\{.*?\n\s*\}\)').Value
  Assert-True ($trayBlock -match 'Run-CliAsync') 'tray pause/resume delegates to the CLI so cancellation is included'
  Assert-True ($trayBlock -notmatch 'WriteAllText|Remove-Item') 'tray no longer writes flags behind the service back'
  Assert-True ($panelText -match 'WaitForExit\(60000\)') 'panel gives service cleanup enough time to finish'
  Assert-True ($mailText -match 'Set-RecoveryCancelSignal -StateDir \$StateDir -Reason .email-pause.' -and $mailText -match 'Clear-RecoveryCancelSignal -StateDir \$StateDir') 'email pause/resume also handles the cancel signal'
  Assert-True ($uiText -match 'Set-ResumeStage' -and $serviceText -match 'Get-RecoveryWorkerLease') 'UI helper reports progress while the service tracks the worker lease'
} finally {
  foreach ($p in $script:spawned) {
    try { if ($p -and -not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } } catch {}
  }
  Remove-Item -LiteralPath $sandbox -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ('Checks: ' + $script:checkCount + ', failures: ' + $script:failures.Count)
if ($script:failures.Count -gt 0) {
  $script:failures | ForEach-Object { Write-Host ('  - ' + $_) }
  exit 1
}
exit 0
