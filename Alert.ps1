#Requires -Version 5.1
<#
    Alert.ps1 - tells the administrator when enforcement has stopped.

    WHY
    Every outage so far was detectable the whole time it was happening. The ledger
    timestamp, the task state and the logs all said so. What was missing was any path
    from "the system knows" to "a human knows":
      2026-08-24  43h   noticed by chance
      2026-09-04  52h   noticed by chance
      2026-11-21   8h   noticed by chance
      2026-11-27  ~6d   noticed by chance
      2026-11-28  32d   noticed only because curfew visibly did not happen
    A watchdog that repairs silently and a dashboard nobody opens are not detection.

    HOW IT RUNS
    Two ways, both credential-free and offline:
      * at each sign-in of the admin account (scheduled task, interactive principal)
      * on demand: run it any time to get a straight answer
    The watchdog additionally messages any live admin session and writes the
    Application event log when a repair keeps failing.

    It is SILENT when healthy. An alert that cries wolf gets ignored, which is the
    same failure mode as no alert at all.
#>
[CmdletBinding()]
param(
    [switch]$Quiet,            # no dialog; exit code only (0 healthy, 1 problems)
    [int]$StaleSeconds = 300
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

$bin = 'C:\ProgramData\SessionLimits\bin'
$core = Join-Path $bin 'SessionLimits.Core.psm1'

# If the module itself is gone, that IS the alert - do not fail quietly.
if (-not (Test-Path $core)) {
    $problems = @('SessionLimits is not installed - bin\SessionLimits.Core.psm1 is missing')
} else {
    Import-Module $core -Force
    $problems = @(Test-SLHealth -StaleSeconds $StaleSeconds)
}

if ($problems.Count -eq 0) {
    if (-not $Quiet) { Write-Host '  SessionLimits: enforcement is running normally.' -ForegroundColor Green }
    exit 0
}

$body = "Screen-time enforcement for this PC is NOT working.`n`n" +
        (($problems | ForEach-Object { "  - $_" }) -join "`n") +
        "`n`nNobody is being limited while this is true." +
        "`n`nTo fix:  C:\Users\revit\SessionLimits\Install.cmd -SyncLogonHours"

Write-Host $body -ForegroundColor Red

if (-not $Quiet) {
    try {
        Add-Type -AssemblyName System.Windows.Forms
        [void][System.Windows.Forms.MessageBox]::Show(
            $body, 'SessionLimits - ENFORCEMENT STOPPED',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error)
    } catch {
        # No desktop (e.g. invoked from a service context) - fall back to a console beep.
        try { [System.Console]::Beep(880, 600) } catch { }
    }
}
exit 1
