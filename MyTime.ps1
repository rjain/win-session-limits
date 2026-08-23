#Requires -Version 5.1
<#
    MyTime.ps1 - what the restricted user runs to check their own balance.
    Reads only the public status file; it cannot see or change any policy.

    Predictability beats notification: a user who can check the balance on demand
    doesn't have to be ambushed by a popup.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'SilentlyContinue'

$f = "C:\ProgramData\SessionLimits\public\$env:USERNAME.status.json"
if (-not (Test-Path $f)) {
    Write-Host "`n  No time limits are being tracked for $env:USERNAME.`n" -ForegroundColor Green
    exit 0
}

$s   = Get-Content $f -Raw -Encoding UTF8 | ConvertFrom-Json
$rem = [int]$s.remainingMinutes

function Show-Bar([int]$used, [int]$total) {
    if ($total -le 0) { return '' }
    $w = 30
    $fill = [Math]::Min($w, [Math]::Round(($used / $total) * $w))
    '[' + ('#' * $fill) + ('.' * ($w - $fill)) + ']'
}

$colour = 'Green'
if ($rem -le 30) { $colour = 'Yellow' }
if ($rem -le 10) { $colour = 'Red' }

Write-Host ''
Write-Host "  Screen time for $($s.user)" -ForegroundColor Cyan
Write-Host "  $(Show-Bar ([int]$s.usedMinutes) ([int]$s.quotaMinutes))  $($s.usedMinutes) / $($s.quotaMinutes) min used"
Write-Host ''
if ($rem -ge 0) {
    $h = [Math]::Floor($rem / 60); $m = $rem % 60
    $pretty = $(if ($h -gt 0) { "${h}h ${m}m" } else { "${m}m" })
    Write-Host "  Remaining today : $pretty" -ForegroundColor $colour
}
if ($s.curfewWindow) { Write-Host "  Allowed hours   : $($s.curfewWindow)" }
if ([int]$s.curfewRemaining -ge 0 -and [int]$s.curfewRemaining -lt [int]$s.quotaRemaining) {
    Write-Host "  Curfew starts in: $($s.curfewRemaining) min" -ForegroundColor Yellow
}
if ($s.idle) { Write-Host '  (currently idle - not counting against your quota)' -ForegroundColor DarkGray }
Write-Host ''
Write-Host '  You will be signed out when this reaches zero. Save early.' -ForegroundColor DarkGray
Write-Host ''
