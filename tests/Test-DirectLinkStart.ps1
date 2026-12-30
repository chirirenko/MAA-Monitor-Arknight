$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$helperPath = Join-Path $repoRoot 'MAA游戏助手.ps1'
$takeoverPath = Join-Path $repoRoot 'MAA自动接管.ps1'
$centerPath = Join-Path $repoRoot 'MAA监控中心.ps1'
$uiHelperPath = Join-Path $repoRoot 'takeover_resume_roguelike.ps1'

$script:checkCount = 0
$script:failures = New-Object System.Collections.Generic.List[string]
function Assert-True {
  param([bool]$Condition, [string]$Message)
  $script:checkCount++
  if ($Condition) { Write-Host ('PASS: ' + $Message) }
  else { $script:failures.Add($Message); Write-Host ('FAIL: ' + $Message) }
}
function Assert-Equal {
  param($Actual, $Expected, [string]$Message)
  $ok = ($Actual -eq $Expected)
  $shown = [string]$Actual
  if ($shown.Length -gt 200) { $shown = $shown.Substring(0, 200) + '...' }
  Assert-True $ok ($Message + ' (expected=' + [string]$Expected + ', actual=' + $shown + ')')
}
function Assert-ParseClean {
  param([string]$Path, [string]$Label)
  $tokens = $null; $errors = $null
  [void][System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
  Assert-Equal @($errors).Count 0 ($Label + ' parses cleanly')
}

$worker = [IO.File]::ReadAllText($takeoverPath, [Text.Encoding]::UTF8)
$helper = [IO.File]::ReadAllText($helperPath, [Text.Encoding]::UTF8)
$center = [IO.File]::ReadAllText($centerPath, [Text.Encoding]::UTF8)

# v1.2.1 removes the UI-driven single-run route, including its files and helpers.
Assert-True (-not (Test-Path -LiteralPath $uiHelperPath)) 'obsolete single-run UI automation helper is removed'
Assert-True ($helper -notmatch 'function\s+Get-MaaRoguelikeResumePlan\b' -and $helper -notmatch 'function\s+Get-MaaRoguelikeErrorTaskNames\b') 'helper no longer exposes in-place resume planning functions'
Assert-True ($worker -notmatch 'Get-MaaRoguelikeResumePlan|takeover_resume_roguelike|roguelike-in-place|roguelike-single-run-started|RunTaskOnce|RunOnce|single-run') 'worker no longer uses or records single-run logic'
Assert-True ($worker -notmatch 'Get-ResumeUiDetail|function\s+Wait-GuiNew\b|Wait-GuiNew') 'worker no longer carries single-run UI diagnostics or old GUI polling'
Assert-True ($worker -notmatch 'Invoke-GameToMainMenu|StopOnUnknown|actions\.Add\(''restart-game''\)|actions\.Add\(''restart-MAA''\)|directLinkStartTriggers') 'all recovery triggers now bypass the old game-side navigation and restart fallback'
Assert-True ($center -notmatch 'takeover_resume_roguelike') 'service/CLI cleanup no longer targets the removed UI helper'
Assert-ParseClean $helperPath 'helper'
Assert-ParseClean $takeoverPath 'recovery worker'

$start = $worker.IndexOf("  # v1.2.1：停用")
$tail = $worker.IndexOf("  if (-not `$result.success) {", $start)
Assert-True ($start -ge 0 -and $tail -gt $start) 'worker has one direct-start block followed by the common result tail'
if ($start -ge 0 -and $tail -gt $start) {
  $direct = $worker.Substring($start, $tail - $start)
  Assert-Equal ([regex]::Matches($direct, "mode = 'direct-link-start'")).Count 1 'direct path records its own mode exactly once'
  Assert-True ($direct -match "actions\.Add\('click-link-start'\)") 'direct path records ordinary Link Start click'
  Assert-True ($direct -match '\$clicked = Click-MaaButton') 'direct path clicks the normal MAA Link Start button'
  Assert-True ($direct -match 'Wait-MaaTaskStarted -Pos \$pos -TimeoutSec 45') 'direct path confirms a real started task'
  Assert-True ($direct -match '\$result\.success = \$true') 'direct path sets success only after confirmation'
  # Upstream v19 adds one explicitly guarded exception: after repeated no-progress errors,
  # only the scheduler's maa-repeat-error trigger performs a deliberate L3 restart.
  $l3Pattern = "if \(\`$Trigger -eq 'maa-repeat-error'\) \{(?s:.*?)\r?\n  \}"
  $l3Matches = [regex]::Matches($direct, $l3Pattern)
  Assert-Equal $l3Matches.Count 1 'exactly one guarded repeated-no-progress repeat-error branch exists'
  $ordinary = $direct
  if ($l3Matches.Count -eq 1) {
    $l3 = $l3Matches[0].Value
    $ordinary = $direct.Remove($l3Matches[0].Index, $l3Matches[0].Length)
    Assert-True ($l3 -match "mode = 'l3-restart'" -and $l3 -match 'Restart-GameApp' -and $l3 -match 'Restart-MaaApp' -and $l3 -match 'Assert-RecoveryActive') 'repeat-error branch records its mode, restarts game then MAA, and keeps cancellation checks'
    Assert-True ($l3.IndexOf('Restart-GameApp') -lt $l3.IndexOf('Restart-MaaApp')) 'repeat-error branch restarts the game before MAA'
  }
  Assert-True ($ordinary -notmatch 'Invoke-GameToMainMenu|Get-GameScreenState|Send-GameEsc|Restart-GameApp|restart-game|\$Trigger\s*-') 'ordinary direct path never invokes game-side navigation, focuses the emulator for ESC/BACK, or restarts the game'
  Assert-True ($ordinary -notmatch "maa-repeat-error") 'the repeat-error trigger is handled only by its explicit exception branch'
  Assert-True ($direct -notmatch 'RunTaskOnce|RunOnce|single-run|single_run|Get-MaaRoguelikeResumePlan|takeover_resume_roguelike') 'direct path does not use MAA single-run automation'
  Assert-True ($ordinary -notmatch '\$directLinkStartTriggers|contains \$Trigger') 'ordinary direct path is not selected by an allow-list of triggers'
  Assert-True ($direct -match "actions\.Add\('start-MAA'\)" -and $direct -match '\$maaProc = Start-MaaApp') 'missing MAA window is started directly'
  Assert-True ($direct -match "actions\.Add\('stop-running-task'\)" -and $direct -match "actions\.Add\('stop-failed-restart-MAA'\)") 'running MAA is stopped first and only restarts when it will not idle'
  Assert-True ($direct.IndexOf('stop-running-task') -lt $direct.IndexOf("actions.Add('click-link-start')")) 'running task is stopped before clicking the shared Link Start button'
  Assert-True ($ordinary -match 'Wait-RecoverySleep 2000' -and $ordinary -match 'AddSeconds\(70\)' -and $ordinary -notmatch 'Wait-RecoverySleep 6000') 'ordinary direct path has bounded idle wait and no old six-second pre-click delay'
  Assert-True ($ordinary -notmatch 'Invoke-GameToMainMenu') 'ordinary direct path never qualifies clicking on OCR menu confirmation'
  Assert-True ($ordinary -match "result\.error = 'maa-start-not-confirmed'" -and $ordinary -match "result\.error = 'maa-not-idle'") 'unconfirmed starts and failed idle transitions fail closed'
}
$tailAt = $worker.IndexOf('if (-not $result.success) {')
$histAt = $worker.IndexOf('$entry = [ordered]@{')
Assert-True ($tailAt -gt 0 -and $histAt -gt $tailAt) 'failure tail and history recording remain after direct mode'
if ($tailAt -gt 0 -and $histAt -gt $tailAt) {
  $tailBlock = $worker.Substring($tailAt, $histAt - $tailAt)
  Assert-True ($tailBlock -match 'paused\.flag' -and $tailBlock -match 'pause-auto-recovery') 'an unconfirmed direct start still raises paused.flag and does not claim success'
  Assert-True ($tailBlock -match 'Wait-RecoverySleep 6000') 'confirmed start keeps the post-start observation delay'
}
Assert-True ($worker -match 'mode = \[string\]\$result\.mode') 'history records direct-link-start mode'
Assert-True ($worker -match 'Test-RecoveryCancelled|Get-RecoveryCancelPath') 'direct path retains cooperative cancellation checks around native clicks and waits'
Assert-True ($worker -notmatch "mode -eq 'roguelike-in-place'") 'email report no longer advertises the removed in-place recovery mode'

Write-Host ('Checks: ' + $script:checkCount + ', failures: ' + $script:failures.Count)
if ($script:failures.Count -gt 0) {
  $script:failures | ForEach-Object { Write-Host ('  - ' + $_) }
  exit 1
}
exit 0
