#Requires -Version 5.1
<#
    SessionLimits.Admin - management cmdlets.

    Every command that writes policy needs an elevated session, because config and
    ledger live in an ACL'd folder under C:\ProgramData\SessionLimits.
    Easiest entry point: C:\ProgramData\SessionLimits\bin\sl.cmd (self-elevates).

    Run `Get-SLHelp` (alias `sl-help`) for a one-screen overview.
#>
Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'SessionLimits.Core.psm1') -Force -Global

$script:AllDays = @('Mon','Tue','Wed','Thu','Fri','Sat','Sun')

function Test-SLElevated {
    <#
    .SYNOPSIS
        Returns $true if the current session is elevated.
    .DESCRIPTION
        SessionLimits config and ledger are ACL'd to SYSTEM and Administrators, so
        every policy-changing command requires elevation. Read-only Get-SLStatus
        also needs it, since it reads the protected config.
    .EXAMPLE
        if (-not (Test-SLElevated)) { 'run sl.cmd instead' }
    #>
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal $id).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}
function Assert-SLElevated {
    if (-not (Test-SLElevated)) { throw 'This command needs an elevated PowerShell. Run C:\ProgramData\SessionLimits\bin\sl.cmd' }
}

function Expand-SLDays {
    param([string[]]$Day)
    $out = @()
    foreach ($d in $Day) {
        switch -Regex ($d) {
            '^(All|Every)$'          { $out += $script:AllDays }
            '^Weekday(s)?$'          { $out += @('Mon','Tue','Wed','Thu','Fri') }
            '^Weekend(s)?$'          { $out += @('Sat','Sun') }
            default {
                $m = $script:AllDays | Where-Object { $_ -eq $d }
                if (-not $m) { throw "Unknown day '$d'. Use Mon..Sun, Weekday, Weekend or All." }
                $out += $m
            }
        }
    }
    $out | Select-Object -Unique
}

function Get-SLUserNode {
    param($Config, [string]$User)
    if (-not $Config.users.ContainsKey($User)) { throw "User '$User' is not managed. Use Add-SLUser first." }
    $Config.users[$User]
}

function Add-SLUser {
    <#
    .SYNOPSIS
        Bring a Windows local account under SessionLimits management.
    .DESCRIPTION
        Creates a policy entry with a quota and curfew for every day of the week.
        The account must already exist in Windows. Administrators are never enforced
        even if added here, so long as exemptAdministrators stays true in config.json.

        After adding a user you must re-run Install.cmd so their per-session Notify
        task gets registered, otherwise warnings degrade to a plain msg.exe popup
        with no sound or overlay.
    .PARAMETER User
        Windows account name, e.g. rahul.
    .PARAMETER WeekdayMinutes
        Daily quota Mon-Fri. Default 120.
    .PARAMETER WeekendMinutes
        Daily quota Sat-Sun. Default 240.
    .PARAMETER WeekdayCurfew
        Allowed window Mon-Fri as HH:mm-HH:mm, or 24h for none. Default 07:00-20:30.
    .PARAMETER WeekendCurfew
        Allowed window Sat-Sun. Default 08:00-21:30.
    .EXAMPLE
        Add-SLUser -User rahul -WeekdayMinutes 90 -WeekendMinutes 90
    .EXAMPLE
        Add-SLUser -User sam -WeekdayCurfew 24h -WeekendCurfew 24h
        Quota only, no curfew.
    #>
    [CmdletBinding()] param(
        [Parameter(Mandatory)][string]$User,
        [int]$WeekdayMinutes = 120, [int]$WeekendMinutes = 240,
        [string]$WeekdayCurfew = '07:00-20:30', [string]$WeekendCurfew = '08:00-21:30'
    )
    Assert-SLElevated
    if (-not (Resolve-SLSid $User)) { throw "No such Windows account: '$User'." }
    $cfg = Get-SLConfig
    $daily = @{}; $curfew = @{}
    foreach ($d in $script:AllDays) {
        $weekend = ($d -in @('Sat','Sun'))
        $daily[$d]  = $(if ($weekend) { $WeekendMinutes } else { $WeekdayMinutes })
        $curfew[$d] = $(if ($weekend) { $WeekendCurfew } else { $WeekdayCurfew })
    }
    $cfg.users[$User] = @{ enabled = $true; dailyMinutes = $daily; curfew = $curfew; suspendUntil = '' }
    Set-SLConfig $cfg
    Write-Host "Added '$User'." -ForegroundColor Green
    Write-Host 'Re-run Install.cmd to register their Notify task.' -ForegroundColor Yellow
    Get-SLStatus
}

