param(
  [string]$ConfigFile = '',
  [int]$PollSeconds = 15,
  [int]$UpConfirmSeconds = 30,
  [int]$RetryEmailSeconds = 60
)
$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot 'MAA监控配置.ps1')
$ConfigFile = Get-MonitorConfigPath -ConfigFile $ConfigFile
$cfg = Get-MonitorConfig -ConfigFile $ConfigFile
$StateDir = [string]$cfg.StateDir
if (-not $StateDir) { $StateDir = Join-Path $PSScriptRoot 'maa-monitor-state' }
if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }
$NetLog = Join-Path $StateDir 'net-status.log'
$NetStateFile = Join-Path $StateDir 'net-status-state.json'
$PauseFlag = Join-Path $StateDir 'paused.flag'

function Write-NetLog([string]$m) {
  $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m
  try { Add-Content -LiteralPath $NetLog -Value $line -Encoding UTF8 } catch {}
}

function Test-NetOnline {
  $targets = @(
    @{ Host = '223.5.5.5'; Port = 53 },
    @{ Host = '119.29.29.29'; Port = 53 },
    @{ Host = 'smtp.qq.com'; Port = 465 }
  )
  foreach ($t in $targets) {
    $client = $null
    try {
      $client = New-Object System.Net.Sockets.TcpClient
      $ar = $client.BeginConnect([string]$t.Host, [int]$t.Port, $null, $null)
      $ok = $ar.AsyncWaitHandle.WaitOne(2500, $false)
      if ($ok -and $client.Connected) {
        try { $client.EndConnect($ar) } catch {}
        return $true
      }
    } catch {} finally {
      if ($client) { try { $client.Close() } catch {} }
    }
  }
  return $false
}

function Read-NetState {
  $o = $null
  if (Test-Path -LiteralPath $NetStateFile) {
    try { $o = Get-Content -LiteralPath $NetStateFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $o = $null }
  }
  if (-not $o) {
    $o = [pscustomobject]@{
      Online = $null
      Since = ''
      LastDownAt = ''
      LastUpAt = ''
      LastReportAt = ''
      LastReportTryAt = ''
      PendingEvents = @()
    }
  }
  foreach ($f in @('Online', 'Since', 'LastDownAt', 'LastUpAt', 'LastReportAt', 'LastReportTryAt', 'PendingEvents')) {
    if (-not ($o.PSObject.Properties.Name -contains $f)) {
      $v = ''
      if ($f -eq 'Online') { $v = $null }
      if ($f -eq 'PendingEvents') { $v = @() }
      $o | Add-Member -NotePropertyName $f -NotePropertyValue $v -Force
    }
  }
  return $o
}

function Save-NetState($s) {
  try {
    $json = $s | ConvertTo-Json -Depth 6
    [System.IO.File]::WriteAllText($NetStateFile, $json, (New-Object System.Text.UTF8Encoding($false)))
  } catch {}
}

$s = Read-NetState
$now = Get-Date
$online = Test-NetOnline
$paused0 = Test-Path -LiteralPath $PauseFlag
if ($null -eq $s.Online) {
  $s.Online = $online
  $s.Since = $now.ToString('yyyy-MM-dd HH:mm:ss')
  if ($online) {
    $s.LastUpAt = $s.Since
    Write-NetLog ('ONLINE at start (' + $s.Since + ')')
  } else {
    $s.LastDownAt = $s.Since
    if (-not $paused0) {
      $ev = [pscustomobject]@{ Type = 'down'; Time = $s.Since }
      $s.PendingEvents = @($s.PendingEvents) + $ev
    } else { $s.PendingEvents = @() }
    Write-NetLog ('DOWN at start (' + $s.Since + ')')
  }
  Save-NetState $s
}
$onlineStableSince = $null
if ([bool]$s.Online -and $online) { $onlineStableSince = $now }
$lastBeat = $now

