$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $repoRoot 'MAA游戏助手.ps1')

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
  if ($null -eq $Expected) {
    $ok = ($null -eq $Actual)
  } else {
    $ok = ($Expected -eq $Actual)
  }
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

function New-WakeTask {
  param([object]$IsEnable = $null, [bool]$IncludeIsEnable = $true, [bool]$TypeFallback = $false)
  $taskType = 'StartUp'
  if ($TypeFallback) { $taskType = '' }
  $task = [ordered]@{
    '$type' = 'StartUpTask'
    TaskType = $taskType
    Name = '开始唤醒'
    IsEnable = $IsEnable
    AccountName = 'Official'
    AccountSwitchEnabled = $false
  }
  if (-not $IncludeIsEnable) { [void]$task.Remove('IsEnable') }
  return $task
}

function New-FightTask {
  return [ordered]@{
    '$type' = 'FightTask'
    TaskType = 'Fight'
    Name = '作战'
    IsEnable = $true
    Stage = '1-7'
    Medicine = 3
    Series = 5
    AdvancedSettings = [ordered]@{ UseMedicine = $true; UseStone = $false; Series = 9 }
  }
}

function Reset-Fixture {
  param(
    [object[]]$Active = @(),
    [object[]]$Default = @(),
    [string]$Current = 'official',
    [bool]$InvertNull = $false
  )
  foreach ($path in @($script:guiPath, ($script:guiPath + '.bak'), ($script:guiPath + '.monitor.tmp'))) {
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force -ErrorAction Stop }
  }
  $root = [ordered]@{
    Current = $Current
    Gui = [ordered]@{ MainTasksInvertNullFunction = $InvertNull }
    Configurations = [ordered]@{
      official = [ordered]@{ TaskQueue = @($Active) }
      Default = [ordered]@{ TaskQueue = @($Default) }
    }
  }
  $json = $root | ConvertTo-Json -Depth 100
  [IO.File]::WriteAllText($script:guiPath, $json, (New-Object Text.UTF8Encoding($false)))
}

function Read-Fixture {
  return (Get-Content -LiteralPath $script:guiPath -Raw -Encoding UTF8 | ConvertFrom-Json)
}

function Get-FileHex {
  param([string]$Path)
  return [Convert]::ToBase64String([IO.File]::ReadAllBytes($Path))
}

$sandbox = Join-Path ([IO.Path]::GetTempPath()) ('maa-monitor-wake-test-' + [guid]::NewGuid().ToString('N'))
$fakeName = 'MAAWakeTest_' + [guid]::NewGuid().ToString('N').Substring(0, 8)
$fakeDir = Join-Path $sandbox 'runtime'
$fakeExe = Join-Path $fakeDir ($fakeName + '.exe')
$script:guiPath = Join-Path $fakeDir 'config\gui.new.json'
$script:fakeStarts = 0