function Set-SLQuota {
    <#
    .SYNOPSIS
        Set the daily screen-time allowance, in minutes.
    .DESCRIPTION
        Applies to the logical day, which rolls over at dayResetHour (04:00 by
        default) rather than midnight. Takes effect on the next tick, within a
        minute; no restart needed.

        Lowering the quota below what has already been used today triggers a logoff
        at the next tick, so use Get-SLStatus to check Used first.
    .PARAMETER User
        Managed account name.
    .PARAMETER Day
        One or more of Mon..Sun, or the shorthands Weekday, Weekend, All.
    .PARAMETER Minutes
        Allowance for those days.
    .EXAMPLE
        Set-SLQuota -User rahul -Day All -Minutes 90
        90 minutes every day.
    .EXAMPLE
        Set-SLQuota -User rahul -Day Weekday -Minutes 60
        Set-SLQuota -User rahul -Day Weekend -Minutes 180
    .EXAMPLE
        Set-SLQuota -User rahul -Day Sat,Sun -Minutes 180
    #>
    [CmdletBinding()] param(
        [Parameter(Mandatory)][string]$User,
        [Parameter(Mandatory)][string[]]$Day,
        [Parameter(Mandatory)][int]$Minutes
    )
    Assert-SLElevated
    $cfg = Get-SLConfig; $u = Get-SLUserNode $cfg $User
    foreach ($d in (Expand-SLDays $Day)) { $u.dailyMinutes[$d] = $Minutes }
    Set-SLConfig $cfg
    Write-Host "$User -> $Minutes min on $((Expand-SLDays $Day) -join ', ')" -ForegroundColor Green
}

function Set-SLCurfew {
    <#
    .SYNOPSIS
        Set the hours during which the account may be used.
    .DESCRIPTION
        Curfew is a separate cap from quota; whichever runs out first triggers the
        logoff. Outside the window the user is signed out within a minute of the
        next tick.

        Windows may wrap past midnight: 20:00-02:00 is valid. Evaluated against the
        PINNED timezone in config.json, not the system timezone, so a standard user
        changing their timezone cannot escape it.
    .PARAMETER User
        Managed account name.
    .PARAMETER Day
        Mon..Sun, or Weekday / Weekend / All.
    .PARAMETER Window
        HH:mm-HH:mm, or the literal 24h to disable curfew for those days.
    .EXAMPLE
        Set-SLCurfew -User rahul -Day All -Window 08:00-20:00
    .EXAMPLE
        Set-SLCurfew -User rahul -Day All -Window 24h
        Quota only, no time-of-day restriction.
    .EXAMPLE
        Set-SLCurfew -User rahul -Day Fri,Sat -Window 08:00-22:00
    .PARAMETER SkipLogonHours
        Do not re-sync Windows logon hours. By default, if the user already has
        logon-hour restrictions, they are rewritten to match the new curfew so the
        two layers cannot drift apart.
    #>
    [CmdletBinding()] param(
        [Parameter(Mandatory)][string]$User,
        [Parameter(Mandatory)][string[]]$Day,
        [Parameter(Mandatory)][string]$Window,
        [switch]$SkipLogonHours
    )
    Assert-SLElevated
    if ($Window -ne '24h' -and $Window -notmatch '^\d{1,2}:\d{2}\s*-\s*\d{1,2}:\d{2}$') {
        throw "Window must look like '07:00-20:30', or '24h' for no curfew."
    }
    $cfg = Get-SLConfig; $u = Get-SLUserNode $cfg $User
    foreach ($d in (Expand-SLDays $Day)) { $u.curfew[$d] = $Window }
    Set-SLConfig $cfg
    Write-Host "$User -> curfew $Window on $((Expand-SLDays $Day) -join ', ')" -ForegroundColor Green

    # Keep the LSA backstop in step. Without this the two layers drift, and stale
    # logon hours end up STRICTER than the policy - blocking sign-ins that the
    # configured curfew actually permits.
    if (-not $SkipLogonHours -and (Test-SLLogonHoursRestricted $User)) {
        Sync-SLLogonHours -User $User
    }
}

