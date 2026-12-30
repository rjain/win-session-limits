#Requires -Version 5.1
# SessionLimits.Core - shared helpers for enforcement and administration.
Set-StrictMode -Version Latest

$script:DataDir    = 'C:\ProgramData\SessionLimits'
$script:PublicDir  = Join-Path $script:DataDir 'public'
$script:ConfigPath = Join-Path $script:DataDir 'config.json'
$script:StatePath  = Join-Path $script:DataDir 'state.json'
$script:LogPath    = Join-Path $script:DataDir 'sessionlimits.log'
$script:DowKeys    = @('Sun','Mon','Tue','Wed','Thu','Fri','Sat')

function Get-SLPaths {
    [pscustomobject]@{
        DataDir = $script:DataDir; PublicDir = $script:PublicDir
        Config  = $script:ConfigPath; State = $script:StatePath; Log = $script:LogPath
    }
}

function Write-SLLog {
    param([string]$Message, [ValidateSet('INFO','WARN','ERROR')][string]$Level = 'INFO')
    try {
        $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
        Add-Content -Path $script:LogPath -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
        # keep the log from growing without bound
        $fi = Get-Item $script:LogPath -ErrorAction SilentlyContinue
        if ($fi -and $fi.Length -gt 2MB) {
            $keep = Get-Content $script:LogPath -Tail 2000
            Set-Content -Path $script:LogPath -Value $keep -Encoding UTF8
        }
    } catch { }
}

# ConvertFrom-Json returns PSCustomObject on 5.1; hashtables are far easier to mutate.
function ConvertTo-SLHashtable {
    param($InputObject)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        $h = @{}; foreach ($k in $InputObject.Keys) { $h[$k] = ConvertTo-SLHashtable $InputObject[$k] }; return $h
    }
    if ($InputObject -is [System.Management.Automation.PSCustomObject]) {
        $h = @{}
        foreach ($p in $InputObject.PSObject.Properties) { $h[$p.Name] = ConvertTo-SLHashtable $p.Value }
        return $h
    }
    if ($InputObject -is [object[]]) { return @($InputObject | ForEach-Object { ConvertTo-SLHashtable $_ }) }
    return $InputObject
}

function Read-SLJson {
    param([string]$Path)
    if (-not (Test-Path $Path)) { return $null }
    $raw = Get-Content -Path $Path -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    return ConvertTo-SLHashtable ($raw | ConvertFrom-Json)
}

# Atomic: write to .tmp then replace, so a power cut can't leave a truncated ledger.
function Write-SLJson {
    param([string]$Path, $Data)
    $tmp = "$Path.tmp"
    ($Data | ConvertTo-Json -Depth 10) | Set-Content -Path $tmp -Encoding UTF8
    Move-Item -Path $tmp -Destination $Path -Force
}

function Get-SLConfig {
    $cfg = Read-SLJson -Path $script:ConfigPath
    if ($null -eq $cfg) { throw "Config not readable at $script:ConfigPath" }
    return $cfg
}
function Set-SLConfig { param($Config) Write-SLJson -Path $script:ConfigPath -Data $Config }

<#
    The ledger is a COUNTER, not policy, so a corrupt one must cost at most a day's
    accounting - never enforcement itself.

    On 2026-11-28 an unclean shutdown left state.json as 470 bytes of NUL. Every
    subsequent tick threw "Invalid JSON primitive: ." in ConvertFrom-Json, hit the
    outer catch, and exited 0 - so Task Scheduler recorded success. Enforcement was
    dead for 32 days while the watchdog logged 1,245 "successful" repairs. No curfew,
    no quota, nothing, because one file was unreadable.

    Now: quarantine the bad file and start fresh. Losing today's count is vastly
    preferable to losing enforcement.
#>
function Get-SLState {
    $s = $null
    try {
        $s = Read-SLJson -Path $script:StatePath
    } catch {
        $stamp = Get-Date -Format 'yyyyMMddHHmmss'
        $bad   = "$script:StatePath.corrupt-$stamp"
        try { Move-Item -Path $script:StatePath -Destination $bad -Force } catch { }
        Write-SLLog "Ledger unreadable ($($_.Exception.Message)); quarantined to $bad, starting fresh" 'ERROR'
        $s = $null
    }
    if ($null -eq $s) { $s = @{} }
    return $s
}
function Set-SLState { param($State) Write-SLJson -Path $script:StatePath -Data $State }

