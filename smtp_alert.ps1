param(
  [string]$Subject = 'MAA alert',
  [string]$Body = '',
  [string[]]$Attach = @(),
  [string]$ConfigFile = (Join-Path $PSScriptRoot 'mail-config.json'),
  [switch]$TestOnly
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'MAA监控配置.ps1')

if (-not (Test-Path -LiteralPath $ConfigFile)) { throw "config not found: $ConfigFile" }
$cfg = Get-MailConfig -ConfigFile $ConfigFile
$server = [string]$cfg.Server
$port = [int]$cfg.Port
$user = [string]$cfg.User
$pass = [string]$cfg.Password
$from = [string]$cfg.From
$to = [string]$cfg.To
$needAuth = $true
if ($cfg.PSObject.Properties.Name -contains 'RequiresAuthentication') { $needAuth = [bool]$cfg.RequiresAuthentication }
if (-not $server -or -not $port -or -not $from -or -not $to) { throw 'SMTP config incomplete' }

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$tcp = New-Object Net.Sockets.TcpClient
$tcp.ReceiveTimeout = 20000
$tcp.SendTimeout = 20000
$tcp.Connect($server, $port)
$callback = [System.Net.Security.RemoteCertificateValidationCallback]{ param($s, $cert, $chain, $errs) return $true }
$ssl = New-Object System.Net.Security.SslStream($tcp.GetStream(), $false, $callback)
$ssl.AuthenticateAsClient($server)
$reader = New-Object System.IO.StreamReader($ssl, [System.Text.Encoding]::UTF8)
$writer = New-Object System.IO.StreamWriter($ssl)
$writer.NewLine = "`r`n"

function Read-SmtpReply {
  $lines = @()
  while ($true) {
    $line = $reader.ReadLine()
    if ($null -eq $line) { break }
    $lines += $line
    if (-not ($line.Length -ge 4 -and $line[3] -eq '-')) { break }
  }
  return ($lines -join "`n")
}

function Send-SmtpCommand([string]$cmd, [string[]]$okPrefixes) {
  $writer.WriteLine($cmd)
  $writer.Flush()
  $reply = Read-SmtpReply
  $first = ($reply -split "`n")[0]
  foreach ($p in $okPrefixes) { if ($first.StartsWith($p)) { return $reply } }
  throw "SMTP unexpected reply: $reply"
}

try {
  $greet = Read-SmtpReply
  if (-not $greet.StartsWith('220')) { throw "SMTP greeting failed: $greet" }
  Send-SmtpCommand 'EHLO dsh-monitor' @('250') | Out-Null
  if ($needAuth) {
    Send-SmtpCommand 'AUTH LOGIN' @('334') | Out-Null
    Send-SmtpCommand ([Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($user))) @('334') | Out-Null
    Send-SmtpCommand ([Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($pass))) @('235') | Out-Null
  }
  if ($TestOnly) {
    try { Send-SmtpCommand 'QUIT' @('221') | Out-Null } catch {}
    Write-Output 'SMTP AUTH OK (test only, no mail sent)'
    exit 0
  }

  $enc = [Text.Encoding]::UTF8
  $subjB64 = [Convert]::ToBase64String($enc.GetBytes($Subject))
  $bodyB64 = [Convert]::ToBase64String($enc.GetBytes($Body))
  $bodyLines = [regex]::Matches($bodyB64, '.{1,76}') | ForEach-Object { $_.Value }
  $date = [DateTimeOffset]::Now.ToString('ddd, dd MMM yyyy HH:mm:ss zzz', [Globalization.CultureInfo]::InvariantCulture)
  $headers = @(
    "Date: $date",
    "From: <$from>",
    "To: <$to>",
    "Subject: =?UTF-8?B?${subjB64}?=",
    'MIME-Version: 1.0'
  )
  $attFiles = @()
  foreach ($a in $Attach) { if ($a -and (Test-Path -LiteralPath $a)) { $attFiles += $a } }
  if ($attFiles.Count -eq 0) {
    $headers += 'Content-Type: text/plain; charset=UTF-8'
    $headers += 'Content-Transfer-Encoding: base64'
    $message = (($headers -join "`r`n") + "`r`n`r`n" + ($bodyLines -join "`r`n") + "`r`n.")
  } else {
    $boundary = 'DSH_BOUNDARY_' + [Guid]::NewGuid().ToString('N')
    $headers += "Content-Type: multipart/mixed; boundary=`"$boundary`""
    $parts = @()
    $parts += "--$boundary"
    $parts += 'Content-Type: text/plain; charset=UTF-8'
    $parts += 'Content-Transfer-Encoding: base64'
    $parts += ''
    $parts += $bodyLines
    foreach ($f in $attFiles) {
      $fname = [System.IO.Path]::GetFileName($f)
      $fnameAscii = ([regex]::Replace($fname, '[^\x20-\x7E]', '_')) -replace '"', ''
      $fnameRfc = [System.Uri]::EscapeDataString($fname)
      $ext = [System.IO.Path]::GetExtension($f).ToLowerInvariant()
      $mime = switch ($ext) {
        '.png' { 'image/png' }
        '.jpg' { 'image/jpeg' }
        '.jpeg' { 'image/jpeg' }
        '.gif' { 'image/gif' }
        '.webp' { 'image/webp' }
        '.txt' { 'text/plain; charset=UTF-8' }
        '.log' { 'text/plain; charset=UTF-8' }
        '.json' { 'application/json' }
        '.zip' { 'application/zip' }
        '.html' { 'text/html; charset=UTF-8' }
        default { 'application/octet-stream' }
      }
      $b64 = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($f))
      $chunks = [regex]::Matches($b64, '.{1,76}') | ForEach-Object { $_.Value }
      $parts += "--$boundary"
      $parts += "Content-Type: $mime; name=`"$fnameAscii`""
      $parts += "Content-Disposition: attachment; filename=`"$fnameAscii`"; filename*=UTF-8''$fnameRfc"
      $parts += 'Content-Transfer-Encoding: base64'
      $parts += ''
      $parts += $chunks
    }
    $parts += "--$boundary--"
    $message = (($headers -join "`r`n") + "`r`n`r`n" + ($parts -join "`r`n") + "`r`n.")
  }
  Send-SmtpCommand "MAIL FROM:<$from>" @('250') | Out-Null
  Send-SmtpCommand "RCPT TO:<$to>" @('250', '251') | Out-Null
  Send-SmtpCommand 'DATA' @('354') | Out-Null
  $script:writer.WriteLine($message)
  $script:writer.Flush()
  $r = Read-SmtpReply
  if (-not $r.StartsWith('250')) { throw "SMTP DATA failed: $r" }
  try { Send-SmtpCommand 'QUIT' @('221') | Out-Null } catch {}
  Write-Output "MAIL SENT from $from to $to"
} finally {
  try { $ssl.Dispose() } catch {}
  try { $tcp.Close() } catch {}
}
