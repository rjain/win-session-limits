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

function Get-SLState {
    $s = Read-SLJson -Path $script:StatePath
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
    Get-SLNow
