$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$configPath = Join-Path $repo 'MAA监控配置.ps1'
$servicePath = Join-Path $repo 'MAA监控服务.ps1'
$responderPath = Join-Path $repo 'MAA邮件应答.ps1'
. $configPath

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
function Assert-Contains([string]$Text, [string]$Needle, [string]$Message) {
  Assert-True ($Text.Contains($Needle)) ($Message + ' (missing=[' + $Needle + '])')
}
function Get-FunctionText([string]$Path, [string]$Name) {
  $tokens = $null
  $errors = $null
  $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
  if ($errors.Count -gt 0) { throw ('Parser errors in ' + $Path + ': ' + $errors[0].Message) }
  $found = @($ast.FindAll({
    param($node)
    ($node -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($node.Name -eq $Name)
  }, $true))
  if ($found.Count -ne 1) { throw ('Expected one function ' + $Name + ' in ' + $Path) }
  return $found[0].Extent.Text
}

$sandbox = Join-Path ([System.IO.Path]::GetTempPath()) ('maa-monitor-service-test-' + [Guid]::NewGuid().ToString('N'))
$configuredProc = $null
try {
  New-Item -ItemType Directory -Path $sandbox -Force | Out-Null
  $logs = Join-Path $sandbox 'logs'
  New-Item -ItemType Directory -Path $logs -Force | Out-Null
  $utf8 = New-Object System.Text.UTF8Encoding($false)

  # Mail readiness is a pure, read-only preflight. These fixtures live only in %TEMP%.
  $defaultPath = Get-MonitorMailConfigPath -Config ([pscustomobject]@{})
  Assert-Equal $defaultPath (Join-Path $repo 'mail-config.json') 'no override uses package mail-config.json'
  $customPath = Join-Path $sandbox 'custom-mail.json'
  $cfgOverride = [pscustomobject]@{ MailConfigFile = $customPath }
  Assert-Equal (Get-MonitorMailConfigPath -Config $cfgOverride) $customPath 'custom MailConfigFile override is honored'
  Assert-Equal (Get-MonitorMailConfigPath -Config $null) (Join-Path $repo 'mail-config.json') 'null config uses default mail-config.json'

  $mailFile = Join-Path $sandbox 'mail.json'
  $r = Get-MailConfigReadiness -ConfigFile $mailFile
  Assert-True (-not $r.Available) 'missing mail config is not available'
  Assert-Equal $r.Reason 'missing' 'missing mail config reason'
  Assert-Contains $r.Message 'mail-config.json' 'missing mail config explains what is absent'
  Assert-Equal $r.Path $mailFile 'readiness reports checked path'

  [IO.File]::WriteAllText($mailFile, "  `r`n", $utf8)
  $r = Get-MailConfigReadiness -ConfigFile $mailFile
  Assert-Equal $r.Reason 'empty' 'whitespace-only mail config is empty'

  [IO.File]::WriteAllText($mailFile, '{broken', $utf8)
  $r = Get-MailConfigReadiness -ConfigFile $mailFile
  Assert-Equal $r.Reason 'invalid-json' 'malformed JSON is detected before helpers load'

  [IO.File]::WriteAllText($mailFile, '{"Server":"smtp.example.invalid","Port":465,"User":"sender@example.invalid"}', $utf8)
  $r = Get-MailConfigReadiness -ConfigFile $mailFile
  Assert-Equal $r.Reason 'incomplete' 'mail config without password is incomplete'
  Assert-Contains $r.Message 'Password' 'incomplete mail config names missing Password'

  [IO.File]::WriteAllText($mailFile, '{"Server":"smtp.example.invalid","Port":70000,"User":"sender@example.invalid","Password":"fixture-only"}', $utf8)
  $r = Get-MailConfigReadiness -ConfigFile $mailFile
  Assert-Equal $r.Reason 'incomplete' 'out-of-range port is incomplete'
  Assert-Contains $r.Message 'Port' 'incomplete mail config names invalid Port'

  [IO.File]::WriteAllText($mailFile, '{"Server":"smtp.example.invalid","Port":465,"User":"sender@example.invalid","PasswordEncrypted":"not-base64!"}', $utf8)
  $r = Get-MailConfigReadiness -ConfigFile $mailFile
  Assert-Equal $r.Reason 'invalid-config' 'undecryptable stored authorization code is invalid-config'
  Assert-True (-not $r.Message.Contains('not-base64')) 'readiness message does not expose encrypted value'

  $goodPath = Join-Path $sandbox 'mail-good.json'
  $dummyMail = [pscustomobject]@{
    Server = 'smtp.example.invalid'; Port = 465; User = 'sender@example.invalid'; Password = 'fixture-only-not-a-real-secret'
    From = 'sender@example.invalid'; To = 'owner@example.invalid'
  }
  [void](Save-MailConfig -MailConfig $dummyMail -ConfigFile $goodPath)
  $r = Get-MailConfigReadiness -ConfigFile $goodPath
  Assert-True $r.Available 'complete encrypted fixture config is available'
  Assert-Equal $r.Reason 'ready' 'ready mail config reason'
  Assert-Equal $r.Message '邮箱应答已配置' 'ready mail config message'
  Assert-Equal $r.Path $goodPath 'ready result reports path'

  # Load only the supervision functions from the service. Dot-sourcing the whole
  # service would start the real monitor, so use the AST function extents.
  foreach ($name in @('Get-ChildRestartDelay', 'Get-ChildBackoffPlan', 'Start-Monitor', 'Handle-ChildExit')) {
    $code = Get-FunctionText $servicePath $name
    . ([scriptblock]::Create($code))
  }
  function global:Write-SvcLog([string]$m) {}

  Assert-Equal (Get-ChildRestartDelay -ConsecutiveFailures 0) 0 'failure count zero has no retry delay'
  Assert-Equal (Get-ChildRestartDelay -ConsecutiveFailures 1) 2 'first failure retries after two seconds'
  Assert-Equal (Get-ChildRestartDelay -ConsecutiveFailures 2) 4 'second failure delay doubles'
  Assert-Equal (Get-ChildRestartDelay -ConsecutiveFailures 3) 8 'third failure delay doubles'
  Assert-Equal (Get-ChildRestartDelay -ConsecutiveFailures 4) 16 'fourth failure delay doubles'
  Assert-Equal (Get-ChildRestartDelay -ConsecutiveFailures 5) 32 'fifth failure delay doubles'
  Assert-Equal (Get-ChildRestartDelay -ConsecutiveFailures 6) 60 'retry delay caps at sixty seconds'
  Assert-Equal (Get-ChildRestartDelay -ConsecutiveFailures 50) 60 'retry delay remains capped'
  Assert-Equal (Get-ChildRestartDelay -ConsecutiveFailures -3) 0 'negative failure count has no delay'
  Assert-Equal (Get-ChildRestartDelay -ConsecutiveFailures 1 -BaseSeconds 1 -MaxSeconds 10) 1 'custom base delay is honored'
  Assert-Equal (Get-ChildRestartDelay -ConsecutiveFailures 8 -BaseSeconds 1 -MaxSeconds 10) 10 'custom max delay is honored'

  $plan = Get-ChildBackoffPlan -RunSeconds 0 -PreviousFailures 0
  Assert-Equal $plan.FailureCount 1 'first unexpected exit is failure one'
  Assert-Equal $plan.DelaySeconds 2 'first unexpected exit waits two seconds'
  Assert-Equal $plan.State 'backoff' 'unexpected exit state is backoff'
  Assert-Equal $plan.Action 'retry-in-2s' 'unexpected exit action describes delay'
  $plan = Get-ChildBackoffPlan -RunSeconds 0.2 -PreviousFailures 1
  Assert-Equal $plan.FailureCount 2 'quick repeated exit increments failures'
  Assert-Equal $plan.DelaySeconds 4 'quick repeated exit doubles delay'
  $plan = Get-ChildBackoffPlan -RunSeconds 0.2 -PreviousFailures 5
  Assert-Equal $plan.DelaySeconds 60 'repeated exit delay saturates at sixty seconds'
  $plan = Get-ChildBackoffPlan -RunSeconds 61 -PreviousFailures 5
  Assert-Equal $plan.FailureCount 1 'stable run resets failure counter'
  Assert-Equal $plan.DelaySeconds 2 'stable run then exit uses initial delay'
  $plan = Get-ChildBackoffPlan -RunSeconds 60 -PreviousFailures 2
  Assert-Equal $plan.FailureCount 1 'exactly sixty seconds counts as stable'

  # A missing mailbox must disable only the inbox child, never spawn it.
  $script:mailReadiness = [pscustomobject]@{ Available = $false; Reason = 'missing'; Message = '未配置邮箱（缺少 mail-config.json）' }
  $script:childFailures = @{}
  $LogDir = $logs
  $childDefs = @{ inbox = @{ Script = (Join-Path $repo 'MAA邮件应答.ps1') } }
  $disabled = Start-Monitor -Name 'inbox'
  Assert-True $disabled.Disabled 'missing mailbox yields a disabled inbox state'
  Assert-True ($null -eq $disabled.Proc) 'disabled inbox starts no process'
  Assert-True ($null -eq $disabled.RetryAt) 'disabled inbox has no retry timer'
  Assert-Equal $disabled.State 'disabled' 'disabled inbox state name'
  Assert-Equal $disabled.FailureCount 0 'disabled inbox has no failure count'
  Assert-Equal $disabled.DisabledReason $script:mailReadiness.Message 'disabled inbox reports why'
  Assert-True (-not (Test-Path -LiteralPath (Join-Path $logs 'inbox.log'))) 'disabled inbox creates no child log'

  # Positive control: with readiness true the same code must still start inbox.
  $dummyScript = Join-Path $sandbox 'dummy-inbox.ps1'
  [IO.File]::WriteAllText($dummyScript, "Start-Sleep -Seconds 30`r`n", $utf8)
  $script:mailReadiness = [pscustomobject]@{ Available = $true; Reason = 'ready'; Message = '邮箱应答已配置' }
  $childDefs = @{ inbox = @{ Script = $dummyScript } }
  $script:childFailures = @{ inbox = 3 }
  $configured = Start-Monitor -Name 'inbox'
  $configuredProc = $configured.Proc
  Assert-True (-not $configured.Disabled) 'available mailbox does not disable inbox'
  Assert-True ($null -ne $configured.Proc) 'available mailbox starts inbox child'
  Assert-True ($configured.Proc.Id -gt 0) 'started inbox child has a process id'
  Assert-Equal $configured.State 'running' 'started inbox child is running'
  Assert-Equal $configured.FailureCount 3 'started inbox child keeps its failure count for future exits'
  if ($configuredProc) {
    try { Stop-Process -Id $configuredProc.Id -Force -ErrorAction SilentlyContinue } catch {}
    try { [void]$configuredProc.WaitForExit(3000) } catch {}
  }
  $configuredProc = $null

  # A supervised child with redirected output must retain its real native exit
  # code. Without caching Process.Handle before exit, PowerShell reports null
  # and Handle-ChildExit mistakenly treats exit 20 as an unknown failure -999.
  $dummyExitScript = Join-Path $sandbox 'dummy-exit20.ps1'
  [IO.File]::WriteAllText($dummyExitScript, "exit 20`r`n", $utf8)
  $childDefs = @{ inbox = @{ Script = $dummyExitScript } }
  $script:childFailures = @{}
  $exiting = Start-Monitor -Name 'inbox'
  $exitingProc = $exiting.Proc
  Assert-True ($null -ne $exitingProc) 'redirected exit fixture starts'
  if ($exitingProc) {
    try { [void]$exitingProc.WaitForExit(10000) } catch {}
    $exitedInfo = Handle-ChildExit -Child $exiting -Name 'inbox'
    Assert-Equal $exitedInfo.ExitCode 20 'redirected supervised child preserves native exit code 20'
    try { $exitingProc.Dispose() } catch {}
  }

  # Exit code 20 is a permanent configuration condition, not a transient crash.
  $cmd = Join-Path $env:SystemRoot 'System32\cmd.exe'
  $p = Start-Process -FilePath $cmd -ArgumentList @('/c', 'exit', '20') -WindowStyle Hidden -PassThru
  [void]$p.WaitForExit(5000)
  $child = [pscustomobject]@{
    Name = 'inbox'; Proc = $p; StartTime = (Get-Date); Log = (Join-Path $logs 'missing-inbox.log')
    Def = @{ ReportPattern = ''; EventType = 'inbox-mail'; AutoRecover = $false }
  }
  $exitInfo = Handle-ChildExit -Child $child -Name 'inbox'
  Assert-Equal $exitInfo.ExitCode 20 'Handle-ChildExit reads real exit code 20'
  Assert-True (-not $exitInfo.Triggered) 'exit 20 without report is not a trigger'
  Assert-Equal $exitInfo.Report '' 'exit 20 has no report'

  $serviceSource = [IO.File]::ReadAllText($servicePath, [Text.Encoding]::UTF8)
  Assert-Contains $serviceSource 'Get-MailConfigReadiness' 'service performs mailbox readiness preflight'
  Assert-Contains $serviceSource "Start-Monitor `$n" 'service supervises inbox through the normal child loop'
  Assert-Contains $serviceSource '$exitInfo.ExitCode -eq 20' 'service recognizes permanent inbox exit code 20'
  Assert-Contains $serviceSource 'Get-ChildBackoffPlan -RunSeconds' 'service uses tested backoff plan'
  Assert-Contains $serviceSource 'inbox-disabled' 'service records one disabled inbox event'
  Assert-True ($serviceSource -match 'if \(\[bool\]\$c\.Disabled\) \{ continue \}') 'supervision loop skips disabled children before checking exit or retry'
  Assert-True ($serviceSource -match 'Start-Process[^\r\n]+-PassThru -RedirectStandardOutput \$log -RedirectStandardError \$err[\s\S]{0,250}\$p\.Handle') 'supervised child caches redirected process handle before exit'
  Assert-True ($serviceSource -match 'Start-Process[^\r\n]+-PassThru -RedirectStandardOutput \$outLog -RedirectStandardError \$errLog[\s\S]{0,250}\$script:recoverProc\.Handle') 'recovery wrapper caches redirected process handle before exit'

  $responderSource = [IO.File]::ReadAllText($responderPath, [Text.Encoding]::UTF8)
  Assert-Contains $responderSource 'Get-MailConfigReadiness' 'responder runs readiness preflight'
  Assert-True ($responderSource -match 'Get-MailConfigReadiness[\s\S]{0,600}exit 20') 'responder exits 20 before loading helpers'

  # End-to-end responder preflight: no mailbox, no helper execution, no stack trace.
  $monitorCfg = Join-Path $sandbox 'monitor.json'
  [IO.File]::WriteAllText($monitorCfg, (@{ MailConfigFile = (Join-Path $sandbox 'absent-mail.json') } | ConvertTo-Json), $utf8)
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = 'powershell.exe'
  $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $responderPath + '" -ConfigFile "' + $monitorCfg + '"'
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.CreateNoWindow = $true
  $rp = [System.Diagnostics.Process]::Start($psi)
  $outText = $rp.StandardOutput.ReadToEnd()
  $errText = $rp.StandardError.ReadToEnd()
  Assert-True $rp.WaitForExit(15000) 'responder preflight exits without hanging'
  Assert-Equal $rp.ExitCode 20 'responder exits with distinct code 20 when mailbox is missing'
  $rp.Dispose()
  Assert-Contains $outText 'mail responder disabled' 'responder explains why it is disabled'
  Assert-Contains $outText 'missing' 'responder logs missing readiness reason'
  Assert-True ([string]::IsNullOrWhiteSpace($errText)) ('responder emits no stderr stack trace: ' + $errText.Trim())
} catch {
  Write-Host ('TEST ERROR: ' + $_.Exception.Message)
  Write-Host $_.ScriptStackTrace
  $script:failures.Add('unhandled test exception')
} finally {
  if ($configuredProc) { try { Stop-Process -Id $configuredProc.Id -Force -ErrorAction SilentlyContinue } catch {} }
  if (Test-Path -LiteralPath $sandbox) {
    try { Remove-Item -LiteralPath $sandbox -Recurse -Force -ErrorAction Stop } catch { Write-Host ('WARN cleanup: ' + $_.Exception.Message) }
  }
}
Write-Host ('Checks: ' + $script:checkCount + ', failures: ' + $script:failures.Count)
if ($script:failures.Count -gt 0) { exit 1 }
exit 0