function Test-SLLogonHoursRestricted {
    param([string]$User)
    $line = (& net.exe user $User 2>$null) | Select-String -Pattern 'Logon hours allowed'
    if (-not $line) { return $false }
    return ($line.Line -notmatch '\bAll\b')
}

function Sync-SLLogonHours {
    <#
    .SYNOPSIS
        Write the configured curfew into Windows logon hours (net user /times).
    .DESCRIPTION
        A second, independent layer: logon hours are enforced by LSA, so Windows
        refuses the sign-in outright rather than letting the user in for up to a
        minute before the next enforcement tick evicts them. It also keeps working
        if the scheduled task is broken or disabled.

        Logon hours are hour-granular, so windows are widened outward (start floored,
        end ceilinged) - the backstop must never block something the real policy
        allows. The script still enforces the exact minute via sign-out.

        Set-SLCurfew calls this automatically for users who already have logon hours
        restricted, so the two layers cannot drift apart.
    .PARAMETER User
        Managed account name.
    .PARAMETER Clear
        Remove all logon-hour restrictions instead (net user /times:all).
    .EXAMPLE
        Sync-SLLogonHours -User rahul
    .EXAMPLE
        Sync-SLLogonHours -User rahul -Clear
    #>
    [CmdletBinding()] param(
        [Parameter(Mandatory)][string]$User,
        [switch]$Clear
    )
    Assert-SLElevated
    if ($Clear) {
        & net.exe user $User /times:all | Out-Null
        Write-Host "Logon-hour restrictions cleared for $User." -ForegroundColor Yellow
        return
    }
    $cfg = Get-SLConfig; $u = Get-SLUserNode $cfg $User
    $map = @{ Mon='M'; Tue='T'; Wed='W'; Thu='Th'; Fri='F'; Sat='Sa'; Sun='Su' }
    $parts = @()
    foreach ($d in $script:AllDays) {
        $w = ''
        if ($u.curfew.ContainsKey($d)) { $w = [string]$u.curfew[$d] }
        if ($w -match '^(\d{1,2}):(\d{2})\s*-\s*(\d{1,2}):(\d{2})$') {
            $sh = [int]$Matches[1]
            $eh = [int]$Matches[3]; if ([int]$Matches[4] -gt 0) { $eh++ }
            if ($eh -ge 24) { $eh = 24 }   # a window ending after 23:00 opens to midnight
            $parts += "$($map[$d]),$('{0:00}' -f $sh):00-$('{0:00}' -f $eh):00"
        }
    }
    if ($parts.Count) {
        & net.exe user $User "/times:$($parts -join ';')" | Out-Null
        Write-Host "Logon hours -> $($parts -join ';')" -ForegroundColor DarkGray
    } else {
        & net.exe user $User /times:all | Out-Null
        Write-Host "No curfew configured; logon hours cleared for $User." -ForegroundColor DarkGray
    }
}

function Grant-SLBonus {
    <#
    .SYNOPSIS
        Add extra minutes for today only.
    .DESCRIPTION
        Bonus minutes are stored in the ledger, not in policy, so they vanish at the
        next day rollover. Granting also re-arms the warning bands, so the user gets
        a fresh 15/5/1 countdown rather than silence.

        This is the escape hatch when someone genuinely needs a few more minutes.
        It does NOT extend curfew - if curfew is the binding constraint, bonus
        minutes have no effect. Use Suspend-SLUser for that.
    .PARAMETER User
        Managed account name.
    .PARAMETER Minutes
        Minutes to add. May be negative to take time away.
    .EXAMPLE
        Grant-SLBonus -User rahul -Minutes 30
    .EXAMPLE
        Grant-SLBonus -User rahul -Minutes -15
        Claw back 15 minutes.
    #>
    [CmdletBinding()] param(
        [Parameter(Mandatory)][string]$User,
        [Parameter(Mandatory)][int]$Minutes
    )
    Assert-SLElevated
    $st = Get-SLState
    if (-not $st.ContainsKey($User)) { $st[$User] = @{ day=''; usedMinutes=0; warned=@(); bonusMinutes=0; lastSeenUtc=''; lastResetUtc='' } }
    $st[$User].bonusMinutes = [int]$st[$User].bonusMinutes + $Minutes
    $st[$User].warned = @()
    Set-SLState $st
    Write-Host "Granted $Minutes bonus min to $User (today only)." -ForegroundColor Green
    Get-SLStatus
}

