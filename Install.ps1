#Requires -Version 5.1
<#
    Install.ps1 - run ONCE from an elevated PowerShell.

        .\Install.ps1                     install / upgrade
        .\Install.ps1 -SyncLogonHours     also write curfew into `net user /times`
        .\Install.ps1 -Uninstall          remove tasks and program files (keeps data)

    Everything privileged happens here: ACLs and task registration. The enforcement
    scripts themselves assume this has already run.
#>
[CmdletBinding()]
param([switch]$Uninstall, [switch]$SyncLogonHours)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$DataDir    = 'C:\ProgramData\SessionLimits'
# Code lives under ProgramData, NOT Program Files. C:\Program Files\SessionLimits was
# silently deleted across a reboot three times (2026-08-24, 2026-09-04), taking
# enforcement down for 43h and 52h respectively. Cause never identified - Defender,
# Windows Update, pending-rename deletes, and the uninstall path were all ruled out.
# ProgramData survived every incident intact. ACLs below give this the same
# standard-user protection Program Files provided (read+execute, no write).
$InstallDir = Join-Path $DataDir 'bin'
$PublicDir  = Join-Path $DataDir 'public'
$Src        = $PSScriptRoot

$id = [Security.Principal.WindowsIdentity]::GetCurrent()
if (-not (New-Object Security.Principal.WindowsPrincipal $id).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this from an elevated PowerShell (Run as administrator).'
}

# PowerShell 5.1 wraps a native command's stderr in ErrorRecords, which under
# $ErrorActionPreference='Stop' are TERMINATING. Any console tool that writes a warning
# to stderr would abort the install. Run them with the preference relaxed instead.
function Invoke-SLNative {
    param([Parameter(Mandatory)][string]$File, [Parameter(ValueFromRemainingArguments)][string[]]$Arguments)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & $File @Arguments 2>&1 | Out-Null; return $LASTEXITCODE }
    catch { return -1 }
    finally { $ErrorActionPreference = $prev }
}

