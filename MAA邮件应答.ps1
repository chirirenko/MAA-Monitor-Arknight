param(
  [string]$StateFile = '',
  [int]$PollSeconds = 30,
  [switch]$SelfTest,
  [string]$SelfTestCommand = '状态',
  [string]$ConfigFile = ''
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'MAA监控配置.ps1')
$ConfigFile = Get-MonitorConfigPath -ConfigFile $ConfigFile
$cfg = Get-MonitorConfig -ConfigFile $ConfigFile
$mailCfgPath = Get-MonitorMailConfigPath -Config $cfg
$mailReadiness = Get-MailConfigReadiness -ConfigFile $mailCfgPath
if (-not $mailReadiness.Available) {
  Write-Output ('mail responder disabled: ' + $mailReadiness.Message + ' [' + $mailReadiness.Reason + ']')
  exit 20
}
. (Join-Path $PSScriptRoot 'maa-network-schedule.ps1')
. (Join-Path $PSScriptRoot 'MAA游戏助手.ps1')
$Workspace = [string]$cfg.Workspace
$StateDir = [string]$cfg.StateDir
if (-not $StateFile) { $StateFile = Join-Path $Workspace 'inbox_watch_state.json' }
$OwnerAddr = ''
if ($cfg.PSObject.Properties.Name -contains 'OwnerEmail' -and $cfg.OwnerEmail) { $OwnerAddr = [string]$cfg.OwnerEmail }
$mailCfg = Get-MailConfig -ConfigFile $mailCfgPath
$user = [string]$mailCfg.User
$pass = [string]$mailCfg.Password
$selfAddr = [string]$mailCfg.From
if (-not $selfAddr) { $selfAddr = $user }
if (-not $OwnerAddr) { $OwnerAddr = [string]$mailCfg.To }
$imapServer = 'imap.qq.com'
if ($mailCfg.PSObject.Properties.Name -contains 'ImapServer' -and $mailCfg.ImapServer) { $imapServer = [string]$mailCfg.ImapServer }
$imapPort = 993
if ($mailCfg.PSObject.Properties.Name -contains 'ImapPort' -and $mailCfg.ImapPort) { $imapPort = [int]$mailCfg.ImapPort }
$PauseFlag = Join-Path $StateDir 'paused.flag'
$MaxLevelFlag = Join-Path $StateDir 'max-level.flag'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Log([string]$m) { Write-Output ((Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' ' + $m) }

function Decode-MimeWord([string]$s) {
  if ($null -eq $s) { return '' }
  return [regex]::Replace($s, '=\?([^?]+)\?([bBqQ])\?([^?]*)\?=', {
    param($m)
    $charset = $m.Groups[1].Value; $enc = $m.Groups[2].Value.ToUpper(); $data = $m.Groups[3].Value
    try {
      if ($enc -eq 'B') { $bytes = [Convert]::FromBase64String($data) }
      else { $bytes = [Text.Encoding]::GetEncoding('ISO-8859-1').GetBytes(($data -replace '_', ' ')) }
      if ($charset -match '(?i)^utf-?8$') { $e2 = [Text.Encoding]::UTF8 }
      elseif ($charset -match '(?i)^(gb2312|gbk|gb18030|x-gbk)$') { $e2 = [Text.Encoding]::GetEncoding('GB18030') }
      else { $e2 = [Text.Encoding]::GetEncoding($charset) }
      return $e2.GetString($bytes)
    } catch { return $m.Value }
  })
}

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

function Convert-BytesToText([byte[]]$bytes, [string]$charset) {
  $cs = [string]$charset
  if ($cs -match '(?i)^(gb2312|gbk|gb18030|x-gbk)$') { return [Text.Encoding]::GetEncoding('GB18030').GetString($bytes) }
  if (-not $cs -or $cs -match '(?i)^utf-?8$') { return [Text.Encoding]::UTF8.GetString($bytes) }
  try { return [Text.Encoding]::GetEncoding($cs).GetString($bytes) } catch { return [Text.Encoding]::UTF8.GetString($bytes) }
}

function Decode-TransferContent([string]$raw, [string]$cte, [string]$charset) {
  if ($cte -match '(?i)base64') {
    $clean = ($raw -replace '\s', '')
    try { return (Convert-BytesToText ([Convert]::FromBase64String($clean)) $charset) } catch { return $raw }
  }
  if ($cte -match '(?i)quoted-printable') {
    $t = $raw -replace '=\r?\n', ''
    $ms = New-Object System.Collections.Generic.List[byte]
    for ($i = 0; $i -lt $t.Length; $i++) {
      $c = $t[$i]
      if ($c -eq '=' -and ($i + 2) -lt $t.Length) {
        $hex = $t.Substring($i + 1, 2)
        try { [void]$ms.Add([Convert]::ToByte($hex, 16)); $i += 2; continue } catch {}
      }
      [void]$ms.Add([byte][char]$c)
    }
    return (Convert-BytesToText $ms.ToArray() $charset)
  }
  return $raw
}

function Get-HeaderVal([string]$head, [string]$name) {
  $m = [regex]::Match($head, '(?im)^' + [regex]::Escape($name) + ':\s*(.+?)\s*$')
  if ($m.Success) { return $m.Groups[1].Value }
  return ''
}

function Get-PartText([string]$part) {
  $norm = $part -replace '^\r?\n', ''
  $idx = $norm.IndexOf("`r`n`r`n")
  $sepLen = 4
  if ($idx -lt 0) { $idx = $norm.IndexOf("`n`n"); $sepLen = 2 }
  if ($idx -lt 0) { return '' }
  $ph = $norm.Substring(0, $idx)
  $pb = $norm.Substring($idx + $sepLen)
  $ct = (Get-HeaderVal $ph 'Content-Type')
  $cte = (Get-HeaderVal $ph 'Content-Transfer-Encoding')
  $cs = ''
  $m = [regex]::Match($ct, '(?i)charset="?([^";\s]+)')
  if ($m.Success) { $cs = $m.Groups[1].Value }
  if ($ct -and $ct -notmatch '(?i)^text/') { return '' }
  return (Decode-TransferContent $pb $cte $cs)
}

function Get-BodyText([string]$full) {
  $m = [regex]::Match($full, '(?s)^(.*?)\r?\n\r?\n(.*)$')
  if (-not $m.Success) { return '' }
  $head = $m.Groups[1].Value
  $body = $m.Groups[2].Value
  $ct = Get-HeaderVal $head 'Content-Type'
  $boundary = ''
  $bm = [regex]::Match($ct, '(?i)boundary="?([^";]+)"?')
  if ($bm.Success) { $boundary = $bm.Groups[1].Value.Trim() }
  if ($ct -match '(?i)multipart/' -and $boundary) {
    $chunks = $body -split ('--' + [regex]::Escape($boundary))
    $plain = ''
    $html = ''
    foreach ($ch in $chunks) {
      if (-not $ch -or $ch -match '^--') { continue }
      $pt = Get-PartText $ch
      if (-not $pt) { continue }
      $pct = ''
      $pm = [regex]::Match((($ch -replace '^\r?\n', '')), '(?i)Content-Type:\s*([^;\r\n]+)')
      if ($pm.Success) { $pct = $pm.Groups[1].Value.ToLower() }
      if ($pct -match 'text/html') { if (-not $html) { $html = $pt } }
      else { if (-not $plain) { $plain = $pt } }
    }
    if ($plain) { return $plain }
    if ($html) { return ($html -replace '<[^>]+>', ' ') }
    return ''
  }
  $cte = Get-HeaderVal $head 'Content-Transfer-Encoding'
  $cs = ''
  $cm = [regex]::Match($ct, '(?i)charset="?([^";\s]+)')
  if ($cm.Success) { $cs = $cm.Groups[1].Value }
  return (Decode-TransferContent $body $cte $cs)
}

function Get-FreshText([string]$body) {
  $lines = @()
  foreach ($ln in ($body -split "`r?`n")) {
    if ($ln -match '^\s*>') { break }
    if ($ln -match '^-{2,}\s*(原始邮件|Original|Forwarded)') { break }
    if ($ln -match '^\s*(发件人|From|在 .*写[道到]|On .*wrote):?') { break }
    $lines += $ln
  }
  return ($lines -join "`n")
}

function Connect-Imap {
  $tcp = New-Object Net.Sockets.TcpClient
  $tcp.ReceiveTimeout = 30000; $tcp.SendTimeout = 30000
  $tcp.Connect($imapServer, $imapPort)
  $cb = [System.Net.Security.RemoteCertificateValidationCallback]{ param($s, $cert, $chain, $errs) return $true }
  $ssl = New-Object System.Net.Security.SslStream($tcp.GetStream(), $false, $cb)
  $ssl.AuthenticateAsClient($imapServer)
  $reader = New-Object IO.StreamReader($ssl, [Text.Encoding]::UTF8)
  $writer = New-Object IO.StreamWriter($ssl); $writer.NewLine = "`r`n"
  $null = $reader.ReadLine()
  $st = @{ Tcp = $tcp; Ssl = $ssl; Reader = $reader; Writer = $writer; Tag = 0 }
  return $st
}
function Read-Until($st, [string]$tag) {
  $lines = @()
  while ($true) {
    $line = $st.Reader.ReadLine()
    if ($null -eq $line) { throw 'IMAP connection closed' }
    $lines += $line
    if ($line.StartsWith($tag + ' ')) { break }
    if ($line -match '\{(\d+)\}\s*$') {
      $n = [int]$Matches[1]
      $buf = New-Object char[] $n
      $read = 0
      while ($read -lt $n) { $r = $st.Reader.Read($buf, $read, $n - $read); if ($r -le 0) { throw 'IMAP literal read failed' }; $read += $r }
      $lines += ('[LITERAL ' + $n + '] ' + (New-Object string($buf, 0, $read)))
      $null = $st.Reader.ReadLine()
    }
  }
  return $lines
}
function Cmd($st, [string]$cmd) {
  $st.Tag++
  $tag = 'w' + $st.Tag
  $st.Writer.WriteLine("$tag $cmd"); $st.Writer.Flush()
  return Read-Until $st $tag
}
function Open-Inbox {
  $st = Connect-Imap
  $r = Cmd $st ('LOGIN "' + $user + '" "' + $pass + '"')
  if (-not (($r -join ' ') -match 'w\d+ OK')) { throw ('IMAP login failed: ' + ($r -join ' ')) }
  $null = Cmd $st 'SELECT INBOX'
  return $st
}
function Get-AllUids($st) {
  $r = Cmd $st 'UID SEARCH ALL'
  $line = $r | Where-Object { $_ -match '^\* SEARCH' } | Select-Object -First 1
  if (-not $line) { return @() }
  $rest = $line -replace '^\* SEARCH\s*', ''
  if ([string]::IsNullOrWhiteSpace($rest)) { return @() }
  return @($rest.Trim() -split '\s+' | Where-Object { $_ })
}

function Fetch-Headers($st, [long]$u) {
  $h = Cmd $st ("UID FETCH $u (BODY.PEEK[HEADER.FIELDS (FROM SUBJECT DATE)])")
  $raw = ''
  foreach ($x in $h) { if ($x.StartsWith('[LITERAL ')) { $raw += ($x -replace '^\[LITERAL \d+\] ', '') } }
  $from = ''; $subj = ''; $date = ''
  foreach ($ln in ($raw -split "`r?`n")) {
    if ($ln -match '^From:\s*(.*)$') { $from = Decode-MimeWord $Matches[1].Trim() }
    elseif ($ln -match '^Subject:\s*(.*)$') { $subj = Decode-MimeWord $Matches[1].Trim() }
    elseif ($ln -match '^Date:\s*(.*)$') { $date = $Matches[1].Trim() }
  }
  return @{ from = $from; subject = $subj; date = $date }
}
function Fetch-Full($st, [long]$u) {
  $r = Cmd $st ("UID FETCH $u (BODY.PEEK[])")
  $raw = ''
  foreach ($x in $r) { if ($x.StartsWith('[LITERAL ')) { $raw += ($x -replace '^\[LITERAL \d+\] ', '') } }
  return $raw
}

function Get-StatusReport {
  $lines = New-Object System.Collections.ArrayList
  [void]$lines.Add('=== MAA 监控自动状态报告 ===')
  [void]$lines.Add('时间：' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
  $svcPid = 0; $hbAge = -1; $paused = $false; $childTxt = ''
  $lockPath = Join-Path $StateDir 'service.lock'
  if (Test-Path -LiteralPath $lockPath) {
    try { $t = ([IO.File]::ReadAllText($lockPath)).Trim(); $svcPid = [int](($t -split '\s+')[0]) } catch {}
    try { if ($svcPid -gt 0 -and -not (Get-Process -Id $svcPid -ErrorAction SilentlyContinue)) { $svcPid = 0 } } catch {}
  }
  $hbPath = Join-Path $StateDir 'heartbeat.json'
  if (Test-Path -LiteralPath $hbPath) {
    try {
      $hb = Get-Content -LiteralPath $hbPath -Raw -Encoding UTF8 | ConvertFrom-Json
      try { $hbAge = [Math]::Round(((Get-Date) - [datetime]::Parse([string]$hb.time)).TotalSeconds) } catch {}
      $paused = [bool]$hb.paused
      if ($hb.children) {
        $arr = @()
        foreach ($p in $hb.children.PSObject.Properties) {
          $alive = $false; $cpid = 0
          try { $cpid = [int]$p.Value.pid; if ($cpid -gt 0 -and (Get-Process -Id $cpid -ErrorAction SilentlyContinue)) { $alive = $true } } catch {}
          if ($alive) { $arr += ($p.Name + ':OK') } else { $arr += ($p.Name + ':DEAD') }
        }
        $childTxt = $arr -join ' '
      }
    } catch {}
  }
  if ($svcPid -gt 0) { [void]$lines.Add('监控服务：运行中 pid=' + $svcPid + ' 心跳=' + $hbAge + 's 自动接管=' + $(if ($paused) { '已暂停' } else { '启用中' })) }
  else { [void]$lines.Add('监控服务：未运行（请双击桌面 MAA监控面板，点“启动服务”）') }
  if (Test-Path -LiteralPath $MaxLevelFlag) { [void]$lines.Add('满级待机：是（自动接管和其他监控已停止，仅保留邮件应答）') }
  [void]$lines.Add('网络环境：' + (Get-NetworkStatusText -ConfigFile $ConfigFile))
  if ($childTxt) { [void]$lines.Add('子监控：' + $childTxt) }
  $maa = @(Get-Process -Name ([string]$cfg.MaaProcessName) -ErrorAction SilentlyContinue)
  if ($maa.Count -gt 0) {
    $m = $maa[0]
    $resp = $true; try { $resp = [bool]$m.Responding } catch {}
    [void]$lines.Add('MAA：运行中 pid=' + $m.Id + ' 响应=' + $resp)
  } else { [void]$lines.Add('MAA：未运行') }
  $gui = ''
  try { $gui = Read-ShareTail ([string]$cfg.GuiLog) 100000 } catch {}
  if ($gui) {
    $state = 'unknown'
    $ms = [regex]::Matches($gui, 'Idle: (true|false) to (true|false)')
    if ($ms.Count -gt 0) { $state = $(if ($ms[$ms.Count - 1].Groups[2].Value -eq 'true') { '空闲' } else { '运行中' }) }
    [void]$lines.Add('MAA GUI 状态：' + $state)
    $keys = @(($gui -split "`r?`n") | Where-Object { $_ -match '开始战斗|战斗完成|开始任务:|任务出错|任务已全部完成|已停止|正在运行中' } | Select-Object -Last 5)
    if ($keys.Count -gt 0) { [void]$lines.Add('最近日志：'); foreach ($k in $keys) { [void]$lines.Add('  ' + $k) } }
  }
  $evPath = Join-Path $StateDir 'events.jsonl'
  if (Test-Path -LiteralPath $evPath) {
    try {
      $evs = @(Get-Content -LiteralPath $evPath -Encoding UTF8 -ErrorAction SilentlyContinue | Where-Object { $_ -and $_.Trim() } | Select-Object -Last 5)
      if ($evs.Count -gt 0) {
        [void]$lines.Add('最近事件：')
        foreach ($e in $evs) {
          try {
            $o = $e | ConvertFrom-Json
            [void]$lines.Add('  [' + $o.time + '] ' + $o.type + ' ' + $o.detail)
            try { [void]$lines.Add('      注释: ' + (Get-MaaEventAnnotation -Type ([string]$o.type) -Detail ([string]$o.detail))) } catch { [void]$lines.Add('      注释: 未知事件') }
          } catch { [void]$lines.Add('  ' + $e); [void]$lines.Add('      注释: 未知事件') }
        }
      }
    } catch {}
  }
  $lr = Join-Path $StateDir 'last-recover.json'
  if (Test-Path -LiteralPath $lr) {
    try {
      $lo = Get-Content -LiteralPath $lr -Raw -Encoding UTF8 | ConvertFrom-Json
      $okTxt = '失败'; if ($lo.success) { $okTxt = '成功' }
      [void]$lines.Add('最近接管：' + $lo.time + ' ' + $lo.trigger + ' L' + $lo.level + ' ' + $okTxt + ' ' + [string]$lo.error)
    } catch {}
  }
  try {
    . (Join-Path $PSScriptRoot 'MAA游戏助手.ps1')
    foreach ($l in (Get-MaaRoguelikeConfigReport -Cfg $cfg)) { [void]$lines.Add([string]$l) }
  } catch {}
  [void]$lines.Add('')
  [void]$lines.Add('指令：邮件标题或正文写“状态”查看进度；“截图”看画面；“暂停”/“恢复”控制自动接管；“接管”立即接管一次；“停止服务”停止监控服务；“关机”关闭电脑。')
  [void]$lines.Add('远程开关“开始唤醒”：邮件写“开启唤醒”或“关闭唤醒”；写“唤醒状态”可单独查询，“状态”报告也会显示。若 MAA 正在运行，修改时会先关闭 MAA，校验配置后自动重启（会中断当前任务）；状态已一致则不做任何操作。')
  [void]$lines.Add('改肉鸽配置：邮件写“改配置 主题=萨米 分队=远程战术分队 策略=刷等级 职业组=稳扎稳打 干员=维什戴尔”，可只写其中几项。')
  [void]$lines.Add('主题：傀影/水月/萨米/萨卡兹/界园/黑流树海（或古堡笔记/生态谱系/科考记录/假说辑录/游园纪念/源流堆栈）；策略：刷等级/刷深入调查/刷源石锭/刷开局/刷常乐节点/月度小队/刷坍缩范式/黑流树海刷开局；职业组：先手必胜/稳扎稳打/取长补短/灵活部署/坚不可摧/随心所欲。')
  return ($lines -join "`r`n")
}

function Invoke-Recover {
  $takeover = Join-Path $PSScriptRoot 'MAA自动接管.ps1'
  $out = Join-Path $StateDir 'logs\mail-recover.log'
  $err = Join-Path $StateDir 'logs\mail-recover.err.log'
  Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', $takeover, '-Trigger', 'email-request', '-ConfigFile', $ConfigFile) -WindowStyle Hidden -RedirectStandardOutput $out -RedirectStandardError $err | Out-Null
}

function Capture-Screen {
  $sd = Join-Path $StateDir 'screenshots'
  if (-not (Test-Path -LiteralPath $sd)) { New-Item -ItemType Directory -Path $sd -Force | Out-Null }
  $shot = Join-Path $sd ('mail_' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '.png')
  try {
    $cap = Join-Path $PSScriptRoot 'mumu_capture.ps1'
    $cp = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $cap, '-TitleMatch', [string]$cfg.GameWindowMatch, '-OutFile', $shot) -WindowStyle Hidden -PassThru
    [void]$cp.WaitForExit(20000)
  } catch {}
  if (Test-Path -LiteralPath $shot) { return $shot }
  return ''
}

function Send-MailReply([string]$subject, [string]$body, [string[]]$attach = @()) {
  $sf = Join-Path $StateDir 'mail_reply_subject.txt'
  $bf = Join-Path $StateDir 'mail_reply_body.txt'
  [IO.File]::WriteAllText($sf, $subject, [Text.Encoding]::UTF8)
  [IO.File]::WriteAllText($bf, $body, [Text.Encoding]::UTF8)
  $send = Join-Path $PSScriptRoot 'send_alert_mail.ps1'
  if ($attach -and $attach.Count -gt 0) { $o = & $send -SubjectFile $sf -BodyFile $bf -Attach $attach }
  else { $o = & $send -SubjectFile $sf -BodyFile $bf }
  return [string]$o
}

function Get-ShutdownCommandSpec {
  $windowsDir = [string]$env:SystemRoot
  if (-not $windowsDir) { $windowsDir = [string]$env:windir }
  return [pscustomobject]@{
    FilePath = (Join-Path $windowsDir 'System32\shutdown.exe')
    ArgumentList = '/s /t 20 /f'
    DelaySeconds = 20
  }
}

function Invoke-ShutdownCommand {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$Command)
  try {
    $proc = Start-Process -FilePath ([string]$Command.FilePath) -ArgumentList ([string]$Command.ArgumentList) -WindowStyle Hidden -Wait -PassThru -ErrorAction Stop
    if ($null -eq $proc) {
      return [pscustomobject]@{ Ok = $false; ExitCode = $null; Message = '无法启动系统关机程序，未安排关机。' }
    }
    if ($null -eq $proc.ExitCode) {
      return [pscustomobject]@{ Ok = $false; ExitCode = $null; Message = '系统关机程序未返回退出代码，无法确认关机请求是否被接受。' }
    }
    $code = [int]$proc.ExitCode
    if ($code -eq 0) {
      return [pscustomobject]@{ Ok = $true; ExitCode = $code; Message = ('Windows 已接受关机请求，电脑将在约 ' + [int]$Command.DelaySeconds + ' 秒后关闭。') }
    }
    return [pscustomobject]@{ Ok = $false; ExitCode = $code; Message = ('系统关机程序返回错误代码 ' + $code + '，未安排关机。') }
  } catch {
    return [pscustomobject]@{ Ok = $false; ExitCode = $null; Message = ('无法调用系统关机程序：' + $_.Exception.Message) }
  }
}