# --- identity -------------------------------------------------------------

function Resolve-SLSid {
    param([string]$UserName)
    try {
        return (New-Object System.Security.Principal.NTAccount($UserName)).Translate(
            [System.Security.Principal.SecurityIdentifier]).Value
    } catch { return $null }
}

# Resolve the Administrators group by well-known SID: the name is renameable and localized.
# ADSI rather than Get-LocalGroupMember, which throws when the group holds an orphaned SID.
function Get-SLAdminSids {
    $sids = @()
    try {
        $wk   = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
        $name = ($wk.Translate([System.Security.Principal.NTAccount]).Value -split '\\')[-1]
        $grp  = [ADSI]"WinNT://./$name,group"
        foreach ($m in @($grp.Invoke('Members'))) {
            try {
                $bytes = ([ADSI]$m).InvokeGet('objectSid')
                $sids += (New-Object System.Security.Principal.SecurityIdentifier($bytes, 0)).Value
            } catch { }
        }
    } catch { Write-SLLog "Could not enumerate Administrators: $($_.Exception.Message)" 'WARN' }
    return $sids
}

# --- sessions -------------------------------------------------------------

function ConvertFrom-SLIdle {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return 0 }
    $v = $Value.Trim()
    if ($v -eq 'none' -or $v -eq '.') { return 0 }
    if ($v -match '^(\d+)\+(\d+):(\d+)$') { return ([int]$Matches[1] * 1440) + ([int]$Matches[2] * 60) + [int]$Matches[3] }
    if ($v -match '^(\d+):(\d+)$')        { return ([int]$Matches[1] * 60) + [int]$Matches[2] }
    if ($v -match '^\d+$')                { return [int]$v }
    return 0
}

# quser's columns shift: disconnected sessions have no SESSIONNAME, and the current
# session is prefixed with '>'. ID is always numeric and STATE always a word, which
# lets the optional-sessionname group backtrack correctly.
function Get-SLSessions {
    $out = @()
    try { $raw = & quser.exe 2>$null } catch { return $out }
    if (-not $raw -or $raw.Count -lt 2) { return $out }
    foreach ($line in $raw[1..($raw.Count - 1)]) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $l = $line -replace '^\s*>', ' '
        if ($l -match '^\s*(?<user>\S+)\s+(?:(?<sess>\S+)\s+)?(?<id>\d+)\s+(?<state>\w+)\s+(?<idle>\S+)\s+(?<logon>.+)$') {
            $out += [pscustomobject]@{
                UserName    = $Matches['user']
                SessionName = $Matches['sess']
                SessionId   = [int]$Matches['id']
                State       = $Matches['state']
                IdleMinutes = ConvertFrom-SLIdle $Matches['idle']
            }
        }
    }
    return $out
}

# --- health -----------------------------------------------------------------

<#
    One definition of "is enforcement actually working", shared by the watchdog, the
    logon alert and Get-SLStatus. Returns an array of problem descriptions; empty
    means healthy.

    Every past outage would have been caught by one of these checks. What was missing
    was never detection - it was anyone looking.