function Reset-SLToday {
    <#
    .SYNOPSIS
        Zero today's used minutes and re-arm warnings.
    .DESCRIPTION
        Clears the usage counter for the current logical day. Does not change policy
        and does not clear bonus minutes. Useful after a test run, or when the
        counter has drifted.
    .PARAMETER User
        Managed account name.
    .EXAMPLE
        Reset-SLToday -User rahul
    #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$User)
    Assert-SLElevated
    $st = Get-SLState
    if ($st.ContainsKey($User)) { $st[$User].usedMinutes = 0; $st[$User].warned = @(); Set-SLState $st }
    Write-Host "Reset today's usage for $User." -ForegroundColor Green
}

function Suspend-SLUser {
    <#
    .SYNOPSIS
        Temporarily lift all limits for a set number of hours.
    .DESCRIPTION
        Suspends BOTH quota and curfew until the given time, then enforcement
        resumes by itself. Use this for holidays or sick days rather than disabling
        the user, because it expires on its own and cannot be forgotten.

        Accounting pauses while suspended, so used minutes do not accrue.
    .PARAMETER User
        Managed account name.
    .PARAMETER Hours
        How long to suspend. Accepts fractions, e.g. 1.5.
    .EXAMPLE
        Suspend-SLUser -User rahul -Hours 3
    .EXAMPLE
        Suspend-SLUser -User rahul -Hours 48
        A weekend off.
    #>
    [CmdletBinding()] param(
        [Parameter(Mandatory)][string]$User,
        [Parameter(Mandatory)][double]$Hours
    )
    Assert-SLElevated
    $cfg = Get-SLConfig; $u = Get-SLUserNode $cfg $User
    $until = (Get-Date).AddHours($Hours)
    $u.suspendUntil = $until.ToString('o')
    Set-SLConfig $cfg
    Write-Host "Limits suspended for $User until $($until.ToString('ddd HH:mm'))." -ForegroundColor Yellow
}

function Resume-SLUser {
    <#
    .SYNOPSIS
        Cancel a suspension early.
    .PARAMETER User
        Managed account name.
    .EXAMPLE
        Resume-SLUser -User rahul
    #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$User)
    Assert-SLElevated
    $cfg = Get-SLConfig; (Get-SLUserNode $cfg $User).suspendUntil = ''
    Set-SLConfig $cfg
    Write-Host "Limits active again for $User." -ForegroundColor Green
}

function Enable-SLUser {
    <#
    .SYNOPSIS
        Turn enforcement on for a user.
    .DESCRIPTION
        The counterpart to Disable-SLUser. Existing used-minutes are preserved, so
        if the quota is already spent the user is signed out at the next tick.
    .PARAMETER User
        Managed account name.
    .EXAMPLE
        Enable-SLUser -User rahul
    #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$User)
    Assert-SLElevated
    $cfg = Get-SLConfig; (Get-SLUserNode $cfg $User).enabled = $true; Set-SLConfig $cfg
    Write-Host "Enforcement ON for $User." -ForegroundColor Green
}

function Disable-SLUser {
    <#
    .SYNOPSIS
        Stop enforcing limits for a user, without removing their policy.
    .DESCRIPTION
        Accounting continues, so Used keeps climbing and you can compare it against
        real usage - but nobody is warned or signed out. This is the safe way to
        observe the system before trusting it.
    .PARAMETER User
        Managed account name.
    .EXAMPLE
        Disable-SLUser -User rahul
    #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$User)
    Assert-SLElevated
    $cfg = Get-SLConfig; (Get-SLUserNode $cfg $User).enabled = $false; Set-SLConfig $cfg
    Write-Host "Enforcement OFF for $User." -ForegroundColor Yellow
}