function Set-ShutdownReplyOutcome {
  param([object]$Reply, [object]$Outcome)
  $notice = [string]$Reply['actionNotice']
  if ($notice) {
    if ($Outcome.Ok) {
      $shown = [string]$Outcome.Message
    } else {
      $shown = '关机失败：' + [string]$Outcome.Message + '电脑不会被关闭；请检查当前 Windows 账户是否有权关机，并查看服务日志。'
    }
    $Reply['body'] = ([string]$Reply['body']).Replace($notice, $shown)
  }
  $Reply['postAction'] = ''
  return $Reply
}

function Build-Reply([string]$text, [string]$origSubject) {
  $req = '状态报告'
  $extra = ''
  $attach = @()
  $postAction = ''
  $wakeQueryPattern = '(?:查询|查看|检查)?\s*(?:开始)?唤醒(?:任务|功能)?(?:的)?(?:状态|情况|是否(?:被)?(?:开启|启用|打开)|有没有(?:被)?(?:开启|启用|打开))|wake(?:\s*up)?\s*(?:status|state)|startup\s*(?:status|state)'
  $wakeEnablePattern = '(?:开启|启用|打开)(?:MAA)?(?:的)?(?:开始)?唤醒|(?:开始)?唤醒(?:任务|功能)?(?:的)?(?:设为|设置为?|改为|改成|保持)?(?:开启|启用|打开)|wake(?:\s*up)?\s*(?:on|enable|enabled)|startup\s*(?:on|enable|enabled)'
  $wakeDisablePattern = '(?:关闭|禁用|停用)(?:MAA)?(?:的)?(?:开始)?唤醒|(?:开始)?唤醒(?:任务|功能)?(?:的)?(?:设为|设置为?|改为|改成|保持)?(?:关闭|禁用|停用)|wake(?:\s*up)?\s*(?:off|disable|disabled)|startup\s*(?:off|disable|disabled)'
  if ($text -match $wakeQueryPattern) {
    $req = '查询 MAA“开始唤醒”任务状态'
    $ws = Get-MaaStartUpTaskState -Cfg $cfg
    $extra = 'MAA“开始唤醒”任务当前状态：' + $ws.Text
    if ($ws.Profile) { $extra += '（当前配置档案：' + $ws.Profile + '）' }
    if (-not $ws.Ok) { $extra += "`r`n请检查 MAA 的 gui.new.json 配置后重试。" }
  } elseif ($text -match $wakeEnablePattern) {
    $req = '开启 MAA“开始唤醒”任务'
    $wr = Set-MaaStartUpTaskEnabled -Cfg $cfg -Enabled $true
    if ($wr.Ok) {
      $extra = [string]$wr.Message
      if ($wr.Changed -and $wr.BackupPath) { $extra += "`r`n原配置备份：" + $wr.BackupPath }
      if ($wr.Changed) { $extra += "`r`n" + '说明：仅修改“开始唤醒”的启用状态，不会清除暂停或满级待机标记，也不会主动点击 Link Start。' }
    } else { $extra = '修改 MAA“开始唤醒”任务失败：' + $wr.Message }
  } elseif ($text -match $wakeDisablePattern) {
    $req = '关闭 MAA“开始唤醒”任务'
    $wr = Set-MaaStartUpTaskEnabled -Cfg $cfg -Enabled $false
    if ($wr.Ok) {
      $extra = [string]$wr.Message
      if ($wr.Changed -and $wr.BackupPath) { $extra += "`r`n原配置备份：" + $wr.BackupPath }
      if ($wr.Changed) { $extra += "`r`n" + '说明：仅修改“开始唤醒”的启用状态，不会清除暂停或满级待机标记，也不会主动点击 Link Start。' }
    } else { $extra = '修改 MAA“开始唤醒”任务失败：' + $wr.Message }
  } elseif ($text -match '改配置|修改配置|切换肉鸽|设置肉鸽|设置配置|肉鸽配置') {
    $req = '修改肉鸽配置'
    $norm = $text -replace '[：＝]', '=' -replace '[，；]', ';' -replace '　', ' '
    $themeRaw = ''; $squadRaw = ''; $modeRaw = ''; $rolesRaw = ''; $operRaw = ''
    if ($norm -match '主题\s*[:=]?\s*([^\s;]+)') { $themeRaw = $Matches[1] }
    if ($norm -match '分队\s*[:=]?\s*([^\s;]+)') { $squadRaw = $Matches[1] }
    if ($norm -match '(?:策略|模式)\s*[:=]?\s*([^\s;]+)') { $modeRaw = $Matches[1] }
    if ($norm -match '(?:开局)?职业组\s*[:=]?\s*([^\s;]+)') { $rolesRaw = $Matches[1] }
    if ($norm -match '(?:开局)?干员\s*[:=]?\s*([^\s;]+)') { $operRaw = $Matches[1] }
    if (-not $themeRaw -and -not $squadRaw -and -not $modeRaw -and -not $rolesRaw -and -not $operRaw -and ($norm -match '改配置\s*[:=]?\s*([^\s;]+)(?:\s+|;)\s*([^\s;]+)')) {
      $themeRaw = $Matches[1]; $squadRaw = $Matches[2]
    }
    $clean = '[\s，。；;,:="“”‘’()（）]'
    if ($themeRaw) { $themeRaw = ($themeRaw -replace $clean, '') }
    if ($squadRaw) { $squadRaw = ($squadRaw -replace $clean, '') }
    if ($modeRaw) { $modeRaw = ($modeRaw -replace $clean, '') }
    if ($rolesRaw) { $rolesRaw = ($rolesRaw -replace $clean, '') }
    if ($operRaw) { $operRaw = ($operRaw -replace $clean, '') }
    $themeInfo = $null
    if ($themeRaw) { $themeInfo = Resolve-MaaThemeInput $themeRaw }
    $modeKey = ''
    if ($modeRaw) { $modeKey = Resolve-MaaModeInput $modeRaw }
    $rolesVal = ''
    if ($rolesRaw) { $rolesVal = Resolve-MaaRolesInput $rolesRaw }
    $squadOk = $true
    if ($squadRaw) { if ($squadRaw.Length -lt 2 -or $squadRaw.Length -gt 20 -or $squadRaw -notmatch '分队$') { $squadOk = $false } }
    $operOk = $true
    if ($operRaw) { if ($operRaw.Length -lt 1 -or $operRaw.Length -gt 30) { $operOk = $false } }
    if (-not $themeRaw -and -not $squadRaw -and -not $modeRaw -and -not $rolesRaw -and -not $operRaw) {
      $extra = "改配置指令需要指定至少一项：主题、分队、策略、职业组、干员。示例：改配置 主题=萨米 分队=远程战术分队 策略=刷等级 职业组=稳扎稳打 干员=维什戴尔`r`n可选主题：傀影、水月、萨米、萨卡兹、界园、黑流树海（或等级名：古堡笔记/生态谱系/科考记录/假说辑录/游园纪念/源流堆栈）`r`n可选策略：刷等级、刷深入调查、刷源石锭、刷开局、刷常乐节点、月度小队、刷坍缩范式、黑流树海刷开局（或英文 Exp/Exploration/Investment/Collectible/FindPlaytime/Squad/CLP_PDS/BlackFlowStartRun）`r`n可选职业组：先手必胜、稳扎稳打、取长补短、灵活部署、坚不可摧、随心所欲"
    } elseif ($themeRaw -and -not $themeInfo) {
      $extra = '无法识别肉鸽主题“' + $themeRaw + '”。可选：傀影、水月、萨米、萨卡兹、界园、黑流树海（或等级名：古堡笔记/生态谱系/科考记录/假说辑录/游园纪念/源流堆栈）。'
    } elseif (-not $squadOk) {
      $extra = '开局分队名称无效：' + $squadRaw + '。请填写完整分队名，例如：远程战术分队、后勤分队。'
    } elseif ($modeRaw -and -not $modeKey) {
      $extra = '无法识别策略“' + $modeRaw + '”。可选：刷等级、刷深入调查、刷源石锭、刷开局、刷常乐节点、月度小队、刷坍缩范式、黑流树海刷开局（或英文 Exp/Exploration/Investment/Collectible/FindPlaytime/Squad/CLP_PDS/BlackFlowStartRun）。'
    } elseif ($rolesRaw -and -not $rolesVal) {
      $extra = '无法识别开局职业组“' + $rolesRaw + '”。可选：先手必胜、稳扎稳打、取长补短、灵活部署、坚不可摧、随心所欲。'
    } elseif (-not $operOk) {
      $extra = '开局干员名称无效：' + $operRaw + '。请填写干员完整名称，例如：维什戴尔。'
    } else {
      try { Stop-GameMaa -Cfg $cfg } catch {}
      $setRes = Set-MaaRoguelikeTaskConfig -Cfg $cfg -ThemeKey ($(if ($themeInfo) { [string]$themeInfo.Key } else { '' })) -Squad $squadRaw -Mode $modeKey -Roles $rolesVal -StartingOper $operRaw
      if ($setRes.Ok) {
        try { Remove-Item -LiteralPath $MaxLevelFlag -Force -ErrorAction SilentlyContinue } catch {}
        try { Remove-Item -LiteralPath $PauseFlag -Force -ErrorAction SilentlyContinue } catch {}
        $extra = '已将 MAA 自动肉鸽配置修改并校验：' + "`r`n" +
          '  肉鸽主题：' + (Get-GameDisplayThemeName $setRes.NewTheme) + "`r`n" +
          '  开局分队：' + $setRes.NewSquad + "`r`n" +
          '  策略：' + (Get-MaaModeDisplayName $setRes.NewMode) + "`r`n" +
          '  开局职业组：' + $setRes.NewRoles + "`r`n" +
          '  开局干员：' + $setRes.NewOper + "`r`n" +
          '  原配置：主题/分队=' + $setRes.OldTheme + ' / ' + $setRes.OldSquad + '；策略=' + (Get-MaaModeDisplayName $setRes.OldMode) + '；职业组=' + $setRes.OldRoles + '；干员=' + $setRes.OldOper + "`r`n" +
          '  旧配置备份：' + $setRes.BackupPath + "`r`n" +
          '  已清除满级待机/暂停标记并恢复监控，稍后会自动启动 MAA 并另发接管结果邮件。'
        try { Invoke-Recover } catch { $extra += "`r`n发起自动接管失败：" + $_.Exception.Message }
      } else {
        $extra = '修改 MAA 配置失败：' + $setRes.Message + '。已停止 MAA，请手动检查。'
      }
    }
  } elseif ($text -match '关机|shutdown') {
    $req = '关机'
    $extra = '已收到关机指令，将在回复邮件发出后约 20 秒关闭电脑。'
    $postAction = 'shutdown'
  } elseif ($text -match '停止服务|stop-service|stopservice') {
    $req = '停止服务'
    $extra = '已收到停止服务指令，将在回复邮件发出后停止 MAA 监控服务。'
    $postAction = 'stop-service'
  } elseif ($text -match '暂停|pause') {
    [IO.File]::WriteAllText($PauseFlag, (Get-Date).ToString('o'), [Text.Encoding]::UTF8)
    [void](Set-RecoveryCancelSignal -StateDir $StateDir -Reason 'email-pause')
    $req = '暂停自动接管'
    $extra = '已暂停自动接管并正在取消进行中的恢复（监控仍在运行，但不会自动点 Link Start / 重启；确认恢复进程退出后再手动操作）。'
  } elseif ($text -match '恢复|resume') {
    Remove-Item -LiteralPath $PauseFlag -Force -ErrorAction SilentlyContinue
    Clear-RecoveryCancelSignal -StateDir $StateDir
    $req = '恢复自动接管'
    $extra = '已恢复自动接管。'
  } elseif ($text -match '接管|recover') {
    $req = '立即接管'
    $extra = '已发起一次自动接管，稍后会另发结果邮件。'
    try { Invoke-Recover } catch { $extra = '发起接管失败：' + $_.Exception.Message }
  } elseif ($text -match '截图|诊断|screenshot|check') {
    $req = '诊断 + 截图'
    $shot = Capture-Screen
    if ($shot) { $attach += $shot; $extra = '已附上当前游戏截图。' } else { $extra = '截图失败（模拟器窗口可能不存在）。' }
  }
  $report = Get-StatusReport
  $body = "这是 MAA 监控服务的自动回复。`r`n请求：$req`r`n`r`n$extra`r`n`r`n$report`r`n`r`n—— $selfAddr 自动应答"
  $subj = 'Re: ' + $origSubject + ' 【MAA自动回复】'
  return @{ subject = $subj; body = $body; attach = $attach; postAction = $postAction; actionNotice = $extra }
}

