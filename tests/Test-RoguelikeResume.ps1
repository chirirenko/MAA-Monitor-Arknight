$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$helperPath = Join-Path $repoRoot 'MAA游戏助手.ps1'
$takeoverPath = Join-Path $repoRoot 'MAA自动接管.ps1'
$uiHelperPath = Join-Path $repoRoot 'takeover_resume_roguelike.ps1'
. $helperPath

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
  param($Actual, $Expected, [string]$Message)
  $ok = ($Actual -eq $Expected)
  $shown = [string]$Actual
  if ($shown.Length -gt 180) { $shown = $shown.Substring(0, 180) + '...' }
  Assert-True $ok ($Message + ' (expected=' + [string]$Expected + ', actual=' + $shown + ')')
}

function New-Task {
  param([string]$TaskType = 'Roguelike', $Enabled = $true, [string]$Name = '', [string]$TypeName = '')
  $h = [ordered]@{ TaskType = $TaskType; IsEnable = $Enabled; Name = $Name }
  if ($TypeName) { $h['$type'] = $TypeName }
  return [pscustomobject]$h
}

function New-MaaConfig {
  param(
    $OfficialQueue = @(),
    $DefaultQueue = @(),
    [string]$Current = 'official',
    [bool]$InvertNull = $false
  )
  return [pscustomobject]@{
    Current = $Current
    Gui = [pscustomobject]@{ MainTasksInvertNullFunction = $InvertNull }
    Configurations = [pscustomobject]@{
      official = [pscustomobject]@{ TaskQueue = @($OfficialQueue) }
      Default = [pscustomobject]@{ TaskQueue = @($DefaultQueue) }
    }
  }
}

function New-Report {
  param([string[]]$TriggerLines = @(), [string[]]$TailLines = @())
  $s = '=== TRIGGER LINES ===' + "`n" + ($TriggerLines -join "`n") + "`n`n"
  $s += '=== gui.log tail ===' + "`n" + ($TailLines -join "`n") + "`n"
  return $s
}

