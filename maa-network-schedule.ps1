# 网络环境 / 校园网断网时段判断（供各监控脚本 dot-source）
# 配置字段：
#   NetworkMode      : home（家用网，默认不断网） | campus（校园网，按窗口断网）
#   NetworkCutStart  : 断网开始时间 HH:mm
#   NetworkCutEnd    : 断网结束时间 HH:mm
#   NetworkCutDays   : 断网开始的星期，0=周日 1=周一 ... 6=周六
#                      开始时间晚于结束时间时表示跨零点到次日；
#                      例：NetworkCutDays=[0,1,2,3,4] + 23:30 -> 06:30
#                          表示周日~周四晚 23:30 起断网到次日 06:30，周五/周六晚不断网

function Get-NetworkConfig {
  param([string]$ConfigFile = '')
  if (-not $ConfigFile) { $ConfigFile = Join-Path $PSScriptRoot 'maa-monitor-config.json' }
  $mode = 'home'
  $start = '23:30'
  $end = '06:30'
  $days = @(0, 1, 2, 3, 4)
  try {
    if (Test-Path -LiteralPath $ConfigFile) {
      $c = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
      if ($c.PSObject.Properties.Name -contains 'NetworkMode' -and $c.NetworkMode) { $mode = ([string]$c.NetworkMode).ToLowerInvariant() }
      if ($c.PSObject.Properties.Name -contains 'NetworkCutStart' -and $c.NetworkCutStart) { $start = [string]$c.NetworkCutStart }
      if ($c.PSObject.Properties.Name -contains 'NetworkCutEnd' -and $c.NetworkCutEnd) { $end = [string]$c.NetworkCutEnd }
      if ($c.PSObject.Properties.Name -contains 'NetworkCutDays' -and $null -ne $c.NetworkCutDays) {
        $days = @()
        foreach ($d in @($c.NetworkCutDays)) { try { $days += [int]$d } catch {} }
      }
    }
  } catch {}
  return [pscustomobject]@{ Mode = $mode; Start = $start; End = $end; Days = $days }
}

function Test-NetworkCut {
  param([string]$ConfigFile = '', [datetime]$Now = (Get-Date))
  try {
    $n = Get-NetworkConfig -ConfigFile $ConfigFile
    if ($n.Mode -ne 'campus') { return $false }
    if ($null -eq $n.Days -or @($n.Days).Count -eq 0) { return $false }
    $s = [TimeSpan]::Parse($n.Start, [Globalization.CultureInfo]::InvariantCulture)
    $e = [TimeSpan]::Parse($n.End, [Globalization.CultureInfo]::InvariantCulture)
    $tod = $Now.TimeOfDay
    $dow = [int]$Now.DayOfWeek
    if ($s -le $e) {
      return (($n.Days -contains $dow) -and ($tod -ge $s) -and ($tod -lt $e))
    }
    if ($tod -ge $s) { return ($n.Days -contains $dow) }
    if ($tod -lt $e) { $yd = ($dow + 6) % 7; return ($n.Days -contains $yd) }
    return $false
  } catch { return $false }
}

function Get-NetworkStatusText {
  param([string]$ConfigFile = '')
  try {
    $n = Get-NetworkConfig -ConfigFile $ConfigFile
    if ($n.Mode -ne 'campus') { return '家用网（默认不断网）' }
    $names = @('周日', '周一', '周二', '周三', '周四', '周五', '周六')
    $ds = @()
    foreach ($d in ($n.Days | Sort-Object)) { if ($d -ge 0 -and $d -le 6) { $ds += $names[$d] } }
    $dayTxt = $ds -join '/'
    if (-not $dayTxt) { $dayTxt = '未选' }
    $cut = Test-NetworkCut -ConfigFile $ConfigFile
    return ('校园网（' + $dayTxt + ' ' + $n.Start + '-' + $n.End + ' 断网，当前' + $(if ($cut) { '断网时段内：暂停告警与自动接管' } else { '非断网时段' }) + '）')
  } catch { return '家用网（默认不断网）' }
}

function Get-NetworkCutWindow {
  param([string]$ConfigFile = '', [datetime]$Now = (Get-Date))
  try {
    $n = Get-NetworkConfig -ConfigFile $ConfigFile
    if ($n.Mode -ne 'campus') { return $null }
    if ($null -eq $n.Days -or @($n.Days).Count -eq 0) { return $null }
    $s = [TimeSpan]::Parse($n.Start, [Globalization.CultureInfo]::InvariantCulture)
    $e = [TimeSpan]::Parse($n.End, [Globalization.CultureInfo]::InvariantCulture)
    $tod = $Now.TimeOfDay
    $dow = [int]$Now.DayOfWeek
    $days = @($n.Days)
    if ($s -le $e) {
      if (($days -contains $dow) -and ($tod -ge $s) -and ($tod -lt $e)) {
        return [pscustomobject]@{ Start = $Now.Date.Add($s); End = $Now.Date.Add($e) }
      }
      return $null
    }
    if ($tod -ge $s) {
      if ($days -contains $dow) { return [pscustomobject]@{ Start = $Now.Date.Add($s); End = $Now.Date.AddDays(1).Add($e) } }
    } elseif ($tod -lt $e) {
      $yd = ($dow + 6) % 7
      if ($days -contains $yd) { return [pscustomobject]@{ Start = $Now.Date.AddDays(-1).Add($s); End = $Now.Date.Add($e) } }
    }
  } catch {}
  return $null
}

function Get-NextCutEnd {
  param([string]$ConfigFile = '', [datetime]$Now = (Get-Date))
  $w = Get-NetworkCutWindow -ConfigFile $ConfigFile -Now $Now
  if ($w) { return $w.End }
  try {
    $n = Get-NetworkConfig -ConfigFile $ConfigFile
    if ($n.Mode -ne 'campus') { return $null }
    if ($null -eq $n.Days -or @($n.Days).Count -eq 0) { return $null }
    $s = [TimeSpan]::Parse($n.Start, [Globalization.CultureInfo]::InvariantCulture)
    $e = [TimeSpan]::Parse($n.End, [Globalization.CultureInfo]::InvariantCulture)
    $days = @($n.Days)
    $best = $null
    for ($off = 0; $off -le 7; $off++) {
      $d = $Now.Date.AddDays($off)
      if (-not ($days -contains [int]$d.DayOfWeek)) { continue }
      $sdt = $d.Add($s)
      if ($sdt -le $Now) { continue }
      if ($null -eq $best -or $sdt -lt $best) { $best = $sdt }
    }
    if ($best) {
      $edt = $best.Date.Add($e)
      if ($s -gt $e) { $edt = $edt.AddDays(1) }
      return $edt
    }
  } catch {}
  return $null
}