function Handle-OneMail($st, [long]$u) {
  $h = Fetch-Headers $st $u
  Log ('mail uid=' + $u + ' from=' + $h.from + ' subject=' + $h.subject)
  $isSelfTest = $false
  if ($h.from -match [regex]::Escape($selfAddr)) {
    if ($h.subject -notmatch '【自测】') { Log 'skip: from self'; return }
    Log 'self-test mail detected'; $isSelfTest = $true
  }
  if (-not $isSelfTest -and ($h.from -notmatch [regex]::Escape($OwnerAddr))) { Log 'skip: not owner'; return }
  if ($h.subject -match 'MAA自动回复') { Log 'skip: auto-reply loop guard'; return }
  $body = ''
  try { $full = Fetch-Full $st $u; $body = Get-BodyText $full } catch { Log ('body read failed: ' + $_.Exception.Message) }
  $fresh = Get-FreshText $body
  $res = Build-Reply ($h.subject + "`n" + $fresh) $h.subject
  if ($res.postAction -eq 'shutdown') {
    # 先让 Windows 真正接受关机请求，再把实际结果写入回复邮件。
    $shutdownOutcome = Invoke-ShutdownCommand -Command (Get-ShutdownCommandSpec)
    if ($shutdownOutcome.Ok) { Log ('shutdown scheduled: ' + [string]$shutdownOutcome.Message) }
    else { Log ('shutdown failed: ' + [string]$shutdownOutcome.Message) }
    $res = Set-ShutdownReplyOutcome -Reply $res -Outcome $shutdownOutcome
  }
  $attach = @()
  if ($res.attach -and $res.attach.Count -gt 0) { $attach = $res.attach }
  try {
    $o = Send-MailReply $res.subject $res.body $attach
    Log ('replied: ' + $o)
  } catch {
    Log ('reply failed: ' + $_.Exception.Message)
  }
  try {
    if ($res.postAction -eq 'stop-service') {
      $center = Join-Path $PSScriptRoot 'MAA监控中心.ps1'
      Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File',$center,'stop','-ConfigFile',$ConfigFile) -WindowStyle Hidden | Out-Null
      Log 'stop-service scheduled'
    }
  } catch { Log ('post action failed: ' + $_.Exception.Message) }
}