function Set-SLIdleThreshold {
    <#
    .SYNOPSIS
        Minutes of no keyboard or mouse input before a session stops burning quota.
    .DESCRIPTION
        Machine-wide, applies to all managed users. Note the first N minutes of any
        idle stretch still count - exclusion only begins after the threshold.

        Caveat worth understanding: idle is measured purely by input, so it cannot
        tell "walked away" from "watching a video". A low threshold makes passive
        video watching nearly free; a high one charges the user for genuine breaks.
        2-5 is the sensible range.
    .PARAMETER Minutes
        Threshold, 1 to 60.
    .EXAMPLE
        Set-SLIdleThreshold -Minutes 2
    #>
    [CmdletBinding()] param([Parameter(Mandatory)][ValidateRange(1,60)][int]$Minutes)
    Assert-SLElevated
    $cfg = Get-SLConfig
    $cfg['idleThresholdMinutes'] = $Minutes
    Set-SLConfig $cfg
    Write-Host "Idle threshold -> $Minutes min (all users, next tick)." -ForegroundColor Green
    Write-Host "Note: the first $Minutes min of any idle stretch still count against quota." -ForegroundColor DarkGray
}

function Get-SLStatus {
    <#
    .SYNOPSIS
        Show every managed user: usage, remaining, session state and curfew.
    .DESCRIPTION
        The main dashboard. Columns:
          On        - is enforcement enabled
          Session   - active / disc / offline, plus idle marker
          Used      - minutes consumed in the current logical day
          Quota     - allowance including any bonus
          Remaining - Quota minus Used (curfew may still bite first)
          Note      - SUSPENDED if limits are temporarily lifted

        Only sessions in state 'active' accrue time, so a user switched away via
        Fast User Switching shows 'disc' and their counter is paused.
    .EXAMPLE
        Get-SLStatus
    #>
    [CmdletBinding()] param()
    $cfg   = Get-SLConfig
    $st    = Get-SLState
    $reset = 4; if ($cfg.ContainsKey('dayResetHour')) { $reset = [int]$cfg.dayResetHour }
    $idle  = 5; if ($cfg.ContainsKey('idleThresholdMinutes')) { $idle = [int]$cfg.idleThresholdMinutes }
    $tzId  = ''; if ($cfg.ContainsKey('timeZoneId')) { $tzId = [string]$cfg.timeZoneId }
    $t     = Get-SLNow -TimeZoneId $tzId
    $day   = Get-SLLogicalDay -DayResetHour $reset -Now $t.Local
    $live  = @{}; foreach ($s in (Get-SLSessions)) { $live[$s.UserName] = $s }

    $rows = foreach ($name in ($cfg.users.Keys | Sort-Object)) {
        $u     = $cfg.users[$name]
        $quota = 0; if ($u.dailyMinutes.ContainsKey($day.Dow)) { $quota = [int]$u.dailyMinutes[$day.Dow] }
        $used  = 0; $bonus = 0
        if ($st.ContainsKey($name) -and $st[$name].day -eq $day.Key) {
            $used  = [int]$st[$name].usedMinutes
            $bonus = [int]$st[$name].bonusMinutes
        }
        $sess = 'offline'
        if ($live.ContainsKey($name)) {
            $sess = $live[$name].State.ToLower()
            if ($live[$name].IdleMinutes -ge $idle) { $sess += " (idle $($live[$name].IdleMinutes)m)" }
        }
        $susp = ''
        if ($u.ContainsKey('suspendUntil') -and $u.suspendUntil) {
            try { if ((Get-Date) -lt [datetime]::Parse($u.suspendUntil)) { $susp = 'SUSPENDED' } } catch { }
        }
        [pscustomobject]@{
            User      = $name
            On        = $(if ($u.ContainsKey('enabled') -and -not $u.enabled) { 'no' } else { 'yes' })
            Session   = $sess
            Used      = $used
            Quota     = $quota + $bonus
            Remaining = ($quota + $bonus - $used)
            Curfew    = $(if ($u.curfew.ContainsKey($day.Dow)) { $u.curfew[$day.Dow] } else { '-' })
            Note      = $susp
        }
    }
    Write-Host "`n  SessionLimits - $($day.Dow) $($day.Key)  (day rolls at $($reset):00, idle threshold $idle min)`n" -ForegroundColor Cyan

    # Liveness. The ledger is rewritten on EVERY tick, so its age is the one reliable
    # signal that enforcement is actually running. This has died silently three times;
    # the numbers below are meaningless if the engine is not ticking, so say so loudly
    # rather than presenting a stale table as if it were current.
    $paths = Get-SLPaths
    if (-not (Test-Path $paths.State)) {
        Write-Host '  *** NOT RUNNING: no ledger file. Enforcement is NOT active. ***' -ForegroundColor Red
        Write-Host "      Re-run Install.cmd`n" -ForegroundColor Red
    } else {
        $ageSec = [int]((Get-Date) - (Get-Item $paths.State).LastWriteTime).TotalSeconds
        if ($ageSec -gt 150) {
            $h = [Math]::Floor($ageSec / 3600); $m = [Math]::Floor(($ageSec % 3600) / 60)
            $ago = $(if ($h -gt 0) { "${h}h ${m}m" } else { "${m}m" })
            Write-Host "  *** NOT RUNNING: last tick was $ago ago. Figures below are STALE. ***" -ForegroundColor Red
            if (-not (Test-Path (Join-Path $PSScriptRoot 'Enforce.ps1'))) {
                Write-Host '      Enforce.ps1 is missing from the install directory.' -ForegroundColor Red
            }
            Write-Host "      Re-run Install.cmd`n" -ForegroundColor Red
        } else {
            Write-Host "  engine: ticking (last $ageSec s ago)`n" -ForegroundColor DarkGray
        }
    }

    $rows | Format-Table -AutoSize
}

