param(
  [string]$ConfigFile = ''
)
$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot 'MAA监控配置.ps1')
$ConfigFile = Get-MonitorConfigPath -ConfigFile $ConfigFile
$cfg = Get-MonitorConfig -ConfigFile $ConfigFile
. (Join-Path $PSScriptRoot 'maa-network-schedule.ps1')
. (Join-Path $PSScriptRoot 'MAA游戏助手.ps1')
$StateDir = $cfg.StateDir
$Cli = Join-Path $PSScriptRoot 'MAA监控中心.ps1'
$PSExe = Join-Path $PSHOME 'powershell.exe'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:actionProc = $null
$script:actionLabel = ''

function Read-ShareTail([string]$path, [int]$maxBytes = 200000) {
  try {
    $fs = [System.IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
    try {
      $len = $fs.Length
      $start = [Math]::Max(0, $len - $maxBytes)
      [void]$fs.Seek($start, 'Begin')
      $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
      $t = $sr.ReadToEnd(); $sr.Dispose()
      return $t
    } finally { $fs.Dispose() }
  } catch { return '' }
}

function Get-LiveStatusText {
  $now = Get-Date
  $lines = New-Object System.Collections.ArrayList
  [void]$lines.Add('时间: ' + $now.ToString('yyyy-MM-dd HH:mm:ss'))
  $svcPid = 0; $svcAlive = $false
  $lock = Join-Path $StateDir 'service.lock'
  if (Test-Path -LiteralPath $lock) {
    try { $svcPid = [int]((Get-Content -LiteralPath $lock -Raw).Trim() -split '\s+')[0] } catch {}
    if ($svcPid -gt 0) { if (Get-Process -Id $svcPid -ErrorAction SilentlyContinue) { $svcAlive = $true } }
  }
  $hb = $null; $hbAge = -1
  $hbPath = Join-Path $StateDir 'heartbeat.json'
  if (Test-Path -LiteralPath $hbPath) { try { $hb = Get-Content -LiteralPath $hbPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch {} }
  if ($hb -and $hb.time) { try { $hbAge = [Math]::Round(($now - [datetime]::Parse([string]$hb.time)).TotalSeconds, 0) } catch {} }
  if ($svcAlive -and $hbAge -ge 0 -and $hbAge -le 20) { [void]$lines.Add('服务: 运行中  pid=' + $svcPid + '  心跳=' + $hbAge + '秒前') }
  elseif ($svcAlive) { [void]$lines.Add('服务: 进程在但心跳异常  pid=' + $svcPid + '  心跳=' + $hbAge + '秒前') }
  else { [void]$lines.Add('服务: 未运行') }
  $paused = Test-Path -LiteralPath (Join-Path $StateDir 'paused.flag')
  [void]$lines.Add('自动接管: ' + $(if ($paused) { '已暂停' } else { '启用中' }))
  $maxLvl = Test-Path -LiteralPath (Join-Path $StateDir 'max-level.flag')
  [void]$lines.Add('满级待机: ' + $(if ($maxLvl) { '是（仅保留邮件应答）' } else { '否' }))
  [void]$lines.Add('网络环境: ' + (Get-NetworkStatusText -ConfigFile $ConfigFile))
  if ($hb) {
    $childStr = ''
    if ($hb.children) {
      foreach ($p in $hb.children.PSObject.Properties) {
        $alive = $false
        try { if ($p.Value.pid -gt 0) { if (Get-Process -Id ([int]$p.Value.pid) -ErrorAction SilentlyContinue) { $alive = $true } } } catch {}
        $disabled = $false; $childState = ''; $nextRetry = ''
        try { if ($p.Value.PSObject.Properties['disabled']) { $disabled = [bool]$p.Value.disabled } } catch {}
        try { if ($p.Value.PSObject.Properties['state']) { $childState = [string]$p.Value.state } } catch {}
        try { if ($p.Value.PSObject.Properties['nextRetry']) { $nextRetry = [string]$p.Value.nextRetry } } catch {}
        if ($disabled -or $childState -eq 'disabled') { $childLabel = 'DISABLED(未配置或无效)' }
        elseif ($alive) { $childLabel = 'OK' }
        elseif ($childState -eq 'backoff') { $childLabel = 'BACKOFF ' + $nextRetry }
        elseif ($childState -eq 'standby') { $childLabel = 'STANDBY' }
        else { $childLabel = 'DEAD' }
        $childStr += ($p.Name + '=' + $childLabel + '  ')
      }
    }
    [void]$lines.Add('监控子进程: ' + $childStr.Trim())
    $hasMailFlag = $false
    try { $hasMailFlag = [bool]($hb.PSObject.Properties['mailConfigured']) } catch {}
    if ($hasMailFlag) {
      if ([bool]$hb.mailConfigured) { [void]$lines.Add('邮件应答: 已配置') }
      else { [void]$lines.Add('邮件应答: 已禁用（' + [string]$hb.mailMessage + '）；其它监控照常运行') }
    }
    [void]$lines.Add('接管运行中: ' + [bool]$hb.recoveryRunning + '   MAA状态(心跳): ' + $hb.maaState + ' / alive=' + [bool]$hb.maaAlive)
  } else {
    [void]$lines.Add('监控子进程: (无心跳数据)')
  }
  $maa = @(Get-Process -Name $cfg.MaaProcessName -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1)
  if ($maa.Count -gt 0) {
    $m = $maa[0]
    $resp = $true; try { $resp = [bool]$m.Responding } catch {}
    [void]$lines.Add('MAA: 运行中 pid=' + $m.Id + ' 响应=' + $resp)
    [void]$lines.Add('     窗口: ' + $m.MainWindowTitle)
  } else { [void]$lines.Add('MAA: 未运行') }
  try {
    $wake = Get-MaaStartUpTaskState -Cfg $cfg
    $wakeLine = '开始唤醒任务: ' + $wake.Text
    if ($wake.Profile) { $wakeLine += '（配置档案=' + $wake.Profile + '）' }
    [void]$lines.Add($wakeLine)
  } catch { [void]$lines.Add('开始唤醒任务: 检测异常') }
  $lr = Join-Path $StateDir 'last-recover.json'
  if (Test-Path -LiteralPath $lr) {
    try {
      $r = Get-Content -LiteralPath $lr -Raw -Encoding UTF8 | ConvertFrom-Json
      $st = '失败'; if ($r.success) { $st = '成功' }
      [void]$lines.Add('最近接管: ' + $r.time + '  ' + $r.trigger + '  L' + $r.level + '  ' + $st + '  ' + $r.error)
    } catch {}
  }
  $evPath = Join-Path $StateDir 'events.jsonl'
  [void]$lines.Add('')
  [void]$lines.Add('最近事件:')
  if (Test-Path -LiteralPath $evPath) {
    try {
      $evs = @(Get-Content -LiteralPath $evPath -Encoding UTF8 -ErrorAction SilentlyContinue | Where-Object { $_ -and $_.Trim() } | Select-Object -Last 8)
      if ($evs.Count -eq 0) { [void]$lines.Add('  (无)') }
      foreach ($l in $evs) {
        try {
          $e = $l | ConvertFrom-Json
          $rep = ''
          if ($e.report) { $rep = '  报告: ' + (Split-Path ([string]$e.report) -Leaf) }
          [void]$lines.Add('  [' + $e.time + '] ' + $e.type + ' | ' + $e.detail + $rep)
          try { [void]$lines.Add('      注释: ' + (Get-MaaEventAnnotation -Type ([string]$e.type) -Detail ([string]$e.detail))) } catch { [void]$lines.Add('      注释: 未知事件') }
        } catch { [void]$lines.Add('  ' + $l); [void]$lines.Add('      注释: 未知事件') }
      }
    } catch {}
  }
  [void]$lines.Add('')
  $tail = Read-ShareTail $cfg.GuiLog 100000
  if ($tail) {
    $keys = @($tail -split "`r?`n" | Where-Object { $_ -match '任务出错|任务已结束|任务已全部完成|开始任务:|任务完成|开始战斗|战斗完成|已停止' } | Select-Object -Last 6)
    if ($keys.Count -gt 0) {
      [void]$lines.Add('MAA 最近日志:')
      foreach ($k in $keys) { [void]$lines.Add('  ' + $k) }
    }
  }
  return ($lines -join "`r`n")
}

$form = New-Object System.Windows.Forms.Form
$form.Text = 'MAA 监控面板'
$form.Size = New-Object System.Drawing.Size(760, 660)
$form.StartPosition = 'CenterScreen'
$form.MinimumSize = New-Object System.Drawing.Size(640, 520)
$form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
$form.TopMost = $false

$table = New-Object System.Windows.Forms.TableLayoutPanel
$table.Dock = 'Fill'
$table.ColumnCount = 1
$table.RowCount = 3
$csP100 = New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent); $csP100.Width = 100
[void]$table.ColumnStyles.Add($csP100)
$rsP100 = New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent); $rsP100.Height = 100
[void]$table.RowStyles.Add($rsP100)
[void]$table.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
$rs150 = New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute); $rs150.Height = 150
[void]$table.RowStyles.Add($rs150)
$table.Padding = New-Object System.Windows.Forms.Padding(8)