function Save-State([long]$uid) {
  $json = '{"lastUid":' + $uid + ',"updated":"' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '"}'
  [IO.File]::WriteAllText($StateFile, $json, [Text.Encoding]::UTF8)
}

$script:lastUid = [long]0
if (Test-Path -LiteralPath $StateFile) {
  try { $script:lastUid = [long]((Get-Content -LiteralPath $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json).lastUid) } catch { $script:lastUid = [long]0 }
}
$script:firstRun = ($script:lastUid -le 0)

function Process-Uids($st, $uids) {
  if (-not $uids -or $uids.Count -eq 0) { return }
  $sorted = @($uids | Sort-Object { [long]$_ })
  $max = [long]$sorted[$sorted.Count - 1]
  if ($script:firstRun) {
    $script:lastUid = $max; Save-State $max; $script:firstRun = $false
    Log ('baseline lastUid=' + $max)
    return
  }
  if ($max -le $script:lastUid) { return }
  $new = @($sorted | Where-Object { [long]$_ -gt $script:lastUid })
  foreach ($u in $new) {
    try { Handle-OneMail $st ([long]$u) } catch { Log ('mail uid=' + $u + ' failed: ' + $_.Exception.Message) }
  }
  $script:lastUid = $max; Save-State $max
}

if ($SelfTest) {
  try {
    $res = Build-Reply ([string]$SelfTestCommand) '测试'
    $attach = @()
    if ($res.attach -and $res.attach.Count -gt 0) { $attach = $res.attach }
    $o = Send-MailReply $res.subject $res.body $attach
    Write-Output ('SELFTEST: ' + $o)
  } catch { Write-Output ('SELFTEST FAILED: ' + $_.Exception.Message) }
  exit 0
}

Log ('mail responder start self=' + $selfAddr + ' owner=' + $OwnerAddr + ' state=' + $StateFile)
while ($true) {
  $st = $null
  try {
    $st = Open-Inbox
    $uids = @(Get-AllUids $st)
    Process-Uids $st $uids
    while ($true) {
      Start-Sleep -Seconds $PollSeconds
      try { $null = Cmd $st 'NOOP'; $uids = @(Get-AllUids $st) } catch { break }
      Process-Uids $st $uids
    }
  } catch {
    Log ('IMAP error: ' + $_.Exception.Message)
    Start-Sleep -Seconds 10
  } finally {
    try { if ($st) { $st.Ssl.Dispose(); $st.Tcp.Close() } } catch {}
  }
}