#>
function Test-SLHealth {
    param([int]$StaleSeconds = 300)
    $problems = @()

    # 1. the code
    if (-not (Test-Path (Join-Path $script:DataDir 'bin\Enforce.ps1'))) {
        $problems += 'Enforce.ps1 is missing from the install directory'
    }

    # 2. the ledger - written every tick, so its age is the liveness signal
    if (-not (Test-Path $script:StatePath)) {
        $problems += 'ledger (state.json) does not exist - the engine has never run'
    } else {
        $age = [int]((Get-Date) - (Get-Item $script:StatePath).LastWriteTime).TotalSeconds
        if ($age -gt $StaleSeconds) {
            $h = [Math]::Floor($age / 3600); $m = [Math]::Floor(($age % 3600) / 60)
            $problems += "engine has not ticked for $(if ($h) { "${h}h ${m}m" } else { "${m}m" })"
        }
        # A ledger that will not parse is the 2026-11-28 failure: recoverable, but it
        # used to kill every tick for 32 days.
        try { [void]((Get-Content $script:StatePath -Raw -Encoding UTF8) | ConvertFrom-Json) }
        catch { $problems += 'ledger is corrupt and cannot be parsed' }
    }

    # 3. the task
    #
    # An UNELEVATED session cannot enumerate \SessionLimits\ at all, so a null result
    # there proves nothing - treating it as "missing" would make the logon alert fire
    # every single sign-in, and an alert that cries wolf is as useless as none. Ledger
    # staleness above catches a genuinely missing task within minutes anyway, and it is
    # readable unelevated thanks to the admin ACE.
    $wid      = [Security.Principal.WindowsIdentity]::GetCurrent()
    $elevated = (New-Object Security.Principal.WindowsPrincipal $wid).IsInRole(
                    [Security.Principal.WindowsBuiltInRole]::Administrator)

    $t = Get-ScheduledTask -TaskName 'Enforce' -TaskPath '\SessionLimits\' -ErrorAction SilentlyContinue
    if (-not $t) {
        if ($elevated) { $problems += 'the Enforce scheduled task is missing' }
    } else {
        if ($t.State -eq 'Disabled') { $problems += 'the Enforce scheduled task is DISABLED' }
        $i = Get-ScheduledTaskInfo -TaskName 'Enforce' -TaskPath '\SessionLimits\' -ErrorAction SilentlyContinue
        # 0x41303 = has not run yet (normal just after registration); 0 = success.
        if ($i -and $i.LastTaskResult -ne 0 -and $i.LastTaskResult -ne 267011) {
            $problems += ('the last Enforce run failed (0x{0:X8})' -f $i.LastTaskResult)
        }
    }

    # 4. policy - an engine that manages nobody looks alive and enforces nothing
    try {
        $cfg = Get-SLConfig
        $managed = @($cfg.users.Keys | Where-Object { -not ($cfg.users[$_].ContainsKey('enabled')) -or $cfg.users[$_].enabled })
        if ($managed.Count -eq 0) { $problems += 'no users are being enforced (config has none enabled)' }
    } catch { $problems += "config unreadable: $($_.Exception.Message)" }

    return $problems
}

<#
    Write to the Windows Application event log under source 'SessionLimits', so a
    failure leaves a durable record OUTSIDE this tool's own log - which has itself
    been deleted twice. Install.ps1 registers the source; without it this is a no-op
    rather than an error.