$statusBox = New-Object System.Windows.Forms.TextBox
$statusBox.Multiline = $true
$statusBox.ReadOnly = $true
$statusBox.ScrollBars = 'Vertical'
$statusBox.Dock = 'Fill'
$statusBox.Font = New-Object System.Drawing.Font('Consolas', 9)
$table.Controls.Add($statusBox, 0, 0)

$flow = New-Object System.Windows.Forms.FlowLayoutPanel
$flow.Dock = 'Fill'
$flow.AutoSize = $true
$flow.AutoSizeMode = 'GrowAndShrink'
$flow.WrapContents = $true
$flow.Padding = New-Object System.Windows.Forms.Padding(0, 6, 0, 6)
$table.Controls.Add($flow, 0, 1)

$logBox = New-Object System.Windows.Forms.TextBox
$logBox.Multiline = $true
$logBox.ReadOnly = $true
$logBox.ScrollBars = 'Vertical'
$logBox.Dock = 'Fill'
$logBox.Font = New-Object System.Drawing.Font('Consolas', 8.5)
$table.Controls.Add($logBox, 0, 2)

$form.Controls.Add($table)

function Append-Log([string]$t) {
  if (-not $t) { return }
  $logBox.AppendText($t + "`r`n")
}

function Run-CliAsync([string]$argLine, [string]$label) {
  if ($script:actionProc -and -not $script:actionProc.HasExited) {
    Append-Log ('请稍等，上一个操作还在执行: ' + $script:actionLabel)
    return
  }
  Append-Log ('--- ' + $label + ' ---')
  $cmd = '[Console]::OutputEncoding=[System.Text.Encoding]::UTF8; & ''' + $Cli + ''' ' + $argLine
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $PSExe
  $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -Command "' + $cmd + '"'
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
  $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
  $p = New-Object System.Diagnostics.Process
  $p.StartInfo = $psi
  try {
    [void]$p.Start()
    $script:actionProc = $p
    $script:actionLabel = $label
  } catch { Append-Log ('启动失败: ' + $_.Exception.Message) }
}

function New-Btn([string]$text, [int]$w, [scriptblock]$onClick) {
  $b = New-Object System.Windows.Forms.Button
  $b.Text = $text
  $b.Width = $w
  $b.Height = 30
  $b.Margin = New-Object System.Windows.Forms.Padding(0, 0, 6, 6)
  $b.Add_Click($onClick)
  return $b
}

function Get-MailConfigPath { return (Join-Path $PSScriptRoot 'mail-config.json') }

function Save-MailSettings([string]$from, [string]$authCode, [string]$to, [string]$smtpServer, [int]$smtpPort, [string]$imapServer, [int]$imapPort) {
  $mailPath = Get-MailConfigPath
  $obj = [pscustomobject]@{
    Server = $smtpServer
    Port = $smtpPort
    User = $from
    Password = $authCode
    From = $from
    To = $to
    ImapServer = $imapServer
    ImapPort = $imapPort
    RequiresAuthentication = $true
  }
  Save-MailConfig -MailConfig $obj -ConfigFile $mailPath | Out-Null
  $mcfg = Get-MonitorConfig -ConfigFile $ConfigFile
  if ($mcfg.PSObject.Properties.Name -contains 'OwnerEmail') { $mcfg.OwnerEmail = $to }
  else { $mcfg | Add-Member -NotePropertyName OwnerEmail -NotePropertyValue $to }
  Save-MonitorConfig -Config $mcfg -ConfigFile $ConfigFile | Out-Null
}

function Show-SmtpGuide {
  $g = New-Object System.Windows.Forms.Form
  $g.Text = 'QQ邮箱 SMTP/IMAP 开启教程'
  $g.Size = New-Object System.Drawing.Size(760, 600)
  $g.StartPosition = 'CenterParent'
  $g.Font = $form.Font
  $tb = New-Object System.Windows.Forms.TextBox
  $tb.Multiline = $true
  $tb.ReadOnly = $true
  $tb.ScrollBars = 'Vertical'
  $tb.Dock = 'Fill'
  $tb.Text = @'
QQ邮箱 开启 SMTP/IMAP 并获取授权码（官方步骤，来源 help.mail.qq.com/detail/0/1087）

第一步：进入账号安全设置
  1. 用浏览器登录 QQ邮箱网页版：https://mail.qq.com
  2. 点击顶部「设置」，选择「账号与安全」。

第二步：开启服务
  在账户安全页面找到「POP3/IMAP/SMTP/Exchange/CardDAV 服务」区域，
  打开对应服务开关（IMAP/SMTP 服务）。

第三步：验证密保并获取授权码
  1. 按页面提示，用绑定的手机号发送指定内容到指定号码。
  2. 发送后点击「我已发送」。
  3. 验证通过后页面会弹出 16 位授权码，立即复制。

第四步：管理授权码（可选）
  路径：账号与安全 → 设备管理 → 授权码管理。
  可停用/重置授权码；遗忘或泄露时重置，旧授权码会立即失效。

服务器参数（QQ邮箱）：
  SMTP 发信：smtp.qq.com    端口 465（SSL/TLS）
  IMAP 收信：imap.qq.com    端口 993（SSL/TLS）
  用户名：完整 QQ 邮箱地址；密码：16 位授权码（不是 QQ 登录密码）

注意：
  · 本工具需要「发件邮箱」开启 IMAP 和 SMTP；「收件邮箱」无需任何设置。
  · 授权码只显示一次，请复制保存；不要告诉他人或在陌生网页输入。
  · 官方教程：https://help.mail.qq.com/detail/0/1087
'@
  $bar = New-Object System.Windows.Forms.FlowLayoutPanel
  $bar.Dock = 'Bottom'
  $bar.AutoSize = $true
  $bar.Padding = New-Object System.Windows.Forms.Padding(8)
  $b1 = New-Object System.Windows.Forms.Button
  $b1.Text = '打开QQ邮箱网页版'; $b1.Width = 150; $b1.Height = 30
  $b1.Add_Click({ try { Start-Process 'https://mail.qq.com' } catch {} })
  $b2 = New-Object System.Windows.Forms.Button
  $b2.Text = '打开官方教程'; $b2.Width = 120; $b2.Height = 30
  $b2.Add_Click({ try { Start-Process 'https://help.mail.qq.com/detail/0/1087' } catch {} })
  $b3 = New-Object System.Windows.Forms.Button
  $b3.Text = '关闭'; $b3.Width = 80; $b3.Height = 30
  $b3.Add_Click({ $g.Close() })
  $bar.Controls.AddRange(@($b1, $b2, $b3))
  $g.Controls.Add($tb)
  $g.Controls.Add($bar)
  [void]$g.ShowDialog()
}

function Show-MailSettings {
  $mailPath = Get-MailConfigPath
  $mc = $null
  if (Test-Path -LiteralPath $mailPath) { try { $mc = Get-MailConfig -ConfigFile $mailPath } catch {} }
  $d = New-Object System.Windows.Forms.Form
  $d.Text = '邮箱设置（发件 / 收件）'
  $d.Size = New-Object System.Drawing.Size(620, 520)
  $d.StartPosition = 'CenterParent'
  $d.FormBorderStyle = 'FixedDialog'
  $d.MaximizeBox = $false
  $d.MinimizeBox = $false
  $d.Font = $form.Font

  $tbl = New-Object System.Windows.Forms.TableLayoutPanel
  $tbl.Dock = 'Fill'
  $tbl.ColumnCount = 2
  $tbl.Padding = New-Object System.Windows.Forms.Padding(10)
  $csAbs = New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Absolute); $csAbs.Width = 210
  [void]$tbl.ColumnStyles.Add($csAbs)
  $csPct = New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent); $csPct.Width = 100
  [void]$tbl.ColumnStyles.Add($csPct)
  for ($i = 0; $i -lt 8; $i++) { $rs34 = New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute); $rs34.Height = 34; [void]$tbl.RowStyles.Add($rs34) }
  [void]$tbl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))

  $initFrom = ''; $initAuth = ''; $initTo = [string]$cfg.OwnerEmail
  $initSmtp = 'smtp.qq.com'; $initSmtpPort = '465'; $initImap = 'imap.qq.com'; $initImapPort = '993'
  if ($mc) {
    if ($mc.From) { $initFrom = [string]$mc.From } elseif ($mc.User) { $initFrom = [string]$mc.User }
    if ($mc.Password) { $initAuth = [string]$mc.Password }
    if ($mc.To) { $initTo = [string]$mc.To }
    if ($mc.Server) { $initSmtp = [string]$mc.Server }
    if ($mc.Port) { $initSmtpPort = [string]$mc.Port }
    if ($mc.PSObject.Properties.Name -contains 'ImapServer' -and $mc.ImapServer) { $initImap = [string]$mc.ImapServer }
    if ($mc.PSObject.Properties.Name -contains 'ImapPort' -and $mc.ImapPort) { $initImapPort = [string]$mc.ImapPort }
  }

  function Add-Field([int]$row, [string]$label, [string]$value, [bool]$secret) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $label; $l.Dock = 'Fill'; $l.TextAlign = 'MiddleLeft'
    $t = New-Object System.Windows.Forms.TextBox
    $t.Dock = 'Fill'; $t.Text = $value
    if ($secret) { $t.UseSystemPasswordChar = $true }
    $tbl.Controls.Add($l, 0, $row)
    $tbl.Controls.Add($t, 1, $row)
    return $t
  }
  $tbFrom = Add-Field 0 '发件邮箱（QQ邮箱）' $initFrom $false
  $tbAuth = Add-Field 1 '授权码（16位，非QQ密码）' $initAuth $true
  $tbTo = Add-Field 2 '收件邮箱（接收通知/回复）' $initTo $false
  $tbSmtp = Add-Field 3 'SMTP 服务器' $initSmtp $false
  $tbSmtpPort = Add-Field 4 'SMTP 端口' $initSmtpPort $false
  $tbImap = Add-Field 5 'IMAP 服务器' $initImap $false
  $tbImapPort = Add-Field 6 'IMAP 端口' $initImapPort $false

  $status = New-Object System.Windows.Forms.Label
  $status.Dock = 'Fill'
  $status.Text = '授权码在 QQ邮箱：设置 → 账号与安全 → 安全设置 → POP3/IMAP/SMTP 服务 → 生成授权码'
  $tbl.Controls.Add($status, 0, 7)
  $tbl.SetColumnSpan($status, 2)

  $bar = New-Object System.Windows.Forms.FlowLayoutPanel
  $bar.AutoSize = $true
  $bar.Dock = 'Fill'

  function Save-FromForm {
    $f = $tbFrom.Text.Trim(); $a = $tbAuth.Text.Trim(); $to = $tbTo.Text.Trim()
    $ss = $tbSmtp.Text.Trim(); $is = $tbImap.Text.Trim()
    $sp = 0; $ip = 0
    $emailRe = '^[^@\s]+@[^@\s]+\.[^@\s]+$'
    if ($f -notmatch $emailRe) { throw '发件邮箱格式不正确' }
    if ($a -eq '') { throw '授权码不能为空（QQ邮箱的16位授权码）' }
    if ($to -notmatch $emailRe) { throw '收件邮箱格式不正确' }
    if (-not $ss) { throw 'SMTP 服务器不能为空' }
    if (-not $is) { throw 'IMAP 服务器不能为空' }
    if (-not [int]::TryParse($tbSmtpPort.Text.Trim(), [ref]$sp) -or $sp -lt 1 -or $sp -gt 65535) { throw 'SMTP 端口不正确' }
    if (-not [int]::TryParse($tbImapPort.Text.Trim(), [ref]$ip) -or $ip -lt 1 -or $ip -gt 65535) { throw 'IMAP 端口不正确' }
    Save-MailSettings $f $a $to $ss $sp $is $ip
  }

  $btnSave = New-Object System.Windows.Forms.Button
  $btnSave.Text = '保存'; $btnSave.Width = 80; $btnSave.Height = 30
  $btnSave.Add_Click({
    try { Save-FromForm; $status.Text = '已保存。重启服务后生效（点「保存并重启服务」）。' }
    catch { [void][System.Windows.Forms.MessageBox]::Show($_.Exception.Message, '邮箱设置') }
  })
  $btnTest = New-Object System.Windows.Forms.Button
  $btnTest.Text = '测试发信'; $btnTest.Width = 100; $btnTest.Height = 30
  $btnTest.Add_Click({
    try { Save-FromForm } catch { [void][System.Windows.Forms.MessageBox]::Show($_.Exception.Message, '邮箱设置'); return }
    try {
      $psi = New-Object System.Diagnostics.ProcessStartInfo
      $psi.FileName = $PSExe
      $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $PSScriptRoot 'smtp_alert.ps1') + '" -Subject "MAA监控 测试邮件" -Body "这是一封 MAA 监控邮箱设置的测试邮件，收到说明发信配置正确。" -ConfigFile "' + (Get-MailConfigPath) + '"'
      $psi.UseShellExecute = $false
      $psi.CreateNoWindow = $true
      $psi.RedirectStandardOutput = $true
      $psi.RedirectStandardError = $true
      $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
      $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
      $p = [System.Diagnostics.Process]::Start($psi)
      if (-not $p.WaitForExit(30000)) { try { $p.Kill() } catch {}; throw '测试发信超时（30秒）' }
      $o = $p.StandardOutput.ReadToEnd(); $e = $p.StandardError.ReadToEnd()
      $status.Text = ('测试结果: ' + ($o + ' ' + $e).Trim())
      [void][System.Windows.Forms.MessageBox]::Show(('测试发信结果:' + "`r`n" + $o + "`r`n" + $e), '测试发信')
    } catch { [void][System.Windows.Forms.MessageBox]::Show('测试发信失败: ' + $_.Exception.Message, '测试发信') }
  })
  $btnSaveRestart = New-Object System.Windows.Forms.Button
  $btnSaveRestart.Text = '保存并重启服务'; $btnSaveRestart.Width = 126; $btnSaveRestart.Height = 30
  $btnSaveRestart.Add_Click({
    try { Save-FromForm } catch { [void][System.Windows.Forms.MessageBox]::Show($_.Exception.Message, '邮箱设置'); return }
    $cmd = "[Console]::OutputEncoding=[System.Text.Encoding]::UTF8; & '" + $Cli + "' stop; Start-Sleep -Seconds 2; & '" + $Cli + "' start"
    try { Start-Process -FilePath $PSExe -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-Command',$cmd) -WindowStyle Hidden | Out-Null } catch {}
    $status.Text = '已保存，已请求重启监控服务（约10秒生效）。'
    [void][System.Windows.Forms.MessageBox]::Show('已保存并请求重启服务（约10秒生效）。', '邮箱设置')
  })
  $btnGuide = New-Object System.Windows.Forms.Button
  $btnGuide.Text = 'QQ邮箱开通教程'; $btnGuide.Width = 126; $btnGuide.Height = 30
  $btnGuide.Add_Click({ Show-SmtpGuide })
  $btnClose = New-Object System.Windows.Forms.Button
  $btnClose.Text = '关闭'; $btnClose.Width = 70; $btnClose.Height = 30
  $btnClose.Add_Click({ $d.Close() })
  $bar.Controls.AddRange(@($btnSave, $btnTest, $btnSaveRestart, $btnGuide, $btnClose))
  $tbl.Controls.Add($bar, 0, 8)
  $tbl.SetColumnSpan($bar, 2)
  $d.Controls.Add($tbl)
  [void]$d.ShowDialog()
}

function Show-NetworkSettings {
  $n = Get-NetworkConfig -ConfigFile $ConfigFile
  $d = New-Object System.Windows.Forms.Form
  $d.Text = '网络环境（家用网 / 校园网断网时段）'
  $d.Size = New-Object System.Drawing.Size(660, 540)
  $d.StartPosition = 'CenterParent'
  $d.FormBorderStyle = 'FixedDialog'
  $d.MaximizeBox = $false
  $d.MinimizeBox = $false
  $d.Font = $form.Font

  $lblMode = New-Object System.Windows.Forms.Label
  $lblMode.Text = '网络环境：'; $lblMode.Location = New-Object System.Drawing.Point(16, 18); $lblMode.AutoSize = $true
  $rbHome = New-Object System.Windows.Forms.RadioButton
  $rbHome.Text = '家用网（默认不断网）'; $rbHome.Location = New-Object System.Drawing.Point(110, 14); $rbHome.AutoSize = $true
  $rbCampus = New-Object System.Windows.Forms.RadioButton
  $rbCampus.Text = '校园网（以下时段断网）'; $rbCampus.Location = New-Object System.Drawing.Point(330, 14); $rbCampus.AutoSize = $true
  if ($n.Mode -eq 'campus') { $rbCampus.Checked = $true } else { $rbHome.Checked = $true }

  $grp = New-Object System.Windows.Forms.GroupBox
  $grp.Text = '校园网断网时段（断网时段内：不告警、不自动接管、不点按钮）'
  $grp.Location = New-Object System.Drawing.Point(14, 48)
  $grp.Size = New-Object System.Drawing.Size(616, 130)

  $lblS = New-Object System.Windows.Forms.Label
  $lblS.Text = '断网开始（HH:mm）'; $lblS.Location = New-Object System.Drawing.Point(18, 30); $lblS.AutoSize = $true
  $tbStart = New-Object System.Windows.Forms.TextBox
  $tbStart.Location = New-Object System.Drawing.Point(150, 26); $tbStart.Width = 70; $tbStart.Text = $n.Start
  $lblE = New-Object System.Windows.Forms.Label
  $lblE.Text = '断网结束（HH:mm）'; $lblE.Location = New-Object System.Drawing.Point(250, 30); $lblE.AutoSize = $true
  $tbEnd = New-Object System.Windows.Forms.TextBox
  $tbEnd.Location = New-Object System.Drawing.Point(382, 26); $tbEnd.Width = 70; $tbEnd.Text = $n.End
  $lblX = New-Object System.Windows.Forms.Label
  $lblX.Text = '开始晚于结束表示跨零点到次日'; $lblX.Location = New-Object System.Drawing.Point(462, 30); $lblX.AutoSize = $true
  $lblD = New-Object System.Windows.Forms.Label
  $lblD.Text = '断网开始的晚上（跨零点到次日结束）：'; $lblD.Location = New-Object System.Drawing.Point(18, 66); $lblD.AutoSize = $true
  $dayNames = @('周日', '周一', '周二', '周三', '周四', '周五', '周六')
  $dayBoxes = @()
  for ($i = 0; $i -lt 7; $i++) {
    $cb = New-Object System.Windows.Forms.CheckBox
    $cb.Text = $dayNames[$i]
    $cb.Location = New-Object System.Drawing.Point((22 + $i * 80), 94)
    $cb.AutoSize = $true
    if ($n.Days -contains $i) { $cb.Checked = $true }
    $dayBoxes += $cb
  }
  $grp.Controls.AddRange(@($lblS, $tbStart, $lblE, $tbEnd, $lblX, $lblD))
  foreach ($cb in $dayBoxes) { $grp.Controls.Add($cb) }

  $hint = New-Object System.Windows.Forms.TextBox
  $hint.Multiline = $true; $hint.ReadOnly = $true
  $hint.Location = New-Object System.Drawing.Point(14, 186)
  $hint.Size = New-Object System.Drawing.Size(616, 120)
  $hint.Text = @'
用法说明：
1. 家用网：默认不断网，监控与自动接管全天照常工作。
2. 校园网：勾选「断网开始的晚上」，并填开始/结束时间。
   例：勾选 周日~周四、开始 23:30、结束 06:30：
      周日 23:30 断网 → 周一 06:30 恢复；
      周五晚、周六晚不断网（因为周五、周六没有勾选）。
   （断网窗口开始日勾选的是“这一天的晚上”，若开始时间晚于结束时间则为跨零点到次日。）
3. 断网时段内：不写触发事件、不发邮件、不执行自动接管；各监控计时器清零。
4. 断网时段结束后的下一轮检查起恢复正常；若 MAA 此时处于空闲，约 5 分钟后会自动接管。
5. 断网开始时弹窗询问是否允许睡眠电脑；同意则先让游戏退出，再睡到联网时段开始点并自动唤醒。
6. 唤醒后弹窗询问是否允许启动 MAA 任务；同意会启动；回答“不允许”或超时也会按联网时段计划自动启动游戏与 MAA 挂机。
'@

  $grpAsk = New-Object System.Windows.Forms.GroupBox
  $grpAsk.Text = '断网/联网时段自动操作（断网睡眠、联网启动都会先弹窗询问）'
  $grpAsk.Location = New-Object System.Drawing.Point(14, 312)
  $grpAsk.Size = New-Object System.Drawing.Size(616, 78)
  $cbSleepAsk = New-Object System.Windows.Forms.CheckBox
  $cbSleepAsk.Text = '断网开始时询问：是否允许把电脑睡眠到联网时段开始（会先结束游戏进程）'
  $cbSleepAsk.Location = New-Object System.Drawing.Point(18, 28); $cbSleepAsk.AutoSize = $true
  $mbCfg = $null
  try { $mbCfg = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch {}
  $sleepAskVal = $true
  if ($mbCfg -and ($mbCfg.PSObject.Properties.Name -contains 'NetworkSleepAsk') -and $null -ne $mbCfg.NetworkSleepAsk) { $sleepAskVal = [bool]$mbCfg.NetworkSleepAsk }
  $cbSleepAsk.Checked = $sleepAskVal
  $cbWakeAsk = New-Object System.Windows.Forms.CheckBox
  $cbWakeAsk.Text = '唤醒后询问：是否允许启动 MAA 任务（点击 Link Start）'
  $cbWakeAsk.Location = New-Object System.Drawing.Point(18, 52); $cbWakeAsk.AutoSize = $true
  $wakeAskVal = $true
  if ($mbCfg -and ($mbCfg.PSObject.Properties.Name -contains 'NetworkWakeAsk') -and $null -ne $mbCfg.NetworkWakeAsk) { $wakeAskVal = [bool]$mbCfg.NetworkWakeAsk }
  $cbWakeAsk.Checked = $wakeAskVal
  $grpAsk.Controls.AddRange(@($cbSleepAsk, $cbWakeAsk))

  $status = New-Object System.Windows.Forms.Label
  $status.Location = New-Object System.Drawing.Point(16, 398); $status.Size = New-Object System.Drawing.Size(616, 22)
  $status.Text = '当前：' + (Get-NetworkStatusText -ConfigFile $ConfigFile)

  function Save-NetworkFromForm {
    $mode = 'home'
    if ($rbCampus.Checked) { $mode = 'campus' }
    $st = $tbStart.Text.Trim(); $en = $tbEnd.Text.Trim()
    if ($st -notmatch '^([01]?\d|2[0-3]):[0-5]\d$') { throw '断网开始时间格式应为 HH:mm，例如 23:30' }
    if ($en -notmatch '^([01]?\d|2[0-3]):[0-5]\d$') { throw '断网结束时间格式应为 HH:mm，例如 06:30' }
    $days = @()
    for ($i = 0; $i -lt 7; $i++) { if ($dayBoxes[$i].Checked) { $days += $i } }
    if ($mode -eq 'campus' -and $days.Count -eq 0) { throw '校园网至少勾选一天（断网开始的晚上）' }
    if ($st -eq $en) { throw '断网开始与结束时间不能相同' }
    $mc = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($kv in @(@('NetworkMode', $mode), @('NetworkCutStart', $st), @('NetworkCutEnd', $en), @('NetworkCutDays', $days), @('NetworkSleepAsk', [bool]$cbSleepAsk.Checked), @('NetworkWakeAsk', [bool]$cbWakeAsk.Checked))) {
      if ($mc.PSObject.Properties.Name -contains $kv[0]) { $mc.($kv[0]) = $kv[1] }
      else { $mc | Add-Member -NotePropertyName $kv[0] -NotePropertyValue $kv[1] }
    }
    [System.IO.File]::WriteAllText($ConfigFile, ($mc | ConvertTo-Json -Depth 12), (New-Object System.Text.UTF8Encoding($true)))
  }

  $bar = New-Object System.Windows.Forms.FlowLayoutPanel
  $bar.Location = New-Object System.Drawing.Point(14, 426); $bar.AutoSize = $true
  $btnSave = New-Object System.Windows.Forms.Button
  $btnSave.Text = '保存'; $btnSave.Width = 80; $btnSave.Height = 30
  $btnSave.Add_Click({
    try { Save-NetworkFromForm; $status.Text = '当前：' + (Get-NetworkStatusText -ConfigFile $ConfigFile); [void][System.Windows.Forms.MessageBox]::Show('已保存。下一次检查起生效（无需重启服务）。', '网络环境') }
    catch { [void][System.Windows.Forms.MessageBox]::Show($_.Exception.Message, '网络环境') }
  })
  $btnSaveRestart = New-Object System.Windows.Forms.Button
  $btnSaveRestart.Text = '保存并重启服务'; $btnSaveRestart.Width = 126; $btnSaveRestart.Height = 30
  $btnSaveRestart.Add_Click({
    try { Save-NetworkFromForm } catch { [void][System.Windows.Forms.MessageBox]::Show($_.Exception.Message, '网络环境'); return }
    $cmd = "[Console]::OutputEncoding=[System.Text.Encoding]::UTF8; & '" + $Cli + "' stop; Start-Sleep -Seconds 2; & '" + $Cli + "' start"
    try { Start-Process -FilePath $PSExe -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-Command',$cmd) -WindowStyle Hidden | Out-Null } catch {}
    $status.Text = '已保存，已请求重启监控服务（约10秒生效）。'
    [void][System.Windows.Forms.MessageBox]::Show('已保存并请求重启服务（约10秒生效）。', '网络环境')
  })
  $btnClose = New-Object System.Windows.Forms.Button
  $btnClose.Text = '关闭'; $btnClose.Width = 70; $btnClose.Height = 30
  $btnClose.Add_Click({ $d.Close() })
  $bar.Controls.AddRange(@($btnSave, $btnSaveRestart, $btnClose))

  $d.Controls.AddRange(@($lblMode, $rbHome, $rbCampus, $grp, $hint, $grpAsk, $status, $bar))
  [void]$d.ShowDialog()
}

function Show-SettingsDialog {
  param([bool]$Wizard = $false)
  $c = Get-MonitorConfig -ConfigFile $ConfigFile
  $d = New-Object System.Windows.Forms.Form
  if ($Wizard) { $d.Text = '首次运行向导 — 设置' } else { $d.Text = '设置' }
  $d.Size = New-Object System.Drawing.Size(780, 720)
  $d.StartPosition = 'CenterParent'
  $d.FormBorderStyle = 'FixedDialog'
  $d.MaximizeBox = $false
  $d.MinimizeBox = $false
  $d.Font = $form.Font

  $boxes = @{}
  $y = 14
  $rows = @(
    @{ Label = 'MAA 程序路径 (MAA.exe)'; Key = 'MaaExe'; Width = 520 },
    @{ Label = 'gui.log 路径'; Key = 'GuiLog'; Width = 520 },
    @{ Label = 'asst.log 路径'; Key = 'AsstLog'; Width = 520 },
    @{ Label = 'adb.exe 路径'; Key = 'AdbPath'; Width = 520 },
    @{ Label = 'adb 设备地址'; Key = 'AdbAddress'; Width = 200 },
    @{ Label = 'MuMuManager（仅MuMu，可空）'; Key = 'MuMuManager'; Width = 520 },
    @{ Label = '模拟器窗口标题关键字'; Key = 'GameWindowMatch'; Width = 320 },
    @{ Label = '游戏包名（重启游戏用）'; Key = 'GamePackage'; Width = 380 }
  )
  foreach ($r in $rows) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $r.Label; $l.Location = New-Object System.Drawing.Point(14, $y); $l.Size = New-Object System.Drawing.Size(190, 22)
    $t = New-Object System.Windows.Forms.TextBox
    $t.Location = New-Object System.Drawing.Point(210, $y); $t.Size = New-Object System.Drawing.Size($r.Width, 22)
    $t.Text = [string]$c.($r.Key)
    $d.Controls.AddRange(@($l, $t))
    $boxes[$r.Key] = $t
    $y += 32
  }

  # ---- MuMu 模拟器设备选择 ----
  $script:dlgDevList = @()
  $devLabel = New-Object System.Windows.Forms.Label
  $devLabel.Text = 'MuMu 模拟器设备（默认启动）'
  $devLabel.Location = New-Object System.Drawing.Point(14, $y); $devLabel.Size = New-Object System.Drawing.Size(190, 22)
  $devCombo = New-Object System.Windows.Forms.ComboBox
  $devCombo.Location = New-Object System.Drawing.Point(210, $y); $devCombo.Size = New-Object System.Drawing.Size(320, 22)
  $devCombo.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
  $btnDevRefresh = New-Object System.Windows.Forms.Button
  $btnDevRefresh.Text = '刷新设备'; $btnDevRefresh.Location = New-Object System.Drawing.Point(540, $y - 2); $btnDevRefresh.Size = New-Object System.Drawing.Size(90, 26)
  $refreshDevices = {
    try {
      $devCombo.Items.Clear()
      [void]$devCombo.Items.Add('自动选择（只有一个设备时自动使用）')
      $script:dlgDevList = @()
      $probe = Get-MonitorConfig -ConfigFile $ConfigFile
      $mp = $boxes['MuMuManager'].Text.Trim()
      if ($mp) { $probe.MuMuManager = $mp }
      $script:GameHelperDir = $PSScriptRoot
      . (Join-Path $PSScriptRoot 'MAA游戏助手.ps1')
      $script:dlgDevList = @(Get-MumuDevices -Cfg $probe)
      foreach ($dd in $script:dlgDevList) { [void]$devCombo.Items.Add(('[' + $dd.Index + '] ' + $dd.Name + $(if ($dd.Running) { '（运行中）' } else { '' }))) }
      $want = [string]$c.MuMuDeviceIndex
      $sel = 0
      if ($want -ne '') { for ($ii = 0; $ii -lt $script:dlgDevList.Count; $ii++) { if ([string]$script:dlgDevList[$ii].Index -eq $want) { $sel = $ii + 1; break } } }
      $devCombo.SelectedIndex = $sel
    } catch { try { $devCombo.SelectedIndex = 0 } catch {} }
  }
  $btnDevRefresh.Add_Click($refreshDevices)
  $d.Controls.AddRange(@($devLabel, $devCombo, $btnDevRefresh))
  $y += 32
  & $refreshDevices

  $pairs = @(
    @('MaintenanceStart', 'MaintenanceEnd', '维护窗口 开始 / 结束 (HH:mm)'),
    @('IdleAutoRecoverSeconds', 'MissingMaaSeconds', '空闲接管(秒) / MAA缺失(秒)'),
    @('MaaHungSeconds', 'StallAsstMinutes', 'MAA无响应(秒) / 日志停滞(分钟)'),
    @('MonitorStallMinutes', 'CheckIntervalSeconds', '停滞报告(分钟) / 检查间隔(秒)'),
    @('RetentionDays', 'MaxLogMB', '旧文件保留(天) / 日志上限(MB)')
  )
  foreach ($p in $pairs) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $p[2]; $l.Location = New-Object System.Drawing.Point(14, $y); $l.Size = New-Object System.Drawing.Size(190, 22)
    $t1 = New-Object System.Windows.Forms.TextBox
    $t1.Location = New-Object System.Drawing.Point(210, $y); $t1.Size = New-Object System.Drawing.Size(110, 22)
    $t1.Text = [string]$c.($p[0])
    $t2 = New-Object System.Windows.Forms.TextBox
    $t2.Location = New-Object System.Drawing.Point(340, $y); $t2.Size = New-Object System.Drawing.Size(110, 22)
    $t2.Text = [string]$c.($p[1])
    $d.Controls.AddRange(@($l, $t1, $t2))
    $boxes[$p[0]] = $t1
    $boxes[$p[1]] = $t2
    $y += 32
  }

  $cbGame = New-Object System.Windows.Forms.CheckBox
  $cbGame.Text = '自动接管时允许重启游戏（杀进程后重新打开并点 START）'; $cbGame.Location = New-Object System.Drawing.Point(14, $y); $cbGame.AutoSize = $true
  $cbGame.Checked = $true
  if ($c.PSObject.Properties.Name -contains 'AutoRestartGame' -and $null -ne $c.AutoRestartGame) { $cbGame.Checked = [bool]$c.AutoRestartGame }
  $y += 28
  $cbMaa = New-Object System.Windows.Forms.CheckBox
  $cbMaa.Text = '自动接管时允许重启 MAA'; $cbMaa.Location = New-Object System.Drawing.Point(14, $y); $cbMaa.AutoSize = $true
  $cbMaa.Checked = $true
  if ($c.PSObject.Properties.Name -contains 'AutoRestartMaa' -and $null -ne $c.AutoRestartMaa) { $cbMaa.Checked = [bool]$c.AutoRestartMaa }
  $y += 28
  $cbAuto = New-Object System.Windows.Forms.CheckBox
  $cbAuto.Text = '随 Windows 登录自动启动监控服务（在启动文件夹创建快捷方式，可在设置中关闭）'; $cbAuto.Location = New-Object System.Drawing.Point(14, $y); $cbAuto.AutoSize = $true
  $cbAuto.Checked = [bool](Test-MonitorAutoStart)
  $y += 30
  $d.Controls.AddRange(@($cbGame, $cbMaa, $cbAuto))

  $hint = New-Object System.Windows.Forms.Label
  $hint.Location = New-Object System.Drawing.Point(14, $y); $hint.Size = New-Object System.Drawing.Size(740, 40)
  if ($Wizard) {
    $hint.Text = '首次运行：请确认路径（可点「自动检测路径」，支持 MuMu / 雷电 / 蓝叠 / 夜神 / MEmu 等常见模拟器；非 MuMu 时 MuMuManager 可留空），然后保存。授权码等邮箱设置在「邮箱设置」里配置。所有配置都保存在本目录 maa-monitor-config.json。'
  } else {
    $hint.Text = '修改后点「保存」即可生效（部分阈值需重启服务）。邮箱授权码在「邮箱设置」里，已用 Windows DPAPI 加密保存。'
  }
  $d.Controls.Add($hint)
  $y += 46

  $status = New-Object System.Windows.Forms.Label
  $status.Location = New-Object System.Drawing.Point(14, $y + 36); $status.Size = New-Object System.Drawing.Size(740, 22)
  $d.Controls.Add($status)

  $numLabels = @{
    IdleAutoRecoverSeconds = '空闲自动接管(秒)'; MissingMaaSeconds = 'MAA缺失判定(秒)'; MaaHungSeconds = 'MAA无响应(秒)'
    StallAsstMinutes = '运行日志停滞(分钟)'; MonitorStallMinutes = '停滞报告(分钟)'; CheckIntervalSeconds = '检查间隔(秒)'
    RetentionDays = '旧文件保留(天)'; MaxLogMB = '日志上限(MB)'
  }
  function Collect-ToCfg {
    $n = Get-MonitorConfig -ConfigFile $ConfigFile
    foreach ($k in $boxes.Keys) {
      $v = $boxes[$k].Text.Trim()
      if ($numLabels.ContainsKey($k)) {
        $num = 0
        if (-not [int]::TryParse($v, [ref]$num) -or $num -lt 0) { throw ($numLabels[$k] + ' 必须是非负整数') }
        $n.$k = $num
      } else {
        $n.$k = $v
      }
    }
    if ($n.MaintenanceStart -notmatch '^([01]?\d|2[0-3]):[0-5]\d$') { throw '维护开始时间应为 HH:mm' }
    if ($n.MaintenanceEnd -notmatch '^([01]?\d|2[0-3]):[0-5]\d$') { throw '维护结束时间应为 HH:mm' }
    if (-not $n.MaaExe -or -not (Test-Path -LiteralPath $n.MaaExe)) { throw ('找不到 MAA 程序: ' + $n.MaaExe) }
    if (-not $n.AdbPath -or -not (Test-Path -LiteralPath $n.AdbPath)) { throw ('找不到 adb.exe: ' + $n.AdbPath) }
    $n.AutoRestartGame = [bool]$cbGame.Checked
    $n.AutoRestartMaa = [bool]$cbMaa.Checked
    $n.AutoStartService = [bool]$cbAuto.Checked
    $di = ''; $dn = ''
    try {
      $sIdx = $devCombo.SelectedIndex
      if ($sIdx -gt 0 -and ($sIdx - 1) -lt $script:dlgDevList.Count) {
        $di = [string]$script:dlgDevList[$sIdx - 1].Index
        $dn = [string]$script:dlgDevList[$sIdx - 1].Name
      }
    } catch {}
    if ($n.PSObject.Properties.Name -contains 'MuMuDeviceIndex') { $n.MuMuDeviceIndex = $di } else { $n | Add-Member -NotePropertyName 'MuMuDeviceIndex' -NotePropertyValue $di -Force }
    if ($n.PSObject.Properties.Name -contains 'MuMuDeviceName') { $n.MuMuDeviceName = $dn } else { $n | Add-Member -NotePropertyName 'MuMuDeviceName' -NotePropertyValue $dn -Force }
    $n.WizardCompleted = $true
    Save-MonitorConfig -Config $n -ConfigFile $ConfigFile | Out-Null
    try { [void](Set-MonitorAutoStart ([bool]$cbAuto.Checked)) } catch { throw ('开机自启快捷方式设置失败: ' + $_.Exception.Message) }
    $script:cfg = $n
  }

  $btnDetect = New-Object System.Windows.Forms.Button
  $btnDetect.Text = '自动检测路径'; $btnDetect.Location = New-Object System.Drawing.Point(14, $y); $btnDetect.Size = New-Object System.Drawing.Size(116, 30)
  $btnDetect.Add_Click({
    try {
      $det = Get-DetectedPaths -ExistingMaaExe ([string]$boxes['MaaExe'].Text)
      foreach ($k in @('MaaExe', 'GuiLog', 'AsstLog', 'AdbPath', 'GameWindowMatch', 'GamePackage')) {
        if ($det.$k) { $boxes[$k].Text = [string]$det.$k }
      }
      if ($boxes.ContainsKey('MuMuManager')) { $boxes['MuMuManager'].Text = [string]$det.MuMuManager }
      if ($det.AdbAddress) { $boxes['AdbAddress'].Text = [string]$det.AdbAddress }
      try { & $refreshDevices } catch {}
      $required = [ordered]@{ MaaExe = 'MAA 程序路径'; GuiLog = 'gui.log 路径'; AsstLog = 'asst.log 路径'; AdbPath = 'adb.exe 路径' }
      $missing = @()
      foreach ($rk in $required.Keys) {
        if (-not ([string]$boxes[$rk].Text).Trim()) { $missing += [string]$required[$rk] }
      }
      if ($missing.Count -gt 0) {
        $status.Text = '自动检测未找到：' + ($missing -join '、') + '。请手动填写后保存。'
      } else {
        $status.Text = '已自动检测，请核对后保存。'
      }
    } catch { $status.Text = '自动检测失败: ' + $_.Exception.Message }
  })
  $btnSave = New-Object System.Windows.Forms.Button
  $btnSave.Text = '保存'; $btnSave.Location = New-Object System.Drawing.Point(140, $y); $btnSave.Size = New-Object System.Drawing.Size(80, 30)
  $btnSave.Add_Click({
    try { Collect-ToCfg; $status.Text = '已保存。邮箱等其它设置可在对应按钮里修改。'; if ($Wizard) { $d.Close() } }
    catch { [void][System.Windows.Forms.MessageBox]::Show($_.Exception.Message, '设置') }
  })
  $btnSaveRestart = New-Object System.Windows.Forms.Button
  $btnSaveRestart.Text = '保存并重启服务'; $btnSaveRestart.Location = New-Object System.Drawing.Point(230, $y); $btnSaveRestart.Size = New-Object System.Drawing.Size(126, 30)
  $btnSaveRestart.Add_Click({
    try { Collect-ToCfg } catch { [void][System.Windows.Forms.MessageBox]::Show($_.Exception.Message, '设置'); return }
    $cmd = "[Console]::OutputEncoding=[System.Text.Encoding]::UTF8; & '" + $Cli + "' stop; Start-Sleep -Seconds 2; & '" + $Cli + "' start"
    try { Start-Process -FilePath $PSExe -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-Command',$cmd) -WindowStyle Hidden | Out-Null } catch {}
    $status.Text = '已保存，已请求重启监控服务（约10秒生效）。'
  })
  $btnClose = New-Object System.Windows.Forms.Button
  $btnClose.Text = '关闭'; $btnClose.Location = New-Object System.Drawing.Point(366, $y); $btnClose.Size = New-Object System.Drawing.Size(70, 30)
  $btnClose.Add_Click({ $d.Close() })
  $d.Controls.AddRange(@($btnDetect, $btnSave, $btnSaveRestart, $btnClose))
  [void]$d.ShowDialog()
}

$script:btnSvc = New-Btn '启动服务' 100 {
  $alive = $false
  $lock = Join-Path $StateDir 'service.lock'
  if (Test-Path -LiteralPath $lock) {
    $sid = 0
    try { $sid = [int]((Get-Content -LiteralPath $lock -Raw).Trim() -split '\s+')[0] } catch {}
    if ($sid -gt 0 -and (Get-Process -Id $sid -ErrorAction SilentlyContinue)) { $alive = $true }
  }
  if ($alive) { Run-CliAsync 'stop' '停止服务' } else { Run-CliAsync 'start' '启动服务' }
}
$flow.Controls.Add($script:btnSvc)
$script:btnPause = New-Btn '暂停自动接管' 120 {
  if (Test-Path -LiteralPath (Join-Path $StateDir 'paused.flag')) { Run-CliAsync 'resume' '恢复自动接管' }
  else { Run-CliAsync 'pause' '暂停自动接管' }
}
$flow.Controls.Add($script:btnPause)
$flow.Controls.Add((New-Btn '立即诊断' 92 { Run-CliAsync 'check' '诊断' }))
$flow.Controls.Add((New-Btn '查询肉鸽等级' 112 { Run-CliAsync 'roguelike-level' '查询肉鸽等级' }))
$flow.Controls.Add((New-Btn '手动接管' 92 { Run-CliAsync 'recover manual' '手动接管' }))
$flow.Controls.Add((New-Btn '一键启动(模拟器+MAA)' 170 { Run-CliAsync 'start-all' '一键启动' }))
$flow.Controls.Add((New-Btn '最近事件' 92 { Run-CliAsync 'events 20' '最近事件' }))
$flow.Controls.Add((New-Btn '打开日志目录' 112 { try { Start-Process explorer.exe (Join-Path $StateDir 'logs') } catch {} }))
$flow.Controls.Add((New-Btn '打开监控目录' 112 { try { Start-Process explorer.exe $StateDir } catch {} }))
$flow.Controls.Add((New-Btn '邮箱设置' 92 { Show-MailSettings }))
$flow.Controls.Add((New-Btn 'QQ邮箱教程' 104 { Show-SmtpGuide }))
$flow.Controls.Add((New-Btn '网络环境' 92 { Show-NetworkSettings }))
$flow.Controls.Add((New-Btn '设置' 70 { Show-SettingsDialog -Wizard $false }))

function Update-View {
  try { $statusBox.Text = Get-LiveStatusText } catch { $statusBox.Text = '状态读取失败: ' + $_.Exception.Message }
  try {
    if ($script:btnSvc) {
      $alive = $false
      $lock = Join-Path $StateDir 'service.lock'
      if (Test-Path -LiteralPath $lock) {
        $sid = 0
        try { $sid = [int]((Get-Content -LiteralPath $lock -Raw).Trim() -split '\s+')[0] } catch {}
        if ($sid -gt 0 -and (Get-Process -Id $sid -ErrorAction SilentlyContinue)) { $alive = $true }
      }
      if ($alive) { $script:btnSvc.Text = '停止服务' } else { $script:btnSvc.Text = '启动服务' }
    }
    if ($script:btnPause) {
      if (Test-Path -LiteralPath (Join-Path $StateDir 'paused.flag')) { $script:btnPause.Text = '恢复自动接管' }
      else { $script:btnPause.Text = '暂停自动接管' }
    }
    Update-Tray
  } catch {}
}

function Show-Panel {
  try {
    $form.Show()
    if ($form.WindowState -eq [System.Windows.Forms.FormWindowState]::Minimized) { $form.WindowState = [System.Windows.Forms.FormWindowState]::Normal }
    $form.Activate()
    $form.BringToFront()
  } catch {}
}

$script:notify = $null
$script:trayPauseItem = $null
try {
  $iconPath = Join-Path $PSScriptRoot 'maa-monitor.ico'
  $iconObj = $null
  if (Test-Path -LiteralPath $iconPath) { $iconObj = New-Object System.Drawing.Icon($iconPath) }
  if (-not $iconObj) { $iconObj = [System.Drawing.SystemIcons]::Application }
  $script:notify = New-Object System.Windows.Forms.NotifyIcon
  $script:notify.Icon = $iconObj
  $script:notify.Text = 'MAA 监控'
  $script:notify.Visible = $true
  $menu = New-Object System.Windows.Forms.ContextMenuStrip
  $miShow = New-Object System.Windows.Forms.ToolStripMenuItem
  $miShow.Text = '显示监控面板'
  $miShow.Add_Click({ Show-Panel })
  [void]$menu.Items.Add($miShow)
  $miStartAll = New-Object System.Windows.Forms.ToolStripMenuItem
  $miStartAll.Text = '一键启动（模拟器 + MAA）'
  $miStartAll.Add_Click({ try { Run-CliAsync 'start-all' '一键启动' } catch {} })
  [void]$menu.Items.Add($miStartAll)
  $script:trayPauseItem = New-Object System.Windows.Forms.ToolStripMenuItem
  $script:trayPauseItem.Text = '暂停自动接管'
  $script:trayPauseItem.Add_Click({
    # 必须走中心命令：pause 不只写 paused.flag，还会取消并等待正在运行的恢复 worker/Sleep。
    try {
      if (Test-Path -LiteralPath (Join-Path $StateDir 'paused.flag')) { Run-CliAsync 'resume' '恢复自动接管' }
      else { Run-CliAsync 'pause' '暂停自动接管' }
    } catch {}
  })
  [void]$menu.Items.Add($script:trayPauseItem)
  $miStop = New-Object System.Windows.Forms.ToolStripMenuItem
  $miStop.Text = '停止监控服务'
  $miStop.Add_Click({ try { Run-CliAsync 'stop' '停止服务' } catch {} })
  [void]$menu.Items.Add($miStop)
  [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
  $miExit = New-Object System.Windows.Forms.ToolStripMenuItem
  $miExit.Text = '退出程序（停止接管与服务）'
  $miExit.Add_Click({ try { $form.Close() } catch {} })
  [void]$menu.Items.Add($miExit)
  $script:notify.ContextMenuStrip = $menu
  $script:notify.Add_DoubleClick({ Show-Panel })
} catch {}

function Update-Tray {
  if (-not $script:notify) { return }
  try {
    $alive = $false
    $lock = Join-Path $StateDir 'service.lock'
    if (Test-Path -LiteralPath $lock) {
      $sid = 0
      try { $sid = [int]((Get-Content -LiteralPath $lock -Raw).Trim() -split '\s+')[0] } catch {}
      if ($sid -gt 0 -and (Get-Process -Id $sid -ErrorAction SilentlyContinue)) { $alive = $true }
    }
    $paused = Test-Path -LiteralPath (Join-Path $StateDir 'paused.flag')
    $svcText = '已停止'
    if ($alive) { $svcText = '运行中' }
    $takeText = '启用'
    if ($paused) { $takeText = '已暂停' }
    $tip = 'MAA监控 服务' + $svcText + ' 接管' + $takeText
    if ($tip.Length -gt 63) { $tip = $tip.Substring(0, 63) }
    $script:notify.Text = $tip
    if ($script:trayPauseItem) {
      if ($paused) { $script:trayPauseItem.Text = '恢复自动接管' } else { $script:trayPauseItem.Text = '暂停自动接管' }
    }
  } catch {}
}

function Stop-MonitorOnExit {
  try {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $PSExe
    $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $Cli + '" stop'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    if ($p) { [void]$p.WaitForExit(60000) }
  } catch {}
}
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 2000
$timer.Add_Tick({
  Update-View
  if ($script:actionProc) {
    try {
      if ($script:actionProc.HasExited) {
        $o = ''; $e = ''
        try { $o = $script:actionProc.StandardOutput.ReadToEnd() } catch {}
        try { $e = $script:actionProc.StandardError.ReadToEnd() } catch {}
        $code = $script:actionProc.ExitCode
        if ($o -and $o.Trim()) { Append-Log ($o.TrimEnd()) }
        if ($e -and $e.Trim()) { Append-Log ('[STDERR] ' + $e.TrimEnd()) }
        Append-Log ('--- ' + $script:actionLabel + ' 完成 (exit=' + $code + ') ---')
        $script:actionProc = $null
      }
    } catch {}
  }
})
$timer.Start()

$form.Add_Resize({
  try {
    if ($form.WindowState -eq [System.Windows.Forms.FormWindowState]::Minimized) {
      $form.Hide()
      $form.WindowState = [System.Windows.Forms.FormWindowState]::Normal
    }
  } catch {}
})
$form.Add_FormClosing({
  param($sender, $e)
  try { Stop-MonitorOnExit } catch {}
})
$form.Add_Shown({
  Update-View
  if (-not $cfg.WizardCompleted) { Show-SettingsDialog -Wizard $true }
})
$form.Add_FormClosed({
  try { $timer.Stop(); $timer.Dispose() } catch {}
  if ($script:actionProc) { try { if (-not $script:actionProc.HasExited) { $script:actionProc.Kill() } } catch {} }
  try { if ($script:notify) { $script:notify.Visible = $false; $script:notify.Dispose(); $script:notify = $null } } catch {}
})

[void]$form.ShowDialog()