function Get-SLHelp {
    <#
    .SYNOPSIS
        One-screen overview of every SessionLimits command.
    .DESCRIPTION
        Prints the full command list with examples. For detail on any single
        command use Get-Help, e.g. Get-Help Set-SLQuota -Full.
    .EXAMPLE
        Get-SLHelp
    .EXAMPLE
        sl-help
    #>
    [CmdletBinding()] param()
    $H = 'Cyan'; $C = 'White'; $D = 'DarkGray'
    Write-Host "`n  SessionLimits - admin commands`n" -ForegroundColor $H
    Write-Host '  SEE WHAT IS HAPPENING' -ForegroundColor $H
    Write-Host '    Get-SLStatus' -ForegroundColor $C
    Write-Host '      Dashboard: used, remaining, session state, curfew.' -ForegroundColor $D
    Write-Host '    Get-Content C:\ProgramData\SessionLimits\sessionlimits.log -Tail 30' -ForegroundColor $C
    Write-Host '      Warnings, logoffs and any tamper detections.' -ForegroundColor $D

    Write-Host "`n  EVERYDAY" -ForegroundColor $H
    Write-Host '    Grant-SLBonus  -User rahul -Minutes 30' -ForegroundColor $C
    Write-Host '      Extra time for today only. Re-arms the 15/5/1 warnings.' -ForegroundColor $D
    Write-Host '    Suspend-SLUser -User rahul -Hours 3' -ForegroundColor $C
    Write-Host '      Lift quota AND curfew for a while; expires on its own.' -ForegroundColor $D
    Write-Host '    Resume-SLUser  -User rahul' -ForegroundColor $C
    Write-Host '      Cancel a suspension early.' -ForegroundColor $D

    Write-Host "`n  POLICY" -ForegroundColor $H
    Write-Host '    Set-SLQuota  -User rahul -Day All     -Minutes 90' -ForegroundColor $C
    Write-Host '    Set-SLQuota  -User rahul -Day Weekend -Minutes 180' -ForegroundColor $C
    Write-Host '      Day accepts Mon..Sun, Weekday, Weekend, All.' -ForegroundColor $D
    Write-Host '    Set-SLCurfew -User rahul -Day All -Window 08:00-20:00' -ForegroundColor $C
    Write-Host '    Set-SLCurfew -User rahul -Day All -Window 24h' -ForegroundColor $C
    Write-Host '      24h disables curfew. Windows may wrap midnight (20:00-02:00).' -ForegroundColor $D
    Write-Host '    Set-SLIdleThreshold -Minutes 2' -ForegroundColor $C
    Write-Host '      Idle minutes before the clock pauses. Machine-wide.' -ForegroundColor $D

    Write-Host "`n  ON / OFF" -ForegroundColor $H
    Write-Host '    Disable-SLUser -User rahul' -ForegroundColor $C
    Write-Host '      Keep counting, stop enforcing. Safe observation mode.' -ForegroundColor $D
    Write-Host '    Enable-SLUser  -User rahul' -ForegroundColor $C
    Write-Host '    Reset-SLToday  -User rahul' -ForegroundColor $C
    Write-Host '      Zero today''s counter.' -ForegroundColor $D
    Write-Host '    Add-SLUser -User sam -WeekdayMinutes 90 -WeekendMinutes 120' -ForegroundColor $C
    Write-Host '      Then re-run Install.cmd to register their Notify task.' -ForegroundColor $D

    Write-Host "`n  INTERACTIVE" -ForegroundColor $H
    Write-Host '    sl-menu' -ForegroundColor $C
    Write-Host '      Menu-driven version of the above.' -ForegroundColor $D

    Write-Host "`n  WHAT THE USER SEES" -ForegroundColor $H
    Write-Host '    C:\ProgramData\SessionLimits\bin\MyTime.ps1' -ForegroundColor $C
    Write-Host '      Their own balance. Readable by them; cannot change policy.' -ForegroundColor $D

    Write-Host "`n  Detail on any command:  Get-Help Set-SLQuota -Full" -ForegroundColor $D
    Write-Host "  Config: C:\ProgramData\SessionLimits\config.json (elevated to edit)`n" -ForegroundColor $D
}

