param([string]$SubjectFile, [string]$BodyFile, [string[]]$Attach = @())
$ErrorActionPreference = 'Stop'
$w = $PSScriptRoot
$subj = (Get-Content -LiteralPath $SubjectFile -Raw -Encoding UTF8).TrimEnd("`r", "`n")
$body = Get-Content -LiteralPath $BodyFile -Raw -Encoding UTF8
& (Join-Path $w 'smtp_alert.ps1') -Subject $subj -Body $body -Attach $Attach