while ($true) {
  try {
    $now = Get-Date
    $online = Test-NetOnline
    $paused = Test-Path -LiteralPath $PauseFlag
    $prev = [bool]$s.Online
    if ($online -ne $prev) {
      $s.Online = $online
      if ($online) {
        $upTime = $now.ToString('yyyy-MM-dd HH:mm:ss')
        $downTime = [string]$s.LastDownAt
        $s.LastUpAt = $upTime
        $s.Since = $upTime
        $dur = ''
        if ($downTime) {
          try { $dur = ([TimeSpan]($now - [datetime]::ParseExact($downTime, 'yyyy-MM-dd HH:mm:ss', $null))).ToString() } catch {}
        }
        if (-not $paused) {
          $ev = [pscustomobject]@{ Type = 'up'; Time = $upTime; DownSince = $downTime; Duration = $dur }
          $s.PendingEvents = @($s.PendingEvents) + $ev
        } else { $s.PendingEvents = @() }
        Write-NetLog ('UP at ' + $upTime + ' | down since ' + $downTime + ' | duration ' + $dur)
        $onlineStableSince = $now
      } else {
        $downTime = $now.ToString('yyyy-MM-dd HH:mm:ss')
        $s.LastDownAt = $downTime
        $s.Since = $downTime
        if (-not $paused) {
          $ev = [pscustomobject]@{ Type = 'down'; Time = $downTime }
          $s.PendingEvents = @($s.PendingEvents) + $ev
        } else { $s.PendingEvents = @() }
        Write-NetLog ('DOWN at ' + $downTime)
        $onlineStableSince = $null
      }
      Save-NetState $s
    }

    if ($online) {
      if (-not $onlineStableSince) { $onlineStableSince = $now }
      $stable = (($now - $onlineStableSince).TotalSeconds -ge $UpConfirmSeconds)
      $pend = @($s.PendingEvents)
      $hasUp = @($pend | Where-Object { $_.Type -eq 'up' }).Count -gt 0
      $lastTry = [datetime]::MinValue
      if ($s.LastReportTryAt) { try { $lastTry = [datetime]::ParseExact([string]$s.LastReportTryAt, 'yyyy-MM-dd HH:mm:ss', $null) } catch {} }
      if ((-not $paused) -and $stable -and $hasUp -and (($now - $lastTry).TotalSeconds -ge $RetryEmailSeconds)) {
        $s.LastReportTryAt = $now.ToString('yyyy-MM-dd HH:mm:ss')
        Save-NetState $s
        $lines = New-Object System.Collections.Generic.List[string]
        [void]$lines.Add('网络状态报告 - ' + $now.ToString('yyyy-MM-dd HH:mm:ss'))
        [void]$lines.Add('')
        [void]$lines.Add('自上次报告以来的网络状态变化:')
        foreach ($e in $pend) {
          if ($e.Type -eq 'down') {
            [void]$lines.Add(('  断网: ' + $e.Time))
          } elseif ($e.Type -eq 'up') {
            $extra = ''
            if ($e.DownSince) { $extra = ' (断网开始 ' + $e.DownSince + '，持续 ' + $e.Duration + ')' }
            [void]$lines.Add(('  恢复联网: ' + $e.Time + $extra))
          }
        }
        [void]$lines.Add('')
        [void]$lines.Add('当前状态: 在线')
        [void]$lines.Add('')
        [void]$lines.Add('【报告注释】断网=网络连接中断；恢复联网=网络恢复，括号内为中断开始时间和持续时长。')
        [void]$lines.Add('完整日志: ' + $NetLog)
        $subj = 'MAA网络报告 ' + $now.ToString('MM-dd HH:mm') + ' 网络状态变化'
        $subjFile = Join-Path $StateDir 'net_report_subject.txt'
        $bodyFile = Join-Path $StateDir 'net_report_body.txt'
        [System.IO.File]::WriteAllText($subjFile, $subj, (New-Object System.Text.UTF8Encoding($false)))
        [System.IO.File]::WriteAllText($bodyFile, ($lines -join "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
        try {
          & (Join-Path $PSScriptRoot 'send_alert_mail.ps1') -SubjectFile $subjFile -BodyFile $bodyFile | Out-Null
          $s.PendingEvents = @()
          $s.LastReportAt = $now.ToString('yyyy-MM-dd HH:mm:ss')
          Write-NetLog ('report sent at ' + $s.LastReportAt)
        } catch {
          Write-NetLog ('report send failed: ' + $_.Exception.Message)
        }
        Save-NetState $s
      }
    } else {
      $onlineStableSince = $null
    }

    if (($now - $lastBeat).TotalSeconds -ge 300) {
      $lastBeat = $now
      $pendCount = @($s.PendingEvents).Count
      Write-NetLog ('state=' + $(if ($online) { 'online' } else { 'offline' }) + ' pending=' + $pendCount)
    }
  } catch {
    Write-NetLog ('loop error: ' + $_.Exception.Message)
  }
  Start-Sleep -Seconds $PollSeconds
}