# Uses the ScheduledTasks cmdlets, NOT schtasks.exe. Redirecting a native command's
# stderr in PowerShell 5.1 wraps each line in an ErrorRecord, which under
# $ErrorActionPreference='Stop' terminates the whole script - so a failed delete of an
# already-missing task used to abort the install midway, after tasks were removed but
# before they were recreated.
function Remove-SLTasks {
    $existing = @(Get-ScheduledTask -TaskPath '\SessionLimits\*' -ErrorAction SilentlyContinue)
    if (-not $existing) { $existing = @(Get-ScheduledTask -TaskPath '\SessionLimits\' -ErrorAction SilentlyContinue) }
    foreach ($t in $existing) {
        try {
            Unregister-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -Confirm:$false -ErrorAction Stop
            Write-Host "  removed task $($t.TaskPath)$($t.TaskName)" -ForegroundColor DarkGray
        } catch {
            # Best-effort cleanup: a task that cannot be removed must not stop the install.
            Write-Host "  could not remove $($t.TaskName): $($_.Exception.Message)" -ForegroundColor DarkYellow
        }
    }
}

if ($Uninstall) {
    Write-Host "`nUninstalling SessionLimits..." -ForegroundColor Cyan
    Remove-SLTasks
    if (Test-Path $InstallDir) { Remove-Item $InstallDir -Recurse -Force }
    Write-Host "  removed $InstallDir" -ForegroundColor DarkGray

    $ModDir = Join-Path $env:ProgramFiles 'WindowsPowerShell\Modules\SessionLimits'
    if (Test-Path $ModDir) { Remove-Item $ModDir -Recurse -Force; Write-Host "  removed $ModDir" -ForegroundColor DarkGray }

    foreach ($d in @([Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('CommonDesktopDirectory'))) {
        $lnk = Join-Path $d 'SessionLimits Admin.lnk'
        if (Test-Path $lnk) { Remove-Item $lnk -Force; Write-Host "  removed $lnk" -ForegroundColor DarkGray }
    }

    $mp = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    if ($mp -like "*$InstallDir*") {
        $clean = ($mp -split ';' | Where-Object { $_ -and $_.TrimEnd('\') -ne $InstallDir.TrimEnd('\') }) -join ';'
        [Environment]::SetEnvironmentVariable('Path', $clean, 'Machine')
        Write-Host '  removed from PATH' -ForegroundColor DarkGray
    }
    Write-Host "`nData left in place at $DataDir (config, ledger, log)." -ForegroundColor Yellow
    Write-Host "Logon hours, if you synced them, are still set. Clear with:" -ForegroundColor Yellow
    Write-Host '  net user <name> /times:all' -ForegroundColor Gray
    return
}

Write-Host "`nInstalling SessionLimits..." -ForegroundColor Cyan

# --- 1. files -------------------------------------------------------------
foreach ($d in @($InstallDir, $DataDir, $PublicDir)) {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}
foreach ($f in @('SessionLimits.Core.psm1','SessionLimits.Admin.psm1','SessionLimits.psd1','Enforce.ps1','Notify.ps1','MyTime.ps1','sl.cmd','New-SLShortcut.ps1','Alert.ps1')) {
    Copy-Item (Join-Path $Src $f) -Destination $InstallDir -Force
}
Write-Host "  code -> $InstallDir" -ForegroundColor DarkGray

# Also publish to a PSModulePath location so PowerShell AUTO-LOADS the module on
# first use of any exported command - no Import-Module, no wrapper. This only
# works if execution policy permits script modules; checked at the end.
$ModDir = Join-Path $env:ProgramFiles 'WindowsPowerShell\Modules\SessionLimits'
if (-not (Test-Path $ModDir)) { New-Item -ItemType Directory -Path $ModDir -Force | Out-Null }
foreach ($f in @('SessionLimits.psd1','SessionLimits.Admin.psm1','SessionLimits.Core.psm1')) {
    Copy-Item (Join-Path $Src $f) -Destination $ModDir -Force
}
Write-Host "  module -> $ModDir (auto-load)" -ForegroundColor DarkGray

# The watchdog and a pristine payload live HERE, not under ProgramData or
# Program Files\SessionLimits, because this directory is the only one that has
# survived all five deletions (2026-08-24, 09-04, 11-21, 11-27).
Copy-Item (Join-Path $Src 'Watchdog.ps1') -Destination $ModDir -Force
$PayloadDir = Join-Path $ModDir 'payload'
if (-not (Test-Path $PayloadDir)) { New-Item -ItemType Directory -Path $PayloadDir -Force | Out-Null }
foreach ($f in @('SessionLimits.Core.psm1','SessionLimits.Admin.psm1','SessionLimits.psd1',
                 'Enforce.ps1','Notify.ps1','MyTime.ps1','sl.cmd','New-SLShortcut.ps1',
                 'Alert.ps1','config.default.json')) {
    Copy-Item (Join-Path $Src $f) -Destination $PayloadDir -Force
}
Write-Host "  watchdog + payload -> $ModDir" -ForegroundColor DarkGray

# Event-log source, so a failure is recorded OUTSIDE this tool's own log - which has
# itself been deleted twice. Registering a source needs admin, hence doing it here.
try {
    if (-not [System.Diagnostics.EventLog]::SourceExists('SessionLimits')) {
        New-EventLog -LogName Application -Source 'SessionLimits' -ErrorAction Stop
        Write-Host '  event log source "SessionLimits" registered' -ForegroundColor DarkGray
    } else {
        Write-Host '  event log source already registered' -ForegroundColor DarkGray
    }
} catch { Write-Host "  could not register event source: $($_.Exception.Message)" -ForegroundColor Yellow }

# Put sl.cmd on PATH so `sl <command>` works from any shell, including cmd.exe.
$machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
if ($machinePath -notlike "*$InstallDir*") {
    [Environment]::SetEnvironmentVariable('Path', ($machinePath.TrimEnd(';') + ';' + $InstallDir), 'Machine')
    Write-Host "  PATH += $InstallDir  (new shells only)" -ForegroundColor DarkGray
} else {
    Write-Host '  PATH already contains the install dir' -ForegroundColor DarkGray
}

$cfgPath = Join-Path $DataDir 'config.json'
if (-not (Test-Path $cfgPath)) {
    Copy-Item (Join-Path $Src 'config.default.json') -Destination $cfgPath -Force
    Write-Host "  seeded $cfgPath" -ForegroundColor DarkGray
} else {
    Write-Host "  kept existing $cfgPath" -ForegroundColor DarkGray
}

# Pin the timezone. Users hold SeTimeZonePrivilege by default, so evaluating curfew
# against the *system* timezone would let a standard user shift local time at will.
$cfgObj = Get-Content $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
$sysTz  = [System.TimeZoneInfo]::Local.Id
if (-not ($cfgObj.PSObject.Properties.Name -contains 'timeZoneId') -or -not $cfgObj.timeZoneId) {
    $cfgObj | Add-Member -NotePropertyName timeZoneId -NotePropertyValue $sysTz -Force
    ($cfgObj | ConvertTo-Json -Depth 10) | Set-Content $cfgPath -Encoding UTF8
    Write-Host "  pinned timeZoneId -> $sysTz" -ForegroundColor DarkGray
} elseif ($cfgObj.timeZoneId -ne $sysTz) {
    Write-Host "  NOTE: config pins '$($cfgObj.timeZoneId)' but system is '$sysTz'" -ForegroundColor Yellow
    Write-Host "        Policy follows the pinned zone. Edit config.json if you actually moved." -ForegroundColor Yellow
} else {
    Write-Host "  timeZoneId pinned to $($cfgObj.timeZoneId)" -ForegroundColor DarkGray
}

# --- 2. ACLs --------------------------------------------------------------
# Well-known SIDs, not names: group names are renameable and localized.
#   S-1-5-18 SYSTEM | S-1-5-32-544 Administrators | S-1-5-32-545 Users | S-1-5-11 Authenticated Users
Invoke-SLNative icacls.exe $DataDir /inheritance:d | Out-Null
Invoke-SLNative icacls.exe $DataDir /remove:g '*S-1-5-32-545' '*S-1-5-11' | Out-Null
Invoke-SLNative icacls.exe $DataDir /grant '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
# public/ is the one readable window: status + warning payloads, no policy.
Invoke-SLNative icacls.exe $PublicDir /grant '*S-1-5-32-545:(OI)(CI)RX' | Out-Null
# bin/ must be read+execute for standard users: Notify.ps1 and MyTime.ps1 run AS the
# restricted user. Read+execute only - no write - matching what Program Files gave.
Invoke-SLNative icacls.exe $InstallDir /grant '*S-1-5-32-545:(OI)(CI)RX' | Out-Null
# Explicit ACE for the installing administrator. Administrators-group ACEs do nothing
# for an UNELEVATED admin shell (the group is deny-only in a filtered token), so
# without this the admin cannot even stat the ledger to check whether enforcement is
# alive - which silently broke the staleness canary. rahul is unaffected.
Invoke-SLNative icacls.exe $DataDir /grant "$($env:USERDOMAIN)\$($env:USERNAME):(OI)(CI)F" | Out-Null
Write-Host '  ACLs set (config/ledger admin-only; bin+public read-only for users)' -ForegroundColor DarkGray

# --- 3. tasks -------------------------------------------------------------
Remove-SLTasks

$ps = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"

# Task A - the enforcement brain.
# NOT schtasks.exe: its /tr value mangles embedded quotes, so "C:\Program Files\..."
# splits on the space and the task silently fails to register.
$enfArgs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$InstallDir\Enforce.ps1`""

# XML comes from Get-SLEnforceTaskXml in the Core module, shared with Watchdog.ps1,
# so the installer and the self-repair path can never register different tasks.
Import-Module (Join-Path $Src 'SessionLimits.Core.psm1') -Force
$enfXml = Get-SLEnforceTaskXml -InstallDir $InstallDir -PowerShellPath $ps
try {
    Register-ScheduledTask -TaskName 'Enforce' -TaskPath '\SessionLimits\' -Xml $enfXml -Force -ErrorAction Stop | Out-Null
    Write-Host '  task SessionLimits\Enforce (SYSTEM, every 1 min)' -ForegroundColor DarkGray
} catch {
    Write-Host "  ERROR: could not create Enforce task: $($_.Exception.Message)" -ForegroundColor Red
}

# Task C - the watchdog. Runs from the module directory (the only location that has
# survived every deletion) and repairs a missing/disabled Enforce task or a wiped
# install. 5-minute interval: frequent enough that an outage is minutes rather than
# days, infrequent enough to be invisible.
$wdArgs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$ModDir\Watchdog.ps1`""
$wdXml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>SessionLimits watchdog: restores enforcement if files or task are removed.</Description>
  </RegistrationInfo>
  <Triggers>
    <TimeTrigger>
      <StartBoundary>2020-01-01T00:00:00</StartBoundary>
      <Enabled>true</Enabled>
      <Repetition>
        <Interval>PT5M</Interval>
        <StopAtDurationEnd>false</StopAtDurationEnd>
      </Repetition>
    </TimeTrigger>
    <BootTrigger>
      <Enabled>true</Enabled>
      <Delay>PT1M</Delay>
      <Repetition>
        <Interval>PT5M</Interval>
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
    <ExecutionTimeLimit>PT3M</ExecutionTimeLimit>
    <Priority>7</Priority>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>$ps</Command>
      <Arguments>$([System.Security.SecurityElement]::Escape($wdArgs))</Arguments>
    </Exec>
  </Actions>
</Task>
"@
try {
    Register-ScheduledTask -TaskName 'Watchdog' -TaskPath '\SessionLimits\' -Xml $wdXml -Force -ErrorAction Stop | Out-Null
    Write-Host '  task SessionLimits\Watchdog (SYSTEM, every 5 min, self-repair)' -ForegroundColor DarkGray
} catch {
    Write-Host "  ERROR: could not create Watchdog task: $($_.Exception.Message)" -ForegroundColor Red
}

# Task D - the alert. Runs AT SIGN-IN as the administrator and shows a dialog only if
# enforcement is broken. This is the missing link in every outage so far: the system
# always knew, but nothing told a human. Runs in the admin's own session because a
# SYSTEM task in session 0 has no desktop to show a dialog on.
$alertArgs = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$InstallDir\Alert.ps1`""
try {
    $aAct  = New-ScheduledTaskAction -Execute $ps -Argument $alertArgs
    $aPrin = New-ScheduledTaskPrincipal -UserId "$($env:USERDOMAIN)\$($env:USERNAME)" -LogonType Interactive
    $aSet  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                 -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -MultipleInstances IgnoreNew
    # Delayed so it runs after the desktop and the engine have settled, otherwise a
    # cold boot reports a stale ledger that is about to be written anyway.
    $aTrg  = New-ScheduledTaskTrigger -AtLogOn -User "$($env:USERDOMAIN)\$($env:USERNAME)"
    $aTrg.Delay = 'PT3M'
    Register-ScheduledTask -TaskName 'Alert' -TaskPath '\SessionLimits\' `
        -Action $aAct -Principal $aPrin -Settings $aSet -Trigger $aTrg -Force -ErrorAction Stop | Out-Null
    Write-Host "  task SessionLimits\Alert (at $($env:USERNAME) sign-in, 3 min delay)" -ForegroundColor DarkGray
} catch {
    Write-Host "  ERROR: could not create Alert task: $($_.Exception.Message)" -ForegroundColor Red
}

$cfg = Get-Content $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
$notifyArgs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$InstallDir\Notify.ps1`""
foreach ($name in $cfg.users.PSObject.Properties.Name) {
    # The notifier must run INSIDE the user's session: session 0 has no audio endpoint
    # and no desktop, so a SYSTEM task can neither play a sound nor draw the overlay.
    #
    # Register-ScheduledTask with LogonType Interactive binds the task to that user
    # without needing their password. `schtasks /ru <user> /it` often prompts for one,
    # which fails in a non-interactive install - so that is the fallback, not the default.
    $ok = $false
    try {
        $act  = New-ScheduledTaskAction -Execute $ps -Argument $notifyArgs
        $prin = New-ScheduledTaskPrincipal -UserId $name -LogonType Interactive
        $set  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                    -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -MultipleInstances IgnoreNew
        Register-ScheduledTask -TaskName "Notify-$name" -TaskPath '\SessionLimits\' `
            -Action $act -Principal $prin -Settings $set -Force -ErrorAction Stop | Out-Null
        $ok = $true
        Write-Host "  task SessionLimits\Notify-$name (as $name, interactive)" -ForegroundColor DarkGray
    } catch {
        Write-Host "  Register-ScheduledTask failed for ${name}: $($_.Exception.Message)" -ForegroundColor DarkYellow
        Write-Host '  falling back to schtasks...' -ForegroundColor DarkYellow
        $rc = Invoke-SLNative schtasks.exe /create /tn "SessionLimits\Notify-$name" `
            /tr "`"$ps`" $notifyArgs" /sc ONCE /st 00:00 /sd 01/01/2020 /ru $name /it /f
        $ok = ($rc -eq 0)
        if ($ok) { Write-Host "  task SessionLimits\Notify-$name (schtasks fallback)" -ForegroundColor DarkGray }
    }
    if (-not $ok) {
        Write-Host "  WARNING: no Notify task for $name." -ForegroundColor Yellow
        Write-Host '           Warnings degrade to msg.exe only - no sound, no overlay.' -ForegroundColor Yellow
    }
}

# --- 4. optional logon-hours backstop -------------------------------------
if ($SyncLogonHours) {
    $map = @{ Mon='M'; Tue='T'; Wed='W'; Thu='Th'; Fri='F'; Sat='Sa'; Sun='Su' }
    foreach ($name in $cfg.users.PSObject.Properties.Name) {
        $parts = @()
        foreach ($d in @('Mon','Tue','Wed','Thu','Fri','Sat','Sun')) {
            $w = $cfg.users.$name.curfew.$d
            if ($w -match '^(\d{1,2}):(\d{2})\s*-\s*(\d{1,2}):(\d{2})$') {
                # Logon hours are hour-granular. Widen (floor start, ceil end) so this
                # backstop never blocks something the real policy allows.
                $sh = [int]$Matches[1]
                $eh = [int]$Matches[3]; if ([int]$Matches[4] -gt 0) { $eh++ }
                if ($eh -ge 24) { $eh = 24 }
                $parts += "$($map[$d]),$('{0:00}' -f $sh):00-$('{0:00}' -f $eh):00"
            }
        }
        if ($parts.Count) {
            Invoke-SLNative net.exe user $name "/times:$($parts -join ';')" | Out-Null
            Write-Host "  logon hours for $name -> $($parts -join ';')" -ForegroundColor DarkGray
        }
    }
}

# --- 5. verify, rather than assume ---------------------------------------
Write-Host "`nVerifying registered tasks:" -ForegroundColor Cyan
$reg = @(Get-ScheduledTask -TaskPath '\SessionLimits\' -ErrorAction SilentlyContinue)
if ($reg.Count -eq 0) {
    Write-Host '  NONE FOUND - enforcement will NOT run.' -ForegroundColor Red
} else {
    foreach ($t in $reg) {
        # Not all trigger types expose Repetition, and StrictMode makes a missing
        # property terminating - so probe before reading.
        $rep = 'on-demand'
        try {
            $iv = @($t.Triggers | ForEach-Object {
                if (($_.PSObject.Properties.Name -contains 'Repetition') -and $_.Repetition) { $_.Repetition.Interval }
            } | Where-Object { $_ })
            if ($iv.Count) { $rep = ($iv -join ',') }
        } catch { $rep = '?' }

        $who = 'n/a'
        try { if ($t.Principal) { $who = $t.Principal.UserId } } catch { }

        Write-Host ("  {0,-16} state={1,-10} as={2,-12} repeat={3}" -f `
            $t.TaskName, $t.State, $who, $rep) -ForegroundColor Gray
    }
}
if (-not ($reg | Where-Object { $_.TaskName -eq 'Enforce' })) {
    Write-Host "`n  *** Enforce task missing - nothing will be counted or enforced. ***" -ForegroundColor Red
    Write-Host '  Fix this before relying on SessionLimits.' -ForegroundColor Red
}

Write-Host "`nInstalled.`n" -ForegroundColor Green

# Auto-loading only works if script modules are allowed to run at all.
$effective = Get-ExecutionPolicy
if ($effective -in @('Restricted','AllSigned')) {
    Write-Host "Execution policy is '$effective', which blocks module auto-loading." -ForegroundColor Yellow
    Write-Host 'Commands will only work through sl.cmd until you run (once):' -ForegroundColor Yellow
    Write-Host '  Set-ExecutionPolicy -Scope LocalMachine -ExecutionPolicy RemoteSigned' -ForegroundColor Gray
    Write-Host '  (allows local scripts, still blocks unsigned ones from the internet)' -ForegroundColor DarkGray
} else {
    Write-Host "Execution policy is '$effective' - commands auto-load. In any ELEVATED prompt:" -ForegroundColor Cyan
    Write-Host '  Get-SLStatus' -ForegroundColor Gray
    Write-Host '  Grant-SLBonus -User <name> -Minutes 30' -ForegroundColor Gray
    Write-Host '  sl-help' -ForegroundColor Gray
}

# Desktop shortcut: elevated console, status shown, prompt left open.
try {
    & (Join-Path $InstallDir 'New-SLShortcut.ps1') -InstallDir $InstallDir
} catch {
    Write-Host "  could not create desktop shortcut: $($_.Exception.Message)" -ForegroundColor Yellow
}

Write-Host "`nOr from any shell, elevated or not:" -ForegroundColor Cyan
Write-Host '  sl                 interactive console' -ForegroundColor Gray
Write-Host '  sl Get-SLStatus    run one command' -ForegroundColor Gray
Write-Host '  (open a NEW shell first - PATH was just updated)' -ForegroundColor DarkGray
Write-Host "`nRecommended first step - observe before enforcing:" -ForegroundColor Cyan
Write-Host '  Disable-SLUser -User rahul     # accounting keeps running, nobody gets logged off' -ForegroundColor Gray
Write-Host "`nLog:" -ForegroundColor Cyan
Write-Host "  Get-Content '$DataDir\sessionlimits.log' -Tail 20" -ForegroundColor Gray
Write-Host ''
