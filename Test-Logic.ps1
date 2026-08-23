#Requires -Version 5.1
<#
    Test-Logic.ps1 - dry-run simulator for the Enforce.ps1 decision core.
    Contains no logoff/msg/schtasks calls: it reports what enforcement WOULD do.
    Keep this in sync with the decision block in Enforce.ps1.
#>
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'SessionLimits.Core.psm1') -Force

function Get-SLDecision {
    param(
        [int]$Quota, [int]$Bonus = 0, [int]$Used, [string]$Window = '24h',
        [int]$Idle = 0, [int]$IdleLimit = 5,
        [int[]]$WarnMarks = @(15,5,1), [int[]]$Warned = @(),
        [datetime]$Now = (Get-Date)
    )
    $marks      = $WarnMarks | Sort-Object -Descending
    $finalMark  = ($marks | Measure-Object -Minimum).Minimum
    $curfewLeft = Get-SLCurfewRemaining -Window $Window -Now $Now
    $isIdle     = ($Idle -ge $IdleLimit)
    $newUsed    = $Used; if (-not $isIdle) { $newUsed = $Used + 1 }
    $quotaLeft  = ($Quota + $Bonus) - $newUsed
    $remaining  = [Math]::Min($quotaLeft, $curfewLeft)
    $reason     = 'quota'; if ($curfewLeft -lt $quotaLeft) { $reason = 'curfew' }

    $action = 'none'; $fired = @()
    if ($remaining -le 0) { $action = 'LOGOFF' }
    else {
        $due = @($marks | Where-Object { $_ -ge $remaining -and $Warned -notcontains $_ })
        if ($due.Count -gt 0) { $action = 'WARN'; $fired = $due }
    }
    [pscustomobject]@{
        Used = $newUsed; Idle = $isIdle
        Remaining = $(if ($remaining -eq [int]::MaxValue) { 'inf' } else { $remaining })
        Reason = $reason; Action = $action
        Fired = ($fired -join ',')
        Final = ($action -eq 'WARN' -and $remaining -le $finalMark)
    }
}

$noon = [datetime]'2026-08-22 12:00'
$cases = @(
    @{ n='fresh session';            a=@{Quota=120; Used=0} }
    @{ n='idle 10m (limit 5)';       a=@{Quota=120; Used=40; Idle=10} }
    @{ n='idle 3m (under limit)';    a=@{Quota=120; Used=40; Idle=3} }
    @{ n='hits 15m band';            a=@{Quota=120; Used=104} }
    @{ n='14m, 15 already warned';   a=@{Quota=120; Used=105; Warned=@(15)} }
    @{ n='hits 5m band';             a=@{Quota=120; Used=114; Warned=@(15)} }
    @{ n='hits 1m band (final)';     a=@{Quota=120; Used=118; Warned=@(15,5)} }
    @{ n='quota exhausted';          a=@{Quota=120; Used=119; Warned=@(15,5,1)} }
    @{ n='bonus +30 rescues';        a=@{Quota=120; Bonus=30; Used=119} }
    @{ n='curfew tighter than quota';a=@{Quota=500; Used=0; Window='07:00-12:10'; Now=$noon} }
    @{ n='outside curfew';           a=@{Quota=500; Used=0; Window='07:00-11:00'; Now=$noon} }
    @{ n='skipped bands 20->4';      a=@{Quota=120; Used=116} }
)

Write-Host ''
'{0,-28} {1,6} {2,6} {3,10} {4,-8} {5,-7} {6}' -f 'CASE','USED','IDLE','REMAINING','REASON','ACTION','FIRED' | Write-Host -ForegroundColor Cyan
Write-Host ('-' * 92) -ForegroundColor DarkGray
foreach ($c in $cases) {
    $splat = $c.a          # splatting requires a plain variable, not an expression
    $r = Get-SLDecision @splat
    $col = switch ($r.Action) { 'LOGOFF' { 'Red' } 'WARN' { 'Yellow' } default { 'Gray' } }
    $tag = $r.Fired; if ($r.Final) { $tag += ' (FINAL)' }
    Write-Host ('{0,-28} {1,6} {2,6} {3,10} {4,-8} {5,-7} {6}' -f `
        $c.n, $r.Used, $r.Idle, $r.Remaining, $r.Reason, $r.Action, $tag) -ForegroundColor $col
}
Write-Host ''