#>
function Write-SLEvent {
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('Information','Warning','Error')][string]$EntryType = 'Warning',
        [int]$EventId = 9001
    )
    try {
        if ([System.Diagnostics.EventLog]::SourceExists('SessionLimits')) {
            Write-EventLog -LogName Application -Source 'SessionLimits' `
                           -EntryType $EntryType -EventId $EventId -Message $Message -ErrorAction Stop
        }
    } catch { }
}

# --- scheduled task definition -------------------------------------------

<#
    The Enforce task's XML, shared by Install.ps1 and Watchdog.ps1 so the two can
    never drift apart.

    Built as explicit XML rather than via New-ScheduledTaskTrigger because
    -RepetitionDuration ([TimeSpan]::MaxValue) serializes to P99999999DT23H59M59S,
    which the scheduler rejects, and the cmdlet offers no way to express an OMITTED
    <Duration> - the documented way to say "repeat forever".

    A lone TimeTrigger with a start boundary years in the past is not reliably
    re-armed after a restart, so a BootTrigger restarts the repetition once per boot.
    There is deliberately NO LogonTrigger: its repetition has no duration, so every
    sign-in started another permanent cycle, the cycles stacked, and the tick ran
    several times a minute. MultipleInstancesPolicy=IgnoreNew does not prevent that -
    a tick lasts about a second, so firings never overlap, only repeat.
#>
function Get-SLEnforceTaskXml {
    param(
        [Parameter(Mandatory)][string]$InstallDir,
        [string]$PowerShellPath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    )
    $argLine = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$InstallDir\Enforce.ps1`""
    $escaped = [System.Security.SecurityElement]::Escape($argLine)
@"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>SessionLimits enforcement tick: accounting, warnings, logoff.</Description>
  </RegistrationInfo>
  <Triggers>
    <TimeTrigger>
      <StartBoundary>2020-01-01T00:00:00</StartBoundary>
      <Enabled>true</Enabled>
      <Repetition>
        <Interval>PT1M</Interval>
        <StopAtDurationEnd>false</StopAtDurationEnd>
      </Repetition>
    </TimeTrigger>
    <BootTrigger>
      <Enabled>true</Enabled>
      <Delay>PT30S</Delay>
      <Repetition>
        <Interval>PT1M</Interval>
        <StopAtDurationEnd>false</StopAtDurationEnd>
      </Repetition>
    </BootTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author">
      <UserId>S-1-5-18</UserId>
      <RunLevel>HighestAvailable</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <IdleSettings>
      <StopOnIdleEnd>false</StopOnIdleEnd>
      <RestartOnIdle>false</RestartOnIdle>
    </IdleSettings>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>false</Hidden>
    <RunOnlyIfIdle>false</RunOnlyIfIdle>
    <WakeToRun>false</WakeToRun>
    <ExecutionTimeLimit>PT2M</ExecutionTimeLimit>
    <Priority>7</Priority>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>$PowerShellPath</Command>
      <Arguments>$escaped</Arguments>
    </Exec>
  </Actions>
</Task>
"@
}

# --- time -----------------------------------------------------------------

<#
    Time source. Two properties matter:

      Utc   - monotonic-ish trust anchor. Changing the system clock needs
              SeSystemtimePrivilege (Administrators only), so a standard user
              cannot move this. Used for tamper detection and day-reset rate
              limiting.
      Local - what curfew and the day boundary are evaluated against. Derived
              from Utc plus a PINNED timezone from config, NOT the system
              timezone, because SeTimeZonePrivilege is granted to Users by
              default: a standard user can change the system timezone and shift
              local time by up to 26 hours.
#>
function Get-SLNow {
    param([string]$TimeZoneId)
    $utc = [datetime]::UtcNow
    if (-not [string]::IsNullOrWhiteSpace($TimeZoneId)) {
        try {
            $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById($TimeZoneId)
            return [pscustomobject]@{ Utc = $utc; Local = [System.TimeZoneInfo]::ConvertTimeFromUtc($utc, $tz); Pinned = $true }
        } catch {
            Write-SLLog "Unknown timeZoneId '$TimeZoneId'; falling back to system timezone" 'WARN'
        }
    }
    [pscustomobject]@{ Utc = $utc; Local = $utc.ToLocalTime(); Pinned = $false }
}

# The "logical day" rolls at DayResetHour, not midnight, so a session running past
# midnight doesn't silently get a fresh allowance.
function Get-SLLogicalDay {
    param([int]$DayResetHour = 4, [datetime]$Now = (Get-Date))
    $logical = $Now.AddHours(-$DayResetHour)
    [pscustomobject]@{
        Key = $logical.ToString('yyyy-MM-dd')
        Dow = $script:DowKeys[[int]$logical.DayOfWeek]
        Ref = $logical
    }
}

# Returns minutes remaining in the curfew window, or -1 if currently outside it.
# Windows may wrap past midnight (e.g. "20:00-02:00").
function Get-SLCurfewRemaining {
    param([string]$Window, [datetime]$Now = (Get-Date))
    if ([string]::IsNullOrWhiteSpace($Window) -or $Window -eq '24h') { return [int]::MaxValue }
    if ($Window -notmatch '^(\d{1,2}):(\d{2})\s*-\s*(\d{1,2}):(\d{2})$') { return [int]::MaxValue }
    $startMin = ([int]$Matches[1] * 60) + [int]$Matches[2]
    $endMin   = ([int]$Matches[3] * 60) + [int]$Matches[4]
    $nowMin   = ($Now.Hour * 60) + $Now.Minute
    if ($startMin -le $endMin) {
        if ($nowMin -lt $startMin -or $nowMin -ge $endMin) { return -1 }
        return $endMin - $nowMin
    }
    # wrapping window
    if ($nowMin -ge $startMin) { return (1440 - $nowMin) + $endMin }
    if ($nowMin -lt $endMin)   { return $endMin - $nowMin }
    return -1
}

Export-ModuleMember -Function Get-SLPaths, Write-SLLog, ConvertTo-SLHashtable, Read-SLJson,
    Write-SLJson, Get-SLConfig, Set-SLConfig, Get-SLState, Set-SLState, Resolve-SLSid,
    Get-SLAdminSids, ConvertFrom-SLIdle, Get-SLSessions, Get-SLLogicalDay, Get-SLCurfewRemaining,
    Get-SLNow, Get-SLEnforceTaskXml, Test-SLHealth, Write-SLEvent