try {
  [void][IO.Directory]::CreateDirectory((Join-Path $fakeDir 'config'))
  Copy-Item -LiteralPath (Join-Path $env:SystemRoot 'System32\ping.exe') -Destination $fakeExe -Force
  $script:cfg = [pscustomobject]@{ MaaExe = $fakeExe; MaaProcessName = $fakeName }

  # 1. 当前配置档案的状态检测；其他任务与 Default 档案不能干扰结果。
  Reset-Fixture -Active @((New-WakeTask -IsEnable $true), (New-FightTask)) -Default @((New-WakeTask -IsEnable $false))
  $state = Get-MaaStartUpTaskState -Cfg $script:cfg
  Assert-True ($state.Ok -and $state.State -eq 'enabled' -and $state.Enabled -eq $true) 'detects enabled StartUp task'
  Assert-Equal 'official' $state.Profile 'reports active profile name'
  Assert-Equal 1 $state.TaskCount 'counts only StartUp tasks'
  Assert-Equal 1 $state.EnabledCount 'counts enabled StartUp tasks'
  Assert-Equal $script:guiPath $state.ConfigPath 'returns resolved gui.new.json path'
  $reportLines = @(Get-MaaStartUpConfigReport -Cfg $script:cfg)
  Assert-Equal 1 $reportLines.Count 'produces one concise startup report line'
  Assert-Equal 'MAA“开始唤醒”任务：已启用（当前配置档案：official）' $reportLines[0] 'report text includes state and profile'

  Reset-Fixture -Active @((New-WakeTask -IsEnable $false), (New-FightTask)) -Default @((New-WakeTask -IsEnable $true))
  $state = Get-MaaStartUpTaskState -Cfg $script:cfg
  Assert-True ($state.Ok -and $state.State -eq 'disabled' -and $state.Enabled -eq $false) 'detects disabled StartUp task without reading Default profile'
  Assert-Equal '未启用' $state.Text 'disabled state has readable text'
  $rogueLines = @(Get-MaaRoguelikeConfigReport -Cfg $script:cfg)
  Assert-Equal 'MAA“开始唤醒”任务：未启用（当前配置档案：official）' $rogueLines[0] 'existing status report includes startup task state'

  Reset-Fixture -Active @((New-FightTask)) -Default @((New-WakeTask -IsEnable $true))
  $state = Get-MaaStartUpTaskState -Cfg $script:cfg
  Assert-True ($state.Ok -and $state.State -eq 'missing' -and $null -eq $state.Enabled) 'reports missing StartUp task as non-error with null Enabled'
  Assert-Equal 0 $state.TaskCount 'missing task count is zero'
  $beforeMissing = Get-FileHex $script:guiPath
  $missingEdit = Set-MaaStartUpTaskConfig -Cfg $script:cfg -Enabled $false
  Assert-True ((-not $missingEdit.Ok) -and (-not $missingEdit.Changed)) 'writer refuses when no StartUp task exists'
  Assert-Contains $missingEdit.Message '没有“开始唤醒”任务' 'missing task failure explains why it was not edited'
  Assert-Equal $beforeMissing (Get-FileHex $script:guiPath) 'missing-task edit leaves config untouched'

  # 2. IsEnable 缺失/null 的继承语义，以及旧格式的 $type 识别。
  Reset-Fixture -Active @((New-WakeTask -IsEnable $null)) -InvertNull $false
  $state = Get-MaaStartUpTaskState -Cfg $script:cfg
  Assert-True ($state.Ok -and $state.Enabled -eq $true -and $state.State -eq 'enabled') 'null IsEnable is enabled when MainTasksInvertNullFunction is false'
  Reset-Fixture -Active @((New-WakeTask -IsEnable $null)) -InvertNull $true
  $state = Get-MaaStartUpTaskState -Cfg $script:cfg
  Assert-True ($state.Ok -and $state.Enabled -eq $false -and $state.State -eq 'disabled') 'null IsEnable is disabled when MainTasksInvertNullFunction is true'
  Reset-Fixture -Active @((New-WakeTask -IncludeIsEnable $false)) -InvertNull $false
  $state = Get-MaaStartUpTaskState -Cfg $script:cfg
  Assert-True ($state.State -eq 'enabled') 'missing IsEnable follows same null-default semantics'
  Reset-Fixture -Active @((New-WakeTask -IsEnable $true -TypeFallback $true))
  $state = Get-MaaStartUpTaskState -Cfg $script:cfg
  Assert-True ($state.Ok -and $state.State -eq 'enabled') 'recognizes StartUpTask from $type when TaskType is absent'

  Reset-Fixture -Active @((New-WakeTask -IsEnable $true), (New-WakeTask -IsEnable $false), (New-FightTask))
  $state = Get-MaaStartUpTaskState -Cfg $script:cfg
  Assert-True ($state.Ok -and $state.State -eq 'partial' -and $null -eq $state.Enabled) 'multiple mixed StartUp tasks report partial state'
  Assert-Equal 2 $state.TaskCount 'counts all StartUp tasks'
  Assert-Equal 1 $state.EnabledCount 'counts only enabled StartUp tasks'
  Assert-Equal '部分启用（1/2 个任务）' $state.Text 'partial state includes ratio'
  $edited = Set-MaaStartUpTaskConfig -Cfg $script:cfg -Enabled $true
  Assert-True ($edited.Ok -and $edited.Changed -and $edited.PreviousState -eq 'partial' -and $edited.NewState -eq 'enabled') 'writer can resolve a partial state to enabled'
  $after = Read-Fixture
  Assert-True ([bool]$after.Configurations.official.TaskQueue[0].IsEnable -and [bool]$after.Configurations.official.TaskQueue[1].IsEnable) 'writer enables every StartUp task'
  $state = Get-MaaStartUpTaskState -Cfg $script:cfg
  Assert-Equal '已启用（2/2 个任务）' $state.Text 'two enabled tasks displayed with ratio'
  $edited = Set-MaaStartUpTaskConfig -Cfg $script:cfg -Enabled $false
  Assert-True ($edited.Ok -and $edited.Changed -and $edited.NewState -eq 'disabled') 'writer can resolve all enabled StartUp tasks to disabled'
  $state = Get-MaaStartUpTaskState -Cfg $script:cfg
  Assert-Equal '未启用（0/2 个任务）' $state.Text 'two disabled tasks displayed with ratio'

  Reset-Fixture -Current 'RemovedProfile' -Active @((New-WakeTask -IsEnable $true)) -Default @((New-WakeTask -IsEnable $false))
  $state = Get-MaaStartUpTaskState -Cfg $script:cfg
  Assert-True ($state.Ok -and $state.Profile -eq 'Default' -and $state.State -eq 'disabled') 'falls back to Default profile when Current profile is missing'
  $fallbackEdit = Set-MaaStartUpTaskConfig -Cfg $script:cfg -Enabled $true
  Assert-True ($fallbackEdit.Ok -and $fallbackEdit.Changed -and $fallbackEdit.NewState -eq 'enabled') 'writer updates the fallback Default profile'
  $after = Read-Fixture
  Assert-Equal 'RemovedProfile' $after.Current 'writer preserves the Current profile identifier'
  Assert-True ([bool]$after.Configurations.Default.TaskQueue[0].IsEnable) 'Default profile was the one enabled'

  # 3. 不可读/损坏配置、备份、原子写入和幂等性。
  Reset-Fixture -Active @((New-WakeTask -IsEnable $false))
  [IO.File]::WriteAllText($script:guiPath, '{ invalid json', (New-Object Text.UTF8Encoding($false)))
  $state = Get-MaaStartUpTaskState -Cfg $script:cfg
  Assert-True ((-not $state.Ok) -and $state.State -eq 'unreadable' -and $null -eq $state.Enabled) 'invalid config returns structured unreadable state'
  $brokenHex = Get-FileHex $script:guiPath
  $brokenEdit = Set-MaaStartUpTaskConfig -Cfg $script:cfg -Enabled $false
  Assert-True ((-not $brokenEdit.Ok) -and (-not $brokenEdit.Changed)) 'writer refuses invalid config'
  Assert-Contains $brokenEdit.Message '无法读取 MAA 配置' 'invalid-config failure is explained'
  Assert-Equal $brokenHex (Get-FileHex $script:guiPath) 'invalid-config edit leaves file untouched'
  Assert-True (-not (Test-Path -LiteralPath ($script:guiPath + '.bak'))) 'invalid-config edit does not create a backup'
  Assert-True (-not (Test-Path -LiteralPath ($script:guiPath + '.monitor.tmp'))) 'invalid-config edit does not leave a temp file'

  Reset-Fixture -Active @((New-WakeTask -IsEnable $true), (New-FightTask)) -Default @((New-WakeTask -IsEnable $true))
  $originalHex = Get-FileHex $script:guiPath
  $originalJson = Read-Fixture
  $edit = Set-MaaStartUpTaskConfig -Cfg $script:cfg -Enabled $false
  Assert-True ($edit.Ok -and $edit.Changed -and $edit.PreviousState -eq 'enabled' -and $edit.NewState -eq 'disabled') 'writer disables enabled StartUp task'
  Assert-Equal $script:guiPath $edit.ConfigPath 'writer reports edited config path'
  Assert-Equal ($script:guiPath + '.bak') $edit.BackupPath 'writer reports exact backup path'
  Assert-Contains $edit.Message '已修改并校验' 'writer success message confirms validation'
  Assert-True (Test-Path -LiteralPath ($script:guiPath + '.bak')) 'writer creates backup'
  Assert-Equal $originalHex (Get-FileHex ($script:guiPath + '.bak')) 'backup is byte-for-byte original config'
  Assert-True (-not (Test-Path -LiteralPath ($script:guiPath + '.monitor.tmp'))) 'writer removes temp file after atomic replace'
  $after = Read-Fixture
  Assert-True ($after.Configurations.official.TaskQueue[0].IsEnable -is [bool] -and (-not $after.Configurations.official.TaskQueue[0].IsEnable)) 'writer stores a real Boolean false'
  Assert-True ([bool]$after.Configurations.Default.TaskQueue[0].IsEnable) 'writer does not alter the inactive Default profile'
  $beforeFight = $originalJson.Configurations.official.TaskQueue[1] | ConvertTo-Json -Depth 100 -Compress
  $afterFight = $after.Configurations.official.TaskQueue[1] | ConvertTo-Json -Depth 100 -Compress
  Assert-Equal $beforeFight $afterFight 'writer preserves every field of non-target tasks'
  $state = Get-MaaStartUpTaskState -Cfg $script:cfg
  Assert-Equal 'disabled' $state.State 'edited config rereads as disabled'

  $disabledHex = Get-FileHex $script:guiPath
  $backupHex = Get-FileHex ($script:guiPath + '.bak')
  $noop = Set-MaaStartUpTaskConfig -Cfg $script:cfg -Enabled $false
  Assert-True ($noop.Ok -and (-not $noop.Changed) -and $noop.NewState -eq 'disabled') 'writer is idempotent when already disabled'
  Assert-Contains $noop.Message '无需修改' 'idempotent edit explains no change'
  Assert-Equal $disabledHex (Get-FileHex $script:guiPath) 'idempotent edit does not rewrite config'
  Assert-Equal $backupHex (Get-FileHex ($script:guiPath + '.bak')) 'idempotent edit does not overwrite backup'

  $reenable = Set-MaaStartUpTaskConfig -Cfg $script:cfg -Enabled $true
  Assert-True ($reenable.Ok -and $reenable.Changed -and $reenable.NewState -eq 'enabled') 'writer re-enables StartUp task'
  Assert-Equal $disabledHex (Get-FileHex ($script:guiPath + '.bak')) 'second edit backs up immediately previous config'
  $state = Get-MaaStartUpTaskState -Cfg $script:cfg
  Assert-Equal 'enabled' $state.State 're-enabled config rereads as enabled'

  # 4. 编排层：状态一致不操作 MAA；未运行只改配置；运行中先停、修改校验并重启。
  Reset-Fixture -Active @((New-WakeTask -IsEnable $true))
  $enabledHex = Get-FileHex $script:guiPath
  $noop = Set-MaaStartUpTaskEnabled -Cfg $script:cfg -Enabled $true
  Assert-True ($noop.Ok -and (-not $noop.Changed) -and (-not $noop.WasRunning) -and (-not $noop.RestartAttempted) -and (-not $noop.Restarted)) 'orchestrator no-op touches neither config nor MAA'
  Assert-Contains $noop.Message '未修改配置，也未操作 MAA' 'orchestrator no-op message explains no side effects'
  Assert-Equal $enabledHex (Get-FileHex $script:guiPath) 'orchestrator no-op leaves config bytes unchanged'

  $changed = Set-MaaStartUpTaskEnabled -Cfg $script:cfg -Enabled $false
  Assert-True ($changed.Ok -and $changed.Changed -and $changed.BeforeState -eq 'enabled' -and $changed.AfterState -eq 'disabled') 'orchestrator disables task while MAA is not running'
  Assert-True ((-not $changed.WasRunning) -and (-not $changed.RestartAttempted) -and (-not $changed.Restarted)) 'orchestrator does not start an already-stopped MAA'
  Assert-Contains $changed.Message 'MAA 当前未运行，未启动 MAA' 'not-running message is explicit'
  Assert-Equal 'disabled' (Get-MaaStartUpTaskState -Cfg $script:cfg).State 'orchestrator edit persisted'
  Assert-Equal ($script:guiPath + '.bak') $changed.BackupPath 'orchestrator propagates backup path'

  Reset-Fixture -Active @((New-WakeTask -IsEnable $true))
  $oldProc = Start-Process -FilePath $fakeExe -ArgumentList @('-n', '60', '127.0.0.1') -WindowStyle Hidden -PassThru
  Start-Sleep -Milliseconds 500
  $oldRunning = @(Get-Process -Name $fakeName -ErrorAction SilentlyContinue)
  Assert-True ($oldRunning.Count -gt 0) 'isolated fake MAA process is running before remote change'

  function Start-GameMaa {
    param($Cfg)
    $script:fakeStarts++
    $p = Start-Process -FilePath $Cfg.MaaExe -ArgumentList @('-n', '60', '127.0.0.1') -WindowStyle Hidden -PassThru
    Start-Sleep -Milliseconds 400
    return $p
  }

  $runningEdit = Set-MaaStartUpTaskEnabled -Cfg $script:cfg -Enabled $false
  Assert-True ($runningEdit.Ok -and $runningEdit.Changed -and $runningEdit.BeforeState -eq 'enabled' -and $runningEdit.AfterState -eq 'disabled') 'running MAA is stopped before editing startup task'
  Assert-True ($runningEdit.WasRunning -and $runningEdit.RestartAttempted -and $runningEdit.Restarted) 'orchestrator restarts MAA after successful edit'
  Assert-Equal 1 $script:fakeStarts 'fake MAA restart was invoked once'
  Assert-Contains $runningEdit.Message '已重启 MAA 使新配置生效' 'success message reports restart'
  $newRunning = @(Get-Process -Name $fakeName -ErrorAction SilentlyContinue)
  Assert-True ($newRunning.Count -gt 0) 'new fake MAA process exists after restart'
  Assert-True (@($newRunning | Where-Object { $_.Id -eq $oldProc.Id }).Count -eq 0) 'old fake MAA process was really stopped'
  Assert-Equal 'disabled' (Get-MaaStartUpTaskState -Cfg $script:cfg).State 'running-MAA edit persisted after restart'

  Get-Process -Name $fakeName -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
  Start-Sleep -Milliseconds 400
  Assert-True (@(Get-Process -Name $fakeName -ErrorAction SilentlyContinue).Count -eq 0) 'isolated fake MAA is stopped before email tests'

  # 5. 仅提取邮件脚本的 Build-Reply 函数，在临时配置上测试指令分流和回复文本；
  #    不启动邮件循环、不连接 IMAP/SMTP，也不接触真实 MAA。
  $emailPath = Join-Path $repoRoot 'MAA邮件应答.ps1'
  $tokens = $null
  $parseErrors = $null
  $emailAst = [System.Management.Automation.Language.Parser]::ParseFile($emailPath, [ref]$tokens, [ref]$parseErrors)
  Assert-Equal 0 $parseErrors.Count 'email responder parses cleanly'
  $fnAst = @($emailAst.FindAll({
    param($node)
    ($node -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($node.Name -eq 'Build-Reply')
  }, $true))
  Assert-Equal 1 $fnAst.Count 'finds exactly one Build-Reply function'
  . ([scriptblock]::Create($fnAst[0].Extent.Text))
  $script:selfAddr = 'monitor@example.invalid'
  function Get-StatusReport { return 'TEST_STATUS_REPORT' }

  Reset-Fixture -Active @((New-WakeTask -IsEnable $true))
  $reply = Build-Reply '唤醒状态' '测试主题'
  Assert-Contains $reply.body '请求：查询 MAA“开始唤醒”任务状态' 'email query is routed before generic status command'
  Assert-Contains $reply.body 'MAA“开始唤醒”任务当前状态：已启用（当前配置档案：official）' 'email query reports enabled state'
  Assert-Contains $reply.body 'TEST_STATUS_REPORT' 'email query still includes normal status report'
  Assert-Contains $reply.body 'monitor@example.invalid 自动应答' 'email reply signed by configured self address'
  Assert-Equal 'Re: 测试主题 【MAA自动回复】' $reply.subject 'email reply preserves original subject'
  Assert-Equal '' $reply.postAction 'wake query schedules no side-effect action'

  $reply = Build-Reply 'wake status' 'English'
  Assert-Contains $reply.body '请求：查询 MAA“开始唤醒”任务状态' 'English wake status alias is recognized'
  $reply = Build-Reply '状态' '通用状态'
  Assert-Contains $reply.body '请求：状态报告' 'generic status command is not hijacked by startup commands'

  $beforePriority = Get-FileHex $script:guiPath
  $reply = Build-Reply '唤醒状态，不要关闭唤醒' '优先级'
  Assert-Contains $reply.body '请求：查询 MAA“开始唤醒”任务状态' 'explicit status query takes priority over action words'
  Assert-Equal $beforePriority (Get-FileHex $script:guiPath) 'status-priority email does not change config'

  Reset-Fixture -Active @((New-WakeTask -IsEnable $false))
  $reply = Build-Reply '开启唤醒' '开启测试'
  Assert-Contains $reply.body '请求：开启 MAA“开始唤醒”任务' 'email enable command is recognized'
  Assert-Contains $reply.body '已修改并校验“开始唤醒”任务状态：未启用 → 已启用。' 'email enable reports verified transition'
  Assert-Contains $reply.body 'MAA 当前未运行，未启动 MAA。' 'email enable reports stopped MAA accurately'
  Assert-Contains $reply.body ('原配置备份：' + $script:guiPath + '.bak') 'email enable includes backup path'
  Assert-Contains $reply.body '原配置备份：' 'email enable includes backup label'
  Assert-Contains $reply.body '不会清除暂停或满级待机标记' 'email enable explains what state is not changed'
  Assert-Contains $reply.body 'TEST_STATUS_REPORT' 'email enable still includes status report'
  Assert-Equal 'enabled' (Get-MaaStartUpTaskState -Cfg $script:cfg).State 'email enable persisted startup state'
  Assert-True (Test-Path -LiteralPath ($script:guiPath + '.bak')) 'email enable created config backup'

  $beforeNoop = Get-FileHex $script:guiPath
  $reply = Build-Reply '启用开始唤醒' '幂等测试'
  Assert-Contains $reply.body '已处于已启用状态，未修改配置，也未操作 MAA。' 'email enable is idempotent'
  Assert-NotContains $reply.body '原配置备份：' 'email idempotent success omits backup notice'
  Assert-NotContains $reply.body '不会清除暂停或满级待机标记' 'email idempotent success omits edit explanation'
  Assert-Equal $beforeNoop (Get-FileHex $script:guiPath) 'email idempotent enable leaves config untouched'

  $reply = Build-Reply '把开始唤醒设为关闭' '关闭测试'
  Assert-Contains $reply.body '请求：关闭 MAA“开始唤醒”任务' 'email disable command variants are recognized'
  Assert-Contains $reply.body '已修改并校验“开始唤醒”任务状态：已启用 → 未启用。' 'email disable reports verified transition'
  Assert-Equal 'disabled' (Get-MaaStartUpTaskState -Cfg $script:cfg).State 'email disable persisted startup state'

  $reply = Build-Reply 'startup enable' 'English enable'
  Assert-Contains $reply.body '请求：开启 MAA“开始唤醒”任务' 'English startup enable alias is recognized'
  Assert-Equal 'enabled' (Get-MaaStartUpTaskState -Cfg $script:cfg).State 'English enable alias persisted startup state'

  Reset-Fixture -Active @((New-WakeTask -IsEnable $true))
  [IO.File]::WriteAllText($script:guiPath, '{ broken', (New-Object Text.UTF8Encoding($false)))
  $reply = Build-Reply '关闭唤醒' '失败测试'
  Assert-Contains $reply.body '请求：关闭 MAA“开始唤醒”任务' 'email disable is parsed even when config is broken'
  Assert-Contains $reply.body '修改 MAA“开始唤醒”任务失败：无法修改开始唤醒任务：无法读取 MAA 配置' 'email reports config failure clearly'
  Assert-Contains $reply.body 'TEST_STATUS_REPORT' 'email failure still returns status report'
} finally {
  Get-Process -Name $fakeName -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
  Start-Sleep -Milliseconds 300
  Remove-Item -LiteralPath $sandbox -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ('Checks: ' + $script:checkCount + ', failures: ' + $script:failures.Count)
if ($script:failures.Count -gt 0) {
  $script:failures | ForEach-Object { Write-Host ('  - ' + $_) }
  exit 1
}
exit 0