Set-Alias sl-menu Show-SLMenu
Set-Alias sl-help Get-SLHelp

function Show-SLMenu {
    <#
    .SYNOPSIS
        Interactive menu for the common operations.
    .DESCRIPTION
        Wraps the cmdlets in a prompt-driven loop for when you cannot recall a flag.
        Shows Get-SLStatus between actions. Q quits.
    .EXAMPLE
        sl-menu
    #>
    [CmdletBinding()] param()
    while ($true) {
        Get-SLStatus
        Write-Host '  1) Grant bonus minutes     2) Change daily quota' -ForegroundColor Gray
        Write-Host '  3) Change curfew           4) Suspend limits (hours)' -ForegroundColor Gray
        Write-Host '  5) Resume limits           6) Reset today''s usage' -ForegroundColor Gray
        Write-Host '  7) Enable/disable user     8) Idle threshold' -ForegroundColor Gray
        Write-Host '  H) Help                    Q) Quit' -ForegroundColor Gray
        $c = Read-Host "`n  Choice"
        if ($c -match '^[Qq]') { break }
        try {
            switch -Regex ($c) {
                '^1$' { Grant-SLBonus  -User (Read-Host '  User') -Minutes ([int](Read-Host '  Minutes')) }
                '^2$' { Set-SLQuota    -User (Read-Host '  User') -Day ((Read-Host '  Day (Mon..Sun/Weekday/Weekend/All)') -split '\s*,\s*') -Minutes ([int](Read-Host '  Minutes')) }
                '^3$' { Set-SLCurfew   -User (Read-Host '  User') -Day ((Read-Host '  Day (Mon..Sun/Weekday/Weekend/All)') -split '\s*,\s*') -Window (Read-Host '  Window e.g. 07:00-20:30 or 24h') }
                '^4$' { Suspend-SLUser -User (Read-Host '  User') -Hours ([double](Read-Host '  Hours')) }
                '^5$' { Resume-SLUser  -User (Read-Host '  User') }
                '^6$' { Reset-SLToday  -User (Read-Host '  User') }
                '^7$' { $usr = Read-Host '  User'
                        if ((Read-Host '  Enable? (y/n)') -match '^[Yy]') { Enable-SLUser -User $usr } else { Disable-SLUser -User $usr } }
                '^8$' { Set-SLIdleThreshold -Minutes ([int](Read-Host '  Idle minutes')) }
                '^[Hh]$' { Get-SLHelp }
                default { Write-Host '  ?' -ForegroundColor DarkGray }
            }
        } catch { Write-Host "  $($_.Exception.Message)" -ForegroundColor Red }
    }
}

Export-ModuleMember -Function Add-SLUser, Set-SLQuota, Set-SLCurfew, Grant-SLBonus, Reset-SLToday,
    Suspend-SLUser, Resume-SLUser, Enable-SLUser, Disable-SLUser, Get-SLStatus, Show-SLMenu,
    Set-SLIdleThreshold, Get-SLHelp, Sync-SLLogonHours, Test-SLElevated -Alias sl-menu, sl-help