$sandbox = Join-Path ([IO.Path]::GetTempPath()) ('maa-monitor-resume-test-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($sandbox)

try {
  # ---- report parsing: only the current event's TRIGGER LINES count ----
  $incident = New-Report -TriggerLines @(
    '[2026-12-26 16:48:19.550][ERR][TaskQueueViewModel] <2> 任务出错: 自动肉鸽',
    '任务已结束，以下任务出现错误: 自动肉鸽',
    'Idle: false to true'
  ) -TailLines @(
    '[2026-12-26 16:40:00.000][ERR] 任务出错: 历史其它任务',
    'Task error: Historical'
  )
  $names = @(Get-MaaRoguelikeErrorTaskNames -ReportText $incident)
  Assert-Equal $names.Count 1 'incident report yields one failed task'
  Assert-Equal $names[0] '自动肉鸽' 'failed task name is parsed from current trigger only'

  $english = New-Report -TriggerLines @('Task error: Auto Roguelike', '任务出错：自动肉鸽', '任务出错: 自动肉鸽', 'Task error: Auto Roguelike')
  $enNames = @(Get-MaaRoguelikeErrorTaskNames -ReportText $english)
  Assert-Equal $enNames.Count 2 'Chinese and English duplicate task names are deduplicated'
  Assert-True ($enNames -contains 'Auto Roguelike' -and $enNames -contains '自动肉鸽') 'both supported error message styles are parsed'

  Assert-Equal @(Get-MaaRoguelikeErrorTaskNames -ReportText '历史日志：任务出错: 自动肉鸽').Count 0 'plain text without the report section is rejected'
  Assert-Equal @(Get-MaaRoguelikeErrorTaskNames -ReportText (New-Report -TailLines @('任务出错: 自动肉鸽'))).Count 0 'historical errors in the gui.log tail are ignored'
  Assert-Equal @(Get-MaaRoguelikeErrorTaskNames -ReportText (New-Report -TriggerLines @('任务已全部完成！'))).Count 0 'a normal completion report has no failed tasks'
  Assert-Equal @(Get-MaaRoguelikeErrorTaskNames -ReportText '').Count 0 'empty report is safe'

  # ---- resume plan: match the error name to the enabled Roguelike row/index ----
  $official = @(
    (New-Task -TaskType 'StartUp' -Name '开始唤醒'),
    (New-Task -TaskType 'Fight' -Name '理智作战'),
    (New-Task -TaskType 'Roguelike' -Enabled $false -Name '自动肉鸽'),
    (New-Task -TaskType 'Roguelike' -Enabled $true -Name ''),
    (New-Task -TaskType 'Roguelike' -Enabled $true -Name '备用肉鸽')
  )
  $cfg = New-MaaConfig -OfficialQueue $official -DefaultQueue @((New-Task -TaskType 'Roguelike' -Name '自动肉鸽'))
  $plan = Get-MaaRoguelikeResumePlan -MaaConfig $cfg -ReportText $incident
  Assert-True ([bool]$plan.Ok) 'incident error selects the enabled Roguelike task'
  Assert-Equal $plan.Index 3 'plan uses the real TaskQueue index, including disabled rows before it'
  Assert-Equal $plan.TaskCount 5 'plan records the full queue length for UI row validation'
  Assert-Equal $plan.Name '自动肉鸽' 'default display name is supplied for unnamed Roguelike task'
  Assert-Equal $plan.Reason 'matched' 'matched plan reason is stable'
  Assert-Equal @($plan.Candidates).Count 2 'plan reports all enabled Roguelike candidates'
  Assert-Equal @($plan.ErrorNames).Count 1 'plan keeps the parsed error names'

  $renamedCfg = New-MaaConfig -OfficialQueue @(
    (New-Task -TaskType 'StartUp'),
    (New-Task -TaskType 'Roguelike' -Name '夜间挂机')
  )
  $renamedPlan = Get-MaaRoguelikeResumePlan -MaaConfig $renamedCfg -ReportText (New-Report -TriggerLines @('任务出错: 夜间挂机'))
  Assert-True ([bool]$renamedPlan.Ok) 'a renamed Roguelike task is matched by its configured name'
  Assert-Equal $renamedPlan.Index 1 'renamed task uses its queue index'
  Assert-Equal $renamedPlan.Name '夜间挂机' 'renamed task keeps its configured label'

  $disabledCfg = New-MaaConfig -OfficialQueue @(
    (New-Task -TaskType 'Roguelike' -Enabled $false -Name '自动肉鸽'),
    (New-Task -TaskType 'Roguelike' -Enabled $true -Name '挂机别名')
  )
  $disabledPlan = Get-MaaRoguelikeResumePlan -MaaConfig $disabledCfg -ReportText $incident
  Assert-True (-not [bool]$disabledPlan.Ok) 'a disabled task is not run even when an unrelated Roguelike is enabled'
  Assert-Equal $disabledPlan.Reason 'error-task-not-enabled-roguelike' 'reports that the failed task is not an enabled Roguelike'
  Assert-Equal $disabledPlan.Index -1 'failed plan does not target a UI row'

  $ambiguousCfg = New-MaaConfig -OfficialQueue @(
    (New-Task -TaskType 'Roguelike' -Name '自动肉鸽'),
    (New-Task -TaskType 'Roguelike' -Name '自动肉鸽')
  )
  $ambiguousPlan = Get-MaaRoguelikeResumePlan -MaaConfig $ambiguousCfg -ReportText $incident
  Assert-True (-not [bool]$ambiguousPlan.Ok) 'two enabled tasks with the same name are not guessed between'
  Assert-Equal $ambiguousPlan.Reason 'ambiguous-roguelike-task' 'ambiguous candidate reason is stable'
  Assert-Equal @($ambiguousPlan.Candidates).Count 2 'both ambiguous candidates are reported'

  $noneCfg = New-MaaConfig -OfficialQueue @((New-Task -TaskType 'Roguelike' -Enabled $false))
  $nonePlan = Get-MaaRoguelikeResumePlan -MaaConfig $noneCfg -ReportText $incident
  Assert-Equal $nonePlan.Reason 'no-enabled-roguelike' 'no enabled Roguelike means no resume is attempted'
  $completionPlan = Get-MaaRoguelikeResumePlan -MaaConfig $cfg -ReportText (New-Report -TriggerLines @('任务已全部完成！'))
  Assert-Equal $completionPlan.Reason 'no-task-error-in-report' 'normal completion does not use the in-place error path'
  $tailOnlyPlan = Get-MaaRoguelikeResumePlan -MaaConfig $cfg -ReportText (New-Report -TriggerLines @('任务已全部完成！') -TailLines @('任务出错: 自动肉鸽'))
  Assert-Equal $tailOnlyPlan.Reason 'no-task-error-in-report' 'historical tail error cannot trigger in-place recovery'
  $nullPlan = Get-MaaRoguelikeResumePlan -MaaConfig $null -ReportText $incident
  Assert-Equal $nullPlan.Reason 'maa-config-unavailable' 'missing MAA config fails safely'
  $wrongTaskCfg = New-MaaConfig -OfficialQueue @((New-Task -TaskType 'Roguelike' -Name '我的肉鸽'))
  $wrongTaskPlan = Get-MaaRoguelikeResumePlan -MaaConfig $wrongTaskCfg -ReportText $incident
  Assert-Equal $wrongTaskPlan.Reason 'error-task-not-enabled-roguelike' 'error of a differently named task is not resumed'

  # MAA IsTaskEnable: null inherits MainTasksInvertNullFunction.
  $nullEnableCfg = New-MaaConfig -OfficialQueue @((New-Task -TaskType 'Roguelike' -Enabled $null -Name '自动肉鸽')) -InvertNull $false
  Assert-True ([bool](Get-MaaRoguelikeResumePlan -MaaConfig $nullEnableCfg -ReportText $incident).Ok) 'null IsEnable is enabled with default inversion setting'
  $invertedCfg = New-MaaConfig -OfficialQueue @((New-Task -TaskType 'Roguelike' -Enabled $null -Name '自动肉鸽')) -InvertNull $true
  Assert-Equal (Get-MaaRoguelikeResumePlan -MaaConfig $invertedCfg -ReportText $incident).Reason 'no-enabled-roguelike' 'null IsEnable respects inverted null handling'

  $typedCfg = New-MaaConfig -OfficialQueue @((New-Task -TaskType '' -Enabled $true -Name '自动肉鸽' -TypeName 'RoguelikeTask'))
  Assert-True ([bool](Get-MaaRoguelikeResumePlan -MaaConfig $typedCfg -ReportText $incident).Ok) '$type fallback identifies a Roguelike task'
  $defaultFallback = [pscustomobject]@{
    Current = 'profile-not-there'
    Configurations = [pscustomobject]@{ Default = [pscustomobject]@{ TaskQueue = @((New-Task -TaskType 'Roguelike' -Name '自动肉鸽')) } }
  }
  Assert-Equal (Get-MaaRoguelikeResumePlan -MaaConfig $defaultFallback -ReportText $incident).Index 0 'missing current profile falls back to Default'
  $inactiveOnly = New-MaaConfig -OfficialQueue @((New-Task -TaskType 'Roguelike' -Enabled $false -Name '自动肉鸽')) -DefaultQueue @((New-Task -TaskType 'Roguelike' -Name '自动肉鸽'))
  Assert-Equal (Get-MaaRoguelikeResumePlan -MaaConfig $inactiveOnly -ReportText $incident).Reason 'no-enabled-roguelike' 'inactive profile tasks are never selected'

  # ---- source guardrails for the recovery orchestration ----
  $auto = ([IO.File]::ReadAllText($takeoverPath, [Text.Encoding]::UTF8)) -replace "`r`n", "`n"
  $startText = 'if ($resumePlan -and $resumePlan.Ok) {'
  $startAt = $auto.IndexOf($startText)
  $elseAt = $auto.IndexOf("`n  } else {", $startAt)
  Assert-True ($startAt -gt 0 -and $elseAt -gt $startAt) 'takeover script has a distinct in-place branch and normal fallback'
  if ($startAt -gt 0 -and $elseAt -gt $startAt) {
    $branch = $auto.Substring($startAt, $elseAt - $startAt)
    $fallback = $auto.Substring($elseAt)
    Assert-True ($branch -notmatch '\b(Invoke-GameToMainMenu|Restart-GameApp|Restart-MaaApp|Click-MaaButton|Stop-GameMaa|Invoke-GameLinkStart)\b') 'in-place branch cannot return to main menu, restart MAA or click Link Start'
    Assert-True ($branch -match 'roguelike-in-place') 'in-place branch records its recovery mode'
    Assert-True ($branch -match 'takeover_resume_roguelike\.ps1') 'in-place branch invokes the single-run UI helper'
    Assert-True ($branch -match 'roguelike-single-run-started') 'in-place branch records confirmed single-run start'
    Assert-True ($branch -match 'paused\.flag' -and $branch -match 'pause-auto-recovery') 'failed in-place resume pauses recovery and leaves the run untouched'
    Assert-True ($fallback -match 'Invoke-GameToMainMenu' -and $fallback -match 'click-link-start') 'ordinary startup/stall recovery keeps the main-menu flow'
  }
  $planCallAt = $auto.IndexOf('Get-MaaRoguelikeResumePlan -MaaConfig')
  $dotSourceAt = $auto.LastIndexOf(". (Join-Path `$PSScriptRoot 'MAA游戏助手.ps1')", [Math]::Max(0, $planCallAt))
  Assert-True ($planCallAt -gt 0 -and $dotSourceAt -gt 0 -and $dotSourceAt -lt $planCallAt) 'helper is loaded before calling resume plan functions'
  Assert-True ($auto -match "\`$Trigger -eq 'maa-event'" -and $auto -match 'Test-Path -LiteralPath \$ReportFile') 'in-place resume is limited to maa-event report handling'
  Assert-True ($auto -match 'mode = \[string\]\$result\.mode') 'recovery history records the selected mode'
  $ui = [IO.File]::ReadAllText($uiHelperPath, [Text.Encoding]::UTF8)
  Assert-True ($ui -match '\[switch\]\$DryRun' -and $ui -match "invokeMethod = 'dry-run'") 'UI helper offers read-only verification mode'
  $failClosed = $ui.Contains("if (-not `$targetMenu) { throw 'find-single-run-menu-item' }") -and (-not $ui.Contains('$enabledMenu[0]'))
  Assert-True $failClosed 'UI helper refuses unknown context menus instead of clicking the first item'

  # ---- Start-Process argument quoting for paths/values containing spaces ----
  $tokens = $null
  $parseErrors = $null
  $ast = [System.Management.Automation.Language.Parser]::ParseFile($takeoverPath, [ref]$tokens, [ref]$parseErrors)
  $fn = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-ToolScript' }, $true))
  Assert-Equal $fn.Count 1 'Invoke-ToolScript can be extracted for isolated testing'
  if ($fn.Count -eq 1) {
    $invokeScript = [scriptblock]::Create($fn[0].Extent.Text)
    $spaceDir = Join-Path $sandbox 'script dir with spaces'
    [void][IO.Directory]::CreateDirectory($spaceDir)
    $child = Join-Path $spaceDir 'capture args.ps1'
    $childText = @(
      'param([string]$Name="",[string]$Dest="")'
      '$payload = $Name + "|" + $args.Count'
      '[IO.File]::WriteAllText($Dest, $payload, [Text.Encoding]::UTF8)'
      'exit 0'
    ) -join "`n"
    [IO.File]::WriteAllText($child, $childText, (New-Object Text.UTF8Encoding($false)))
    $capture = Join-Path $sandbox 'captured output.txt'
    . $invokeScript
    $rc = Invoke-ToolScript -ScriptPath $child -ScriptArgs @('-Name', 'value with spaces', '-Dest', $capture) -TimeoutMs 10000
    Assert-Equal $rc 0 'tool process starts from a path with spaces and exits successfully'
    Assert-True (Test-Path -LiteralPath $capture) 'quoted output path receives the captured value'
    if (Test-Path -LiteralPath $capture) {
      Assert-Equal ([IO.File]::ReadAllText($capture, [Text.Encoding]::UTF8)) 'value with spaces|0' 'argument value with spaces is passed intact'
    }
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
