$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$emailPath = Join-Path $repoRoot 'MAA邮件应答.ps1'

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

function Assert-Equal {
  param($Expected, $Actual, [string]$Message)
  $ok = $false
  if ($null -eq $Expected) { $ok = ($null -eq $Actual) }
  else { $ok = ($Expected -eq $Actual) }
  $expectedText = [string]$Expected
  $actualText = [string]$Actual
  if ($expectedText.Length -gt 180) { $expectedText = $expectedText.Substring(0, 180) + '...' }
  if ($actualText.Length -gt 180) { $actualText = $actualText.Substring(0, 180) + '...' }
  Assert-True $ok ($Message + ' [expected=' + $expectedText + ', actual=' + $actualText + ']')
}

function Assert-Contains {
  param([string]$Text, [string]$Needle, [string]$Message)
  Assert-True ($Text.IndexOf($Needle, [StringComparison]::Ordinal) -ge 0) $Message
}

function Assert-NotContains {
  param([string]$Text, [string]$Needle, [string]$Message)
  Assert-True ($Text.IndexOf($Needle, [StringComparison]::Ordinal) -lt 0) $Message
}

# 只提取纯函数，不执行邮件循环，不加载真实邮箱设置，也不调用真正的 shutdown.exe。
$tokens = $null
$parseErrors = $null
$emailAst = [System.Management.Automation.Language.Parser]::ParseFile($emailPath, [ref]$tokens, [ref]$parseErrors)
Assert-Equal 0 $parseErrors.Count 'email responder parses cleanly'
$functionNames = @('Get-ShutdownCommandSpec', 'Invoke-ShutdownCommand', 'Set-ShutdownReplyOutcome', 'Build-Reply', 'Handle-OneMail')
foreach ($name in $functionNames) {
  $found = @($emailAst.FindAll({
    param($node)
    ($node -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($node.Name -eq $name)
  }, $true))
  Assert-Equal 1 $found.Count ('finds exactly one ' + $name + ' function')
  if ($found.Count -eq 1) { . ([scriptblock]::Create($found[0].Extent.Text)) }
}

$script:selfAddr = 'monitor@example.invalid'
$script:OwnerAddr = 'owner@example.invalid'
function Get-StatusReport { return 'TEST_STATUS_REPORT' }

$sandbox = Join-Path ([IO.Path]::GetTempPath()) ('maa-monitor-shutdown-test-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($sandbox)
$script:argvFile = Join-Path $sandbox 'argv.txt'
$script:fakeExe = Join-Path $sandbox 'fake-shutdown.exe'
$script:logs = @()
$script:sent = @()
$script:fakeSpecCalls = 0

try {
  $probeSource = @'
using System;
using System.IO;
public static class FakeShutdownProbe {
  public static int Main(string[] args) {
    string output = Environment.GetEnvironmentVariable("MAA_SHUTDOWN_TEST_OUT");
    if (!String.IsNullOrEmpty(output)) File.AppendAllText(output, String.Join("|", args) + Environment.NewLine);
    string rawCode = Environment.GetEnvironmentVariable("MAA_SHUTDOWN_TEST_EXIT");
    int code = 0;
    if (Int32.TryParse(rawCode, out code)) return code;
    return 0;
  }
}
'@
  Add-Type -TypeDefinition $probeSource -Language CSharp -OutputAssembly $script:fakeExe -OutputType ConsoleApplication
  $env:MAA_SHUTDOWN_TEST_OUT = $script:argvFile
  $env:MAA_SHUTDOWN_TEST_EXIT = '0'

  # 1. 真实关机命令只检查生成的参数，不执行；使用 System32 绝对路径。
  $spec = Get-ShutdownCommandSpec
  Assert-Equal (Join-Path $env:SystemRoot 'System32\shutdown.exe') $spec.FilePath 'shutdown uses the absolute System32 path'
  Assert-True ($spec.ArgumentList -is [string]) 'shutdown argument list is one string so Start-Process cannot split the comment'
  Assert-Equal '/s /t 20 /f' $spec.ArgumentList 'shutdown passes only the supported core arguments'
  Assert-Equal 20 $spec.DelaySeconds 'shutdown keeps the 20 second countdown'
  Assert-NotContains $spec.ArgumentList '/c' 'shutdown no longer passes the malformed optional comment'

  # 2. 用隔离的假程序观察 Start-Process 真正收到的 argv，并测试成功退出码。
  $fakeSpec = [pscustomobject]@{ FilePath = $script:fakeExe; ArgumentList = $spec.ArgumentList; DelaySeconds = $spec.DelaySeconds }
  $script:fakeSpecCalls = 0
  $okOutcome = Invoke-ShutdownCommand -Command $fakeSpec
  Assert-True ($okOutcome.Ok -and $okOutcome.ExitCode -eq 0) 'exit code 0 is reported as an accepted shutdown request'
  Assert-Contains ([string]$okOutcome.Message) 'Windows 已接受关机请求' 'success message confirms Windows accepted the request'
  Assert-Contains ([string]$okOutcome.Message) '约 20 秒后关闭' 'success message includes the countdown'
  $argvLines = [IO.File]::ReadAllLines($script:argvFile)
  Assert-Equal 1 $argvLines.Count 'fake shutdown was invoked once'
  Assert-Equal '/s|/t|20|/f' $argvLines[0] 'fake shutdown receives exactly four supported argv tokens'

  # 3. 非零退出码不能再被记成“已安排”；调用失败也必须返回结构化失败。
  $env:MAA_SHUTDOWN_TEST_EXIT = '87'
  $failOutcome = Invoke-ShutdownCommand -Command $fakeSpec
  Assert-True ((-not $failOutcome.Ok) -and $failOutcome.ExitCode -eq 87) 'non-zero exit code is reported as failure with its code'
  Assert-Contains ([string]$failOutcome.Message) '错误代码 87' 'failure message includes the Windows exit code'
  Assert-NotContains ([string]$failOutcome.Message) '已接受关机请求' 'failure message does not claim the shutdown was accepted'
  $argvLines = [IO.File]::ReadAllLines($script:argvFile)
  Assert-Equal 2 $argvLines.Count 'non-zero probe was invoked once more'
  Assert-Equal '/s|/t|20|/f' $argvLines[1] 'failure probe receives the same valid argument list'

  $env:MAA_SHUTDOWN_TEST_EXIT = '0'
  $missingSpec = [pscustomobject]@{ FilePath = (Join-Path $sandbox 'missing-shutdown.exe'); ArgumentList = '/s /t 20 /f'; DelaySeconds = 20 }
  $missingOutcome = Invoke-ShutdownCommand -Command $missingSpec
  Assert-True ((-not $missingOutcome.Ok) -and $null -eq $missingOutcome.ExitCode) 'missing shutdown executable is a structured failure'
  Assert-Contains ([string]$missingOutcome.Message) '无法调用系统关机程序' 'launch exception is preserved in the failure message'
  Assert-Equal 2 ([IO.File]::ReadAllLines($script:argvFile)).Count 'missing executable cannot invoke the fake probe'

  # 4. 指令仍然进入关机分支；实际结果替换预先写好的成功提示。
  $reply = Build-Reply '关机' '关机测试'
  Assert-Equal 'shutdown' $reply.postAction '关机 still routes to the shutdown action'
  Assert-Contains ([string]$reply.body) '请求：关机' 'shutdown reply identifies the request'
  Assert-Contains ([string]$reply.actionNotice) '约 20 秒关闭电脑' 'initial reply carries the pending notice used for result substitution'

  $replyOk = Set-ShutdownReplyOutcome -Reply $reply -Outcome $okOutcome
  Assert-Contains ([string]$replyOk.body) ([string]$okOutcome.Message) 'confirmed outcome is inserted into the reply body'
  Assert-NotContains ([string]$replyOk.body) '已收到关机指令，将在回复邮件发出后约 20 秒关闭电脑。' 'confirmed reply no longer uses the unconditional pre-action promise'
  Assert-NotContains ([string]$replyOk.body) '关机失败' 'confirmed reply has no failure notice'
  Assert-Equal '' $replyOk.postAction 'confirmed shutdown is not scheduled a second time after replying'

  $replyBad = Build-Reply 'shutdown' '失败测试'
  Assert-Equal 'shutdown' $replyBad.postAction 'English shutdown alias still routes to the shutdown action'
  $replyBad = Set-ShutdownReplyOutcome -Reply $replyBad -Outcome $failOutcome
  Assert-Contains ([string]$replyBad.body) '关机失败：系统关机程序返回错误代码 87，未安排关机。' 'failure reply clearly reports that Windows rejected the request'
  Assert-Contains ([string]$replyBad.body) '电脑不会被关闭' 'failure reply tells the user the computer will stay on'
  Assert-NotContains ([string]$replyBad.body) '将在回复邮件发出后约 20 秒关闭电脑' 'failure reply removes the old success promise'
  Assert-Equal '' $replyBad.postAction 'failed shutdown is not retried after replying'

  # 5. 受控集成：仅覆盖 Get-ShutdownCommandSpec 测试 Handle-OneMail 的编排，假程序记录 argv。
  function Get-ShutdownCommandSpec {
    $script:fakeSpecCalls++
    return [pscustomobject]@{ FilePath = $script:fakeExe; ArgumentList = '/s /t 20 /f'; DelaySeconds = 20 }
  }
  $guard = Get-ShutdownCommandSpec
  if (($guard.FilePath -ne $script:fakeExe) -or ($guard.ArgumentList -ne '/s /t 20 /f')) {
    throw 'Safety guard failed: test override for shutdown command spec is not active'
  }
  Assert-True ($script:fakeSpecCalls -eq 1) 'test override shadows the production spec so real shutdown.exe is unreachable'
  $script:fakeSpecCalls = 0

  function Log([string]$Message) { $script:logs += [string]$Message }
  function Send-MailReply([string]$Subject, [string]$Body, [string[]]$Attach = @()) {
    $script:sent += [pscustomobject]@{ Subject = $Subject; Body = $Body }
    return 'TEST_SENT'
  }
  function Fetch-Headers($State, [long]$Uid) { return [pscustomobject]@{ from = 'owner@example.invalid'; subject = '关机' } }
  function Fetch-Full($State, [long]$Uid) { return '关机' }
  function Get-FreshText([string]$Body) { return $Body }

  $script:logs = @()
  $script:sent = @()
  $env:MAA_SHUTDOWN_TEST_EXIT = '0'
  Handle-OneMail $null 101
  Assert-Equal 1 $script:fakeSpecCalls 'email handler asks for the shutdown command exactly once'
  Assert-Equal 1 $script:sent.Count 'email handler sends exactly one reply on confirmed shutdown'
  Assert-Contains ([string]$script:sent[0].Body) 'Windows 已接受关机请求，电脑将在约 20 秒后关闭。' 'sent success email contains the confirmed scheduling result'
  Assert-NotContains ([string]$script:sent[0].Body) '已收到关机指令，将在回复邮件发出后约 20 秒关闭电脑。' 'sent success email does not claim success before checking the outcome'
  Assert-Contains ([string]$script:sent[0].Body) 'TEST_STATUS_REPORT' 'sent success email still includes the normal status report'
  Assert-Equal 1 (@($script:logs | Where-Object { $_ -like 'shutdown scheduled:*' })).Count 'success is logged only after exit code 0'
  Assert-Equal 0 (@($script:logs | Where-Object { $_ -like 'shutdown failed:*' })).Count 'success path has no shutdown failure log'
  $argvLines = [IO.File]::ReadAllLines($script:argvFile)
  Assert-Equal 3 $argvLines.Count 'successful handler performed one additional fake invocation'
  Assert-Equal '/s|/t|20|/f' $argvLines[2] 'handler invokes the command with the unsplit four-token argv'

  $script:logs = @()
  $script:sent = @()
  $env:MAA_SHUTDOWN_TEST_EXIT = '87'
  Handle-OneMail $null 102
  Assert-Equal 2 $script:fakeSpecCalls 'failed handler also asks for the command exactly once'
  Assert-Equal 1 $script:sent.Count 'failed handler sends exactly one reply explaining the failure'
  Assert-Contains ([string]$script:sent[0].Body) '关机失败：系统关机程序返回错误代码 87，未安排关机。' 'sent failure email reports the actual Windows exit code'
  Assert-Contains ([string]$script:sent[0].Body) '电脑不会被关闭' 'sent failure email explicitly says the computer stays on'
  Assert-NotContains ([string]$script:sent[0].Body) 'Windows 已接受关机请求' 'sent failure email does not claim success'
  Assert-Equal 1 (@($script:logs | Where-Object { $_ -like 'shutdown failed:*' })).Count 'non-zero exit code is logged as a shutdown failure'
  Assert-Equal 0 (@($script:logs | Where-Object { $_ -like 'shutdown scheduled:*' })).Count 'non-zero exit code is never logged as scheduled'
  Assert-Equal 4 ([IO.File]::ReadAllLines($script:argvFile)).Count 'failed handler performed one additional fake invocation'
} finally {
  Remove-Item Env:MAA_SHUTDOWN_TEST_OUT -ErrorAction SilentlyContinue
  Remove-Item Env:MAA_SHUTDOWN_TEST_EXIT -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $sandbox -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ('Checks: ' + $script:checkCount + ', failures: ' + $script:failures.Count)
if ($script:failures.Count -gt 0) {
  $script:failures | ForEach-Object { Write-Host ('  - ' + $_) }
  exit 1
}
exit 0
