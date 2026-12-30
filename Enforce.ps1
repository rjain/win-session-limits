#Requires -Version 5.1
<#
    Enforce.ps1 - the brain. Runs as SYSTEM from Task Scheduler every 1 minute.

    Design notes:
      * Fails OPEN on config/identification errors (never lock anyone out by accident)
        and CLOSED on clock tampering (no free allowance for winding the clock back).
      * Never touches administrators, and never touches a user it cannot positively
        identify by SID.
      * Warnings are courtesy only. They are dispatched to a per-user task that runs in
        the user's own session; if the user kills it, the logoff below still happens.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'SessionLimits.Core.psm1') -Force

try {
    $paths = Get-SLPaths

    try { $cfg = Get-SLConfig } catch {
        Write-SLLog "Config unreadable, enforcement skipped this tick: $($_.Exception.Message)" 'ERROR'
        exit 0   # fail open
    }

    $resetHour = 4; if ($cfg.ContainsKey('dayResetHour')) { $resetHour = [int]$cfg.dayResetHour }
    $idleLimit = 5; if ($cfg.ContainsKey('idleThresholdMinutes')) { $idleLimit = [int]$cfg.idleThresholdMinutes }
    $warnMarks = @(15, 5, 1); if ($cfg.ContainsKey('warnMinutes')) { $warnMarks = @($cfg.warnMinutes | ForEach-Object { [int]$_ }) }
    $warnMarks = $warnMarks | Sort-Object -Descending
    $finalMark = ($warnMarks | Measure-Object -Minimum).Minimum

    $tzId = ''; if ($cfg.ContainsKey('timeZoneId')) { $tzId = [string]$cfg.timeZoneId }
    $t    = Get-SLNow -TimeZoneId $tzId
    $now  = $t.Local        # policy evaluation: curfew, day boundary
    $utc  = $t.Utc          # trust anchor: tamper detection, reset rate limit
    if (-not $t.Pinned) { Write-SLLog 'timeZoneId not pinned - a standard user could shift local time by changing the system timezone' 'WARN' }

    $day       = Get-SLLogicalDay -DayResetHour $resetHour -Now $now
    $state     = Get-SLState
    $adminSids = @()
    if (-not $cfg.ContainsKey('exemptAdministrators') -or $cfg.exemptAdministrators) { $adminSids = Get-SLAdminSids }
    $exempt    = @(); if ($cfg.ContainsKey('exemptSids')) { $exempt = @($cfg.exemptSids) }

    <#
        Day rollover, shared by the pre-pass below and the session loop.

        Returns $true if the clock appears to have moved backwards, in which case the
        caller must not charge time.

        Reset is keyed on the logical day itself. The old rule - "at least 20h of real
        UTC since the last reset" - was meant to stop a forward clock jump minting a
        fresh quota, but it blocked legitimate rollovers: when a reset landed late
        (00:53 on 2026-11-21, because the machine was off at 04:00) the next boundary
        was only ~3h later, so every rollover was refused for the rest of the day and
        rahul never received his allowance.

        Forward jumps are covered elsewhere - changing the clock needs
        SeSystemtimePrivilege (administrators only) and the timezone is pinned in
        config, so a standard user cannot manufacture a later day.
    #>
    function Update-SLRollover {
        param([Parameter(Mandatory)][hashtable]$St, [Parameter(Mandatory)][string]$Name)

        foreach ($k in @('lastSeenUtc','lastResetUtc','lastResetDay','lastCountedMinute')) {
            if (-not $St.ContainsKey($k)) { $St[$k] = '' }
        }

        # Backward jump -> freeze the ledger. UTC cannot be moved without
        # SeSystemtimePrivilege, which standard users do not hold.
        if ($St.lastSeenUtc) {
            try {
                $seen = [datetime]::Parse($St.lastSeenUtc, $null, [System.Globalization.DateTimeStyles]::RoundtripKind)
                if ($utc -lt $seen.AddMinutes(-5)) {
                    Write-SLLog "Clock moved backwards for '$Name'; holding today's ledger" 'WARN'
                    return $true
                }
            } catch { }
        }

        if ($St.day -ne $day.Key) {
            $lastDay = [string]$St.lastResetDay
            # Day keys are yyyy-MM-dd, so string ordering is chronological ordering.
            if ([string]::IsNullOrEmpty($lastDay) -or ($day.Key -gt $lastDay)) {
                $St.day = $day.Key; $St.usedMinutes = 0; $St.warned = @(); $St.bonusMinutes = 0
                $St.lastResetUtc = $utc.ToString('o')
                $St.lastResetDay = $day.Key
                Write-SLLog "New day for '$Name' ($($day.Key)): counter reset to 0"
            } else {
                Write-SLLog "Day '$($day.Key)' is not later than last reset day '$lastDay' for '$Name'; not resetting" 'WARN'
            }
        }
        return $false
    }

    # Pre-pass: roll over EVERY managed user that already has a ledger entry, whether
    # or not they are signed in. This used to happen only inside the session loop, so a
    # counter kept yesterday's figure until the user next signed on - on 2026-11-28
    # Get-SLStatus reported 70/90 all morning and only reset at 15:13 when rahul logged
    # in. No time was ever mis-charged, but a dashboard that shows stale numbers is the
    # thing that let five outages go unnoticed, so it has to be right unprompted.
    foreach ($known in @($state.Keys)) {
        if ($cfg.users.ContainsKey($known)) { [void](Update-SLRollover -St $state[$known] -Name $known) }
    }

    foreach ($s in (Get-SLSessions)) {
        if ($s.State -ne 'Active') { continue }

        $name = $s.UserName
        if (-not $cfg.users.ContainsKey($name)) { continue }
        $u = $cfg.users[$name]
        if ($u.ContainsKey('enabled') -and -not $u.enabled) { continue }

        # Positive identification or nothing.
        $sid = Resolve-SLSid $name
        if (-not $sid) { Write-SLLog "Cannot resolve SID for '$name', skipping" 'WARN'; continue }
        if ($exempt -contains $sid)    { continue }
        if ($adminSids -contains $sid) { continue }

        # Temporary admin override (holiday, sick day).
        if ($u.ContainsKey('suspendUntil') -and $u.suspendUntil) {
            try { if ($now -lt [datetime]::Parse($u.suspendUntil)) { continue } } catch { }
        }

        if (-not $state.ContainsKey($name)) {
            $state[$name] = @{ day = ''; usedMinutes = 0; warned = @(); bonusMinutes = 0
                               lastSeenUtc = ''; lastResetUtc = ''; lastResetDay = ''
                               lastCountedMinute = '' }
        }
        $st = $state[$name]

        # Idempotent: the pre-pass above has normally already rolled this user over,
        # so this call just re-evaluates the tamper flag that accounting needs.
        $tampered = Update-SLRollover -St $st -Name $name
        $st.lastSeenUtc = $utc.ToString('o')

        # --- curfew ---
        $window = ''
        if ($u.ContainsKey('curfew') -and $u.curfew.ContainsKey($day.Dow)) { $window = [string]$u.curfew[$day.Dow] }
        $curfewLeft = Get-SLCurfewRemaining -Window $window -Now $now

        # --- quota (idle time does not count) ---
        $quotaToday = 0
        if ($u.ContainsKey('dailyMinutes') -and $u.dailyMinutes.ContainsKey($day.Dow)) { $quotaToday = [int]$u.dailyMinutes[$day.Dow] }
        $isIdle = ($s.IdleMinutes -ge $idleLimit)

        # Count WALL-CLOCK minutes, not task executions.
        #
        # This task can fire several times per minute: each trigger carries its own
        # PT1M repetition, and a logon trigger with no duration starts an additional
        # permanent cycle on every logon. MultipleInstancesPolicy=IgnoreNew does NOT
        # prevent that - a tick lasts about a second, so the firings never overlap,
        # they are merely redundant. A blind +1 per run burned quota ~5.6x too fast
        # (83 minutes consumed in 14.9 on 2026-11-21), cutting a 90-minute allowance
        # to roughly 16 minutes.
        #
        # Stamping the UTC minute makes the increment idempotent: however many times
        # the task runs, a given minute is charged exactly once.
        if (-not $st.ContainsKey('lastCountedMinute')) { $st['lastCountedMinute'] = '' }
        $thisMinute = $utc.ToString('yyyyMMddHHmm')
        if (-not $isIdle -and -not $tampered -and $st.lastCountedMinute -ne $thisMinute) {
            $st.usedMinutes       = [int]$st.usedMinutes + 1
            $st.lastCountedMinute = $thisMinute
        }

        $bonus     = 0; if ($st.ContainsKey('bonusMinutes')) { $bonus = [int]$st.bonusMinutes }
        $quotaLeft = ($quotaToday + $bonus) - [int]$st.usedMinutes
        $remaining = [Math]::Min($quotaLeft, $curfewLeft)
        $reason    = 'quota'; if ($curfewLeft -lt $quotaLeft) { $reason = 'curfew' }

        # Publish balance for the user's own on-demand check.
        Write-SLJson -Path (Join-Path $paths.PublicDir "$name.status.json") -Data @{
            user = $name; usedMinutes = [int]$st.usedMinutes; quotaMinutes = ($quotaToday + $bonus)
            quotaRemaining = $quotaLeft; curfewWindow = $window
            curfewRemaining = $(if ($curfewLeft -eq [int]::MaxValue) { -1 } else { $curfewLeft })
            remainingMinutes = $(if ($remaining -eq [int]::MaxValue) { -1 } else { $remaining })
            idle = $isIdle; updated = $now.ToString('o')
        }

        if ($remaining -le 0) {
            Write-SLLog "Logging off '$name' (session $($s.SessionId)) - $reason exhausted, used $($st.usedMinutes)/$($quotaToday + $bonus)"
            # Fire-and-forget. A logoff that stalls on an app refusing to close would
            # otherwise wedge this tick, and MultipleInstancesPolicy=IgnoreNew would
            # then skip every following tick until the execution limit killed it.
            try { Start-Process -FilePath 'logoff.exe' -ArgumentList @("$($s.SessionId)") -WindowStyle Hidden -ErrorAction Stop }
            catch { Write-SLLog "logoff failed for '$name': $($_.Exception.Message)" 'ERROR' }
            continue
        }

        # Fire the warning band we've crossed, collapsing any we skipped.
        $due = @($warnMarks | Where-Object { $_ -ge $remaining -and @($st.warned) -notcontains $_ })
        if ($due.Count -gt 0) {
            $st.warned = @($st.warned) + $due
            $isFinal   = ($remaining -le $finalMark)
            Write-SLJson -Path (Join-Path $paths.PublicDir "$name.notify.json") -Data @{
                minutes = $remaining; reason = $reason; final = $isFinal; stamp = $now.ToString('o')
            }
            Write-SLLog "Warning '$name': $remaining min left ($reason, final=$isFinal)"
            # Both dispatched fire-and-forget: a warning must never be able to stall
            # enforcement. msg.exe in particular can sit waiting on the target session.
            #
            # Task B runs in the user's session - session 0 has no audio or desktop.
            try { Start-Process -FilePath 'schtasks.exe' -ArgumentList @('/run','/tn',"SessionLimits\Notify-$name") -WindowStyle Hidden -ErrorAction SilentlyContinue } catch { }
            # Belt-and-braces: msg.exe reaches the session even if the task is dead.
            try { Start-Process -FilePath 'msg.exe' -ArgumentList @($name,'/TIME:30',"SessionLimits: $remaining minute(s) left. Save your work.") -WindowStyle Hidden -ErrorAction SilentlyContinue } catch { }
        }

        $state[$name] = $st
    }

    Set-SLState $state
} catch {
    Write-SLLog "Unhandled: $($_.Exception.Message)" 'ERROR'
    # Exit NON-ZERO so Task Scheduler records a failure. Exiting 0 on an unhandled
    # error made 32 days of total breakage look like 32 days of clean runs
    # (LastTaskResult 0x0), which is how the 2026-11-28 corruption went unnoticed.
    exit 1
}
exit 0
