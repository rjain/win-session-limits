#Requires -Version 5.1
<#
    Watchdog.ps1 - detects and repairs a broken SessionLimits install.

    WHY THIS EXISTS
    Enforcement has gone down five times without anyone noticing for 8-52 hours:
      2026-08-24  C:\Program Files\SessionLimits deleted
      2026-09-04  deleted again, across a reboot
      2026-11-21  the Enforce task switched to Disabled
      2026-11-27  C:\ProgramData\SessionLimits AND the source tree deleted
    Each required administrator rights; none was explained by Defender, Windows
    Update, pending-rename deletes or the uninstaller.

    WHERE IT LIVES - and why
    In the PowerShell module directory, which has survived every single incident,
    unlike Program Files\SessionLimits, ProgramData\SessionLimits and the source
    tree. It keeps a pristine payload beside it, plus a rolling backup of the live
    config, so a repair restores the real policy rather than the repo's empty default.

    WHAT IT CANNOT DO
    Stop an administrator. Anyone who can delete the install can delete this too.
    What it buys is time-to-recovery: a silent multi-day outage becomes a repair
    within one watchdog interval, with a durable record in the module directory of
    exactly what was broken and when.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

$ModDir    = Join-Path $env:ProgramFiles 'WindowsPowerShell\Modules\SessionLimits'
$Payload   = Join-Path $ModDir 'payload'
$CfgBackup = Join-Path $ModDir 'config.backup.json'
$WdLog     = Join-Path $ModDir 'watchdog.log'

$DataDir   = 'C:\ProgramData\SessionLimits'
$BinDir    = Join-Path $DataDir 'bin'
$PublicDir = Join-Path $DataDir 'public'
$CfgPath   = Join-Path $DataDir 'config.json'
$StatePath = Join-Path $DataDir 'state.json'

$StaleSeconds = 420   # ledger older than this with everything else healthy = suspect

function WLog {
    param([string]$Message, [ValidateSet('INFO','WARN','ERROR')][string]$Level = 'INFO')
    try {
        Add-Content -Path $WdLog -Encoding UTF8 -Value ('{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message)
        $fi = Get-Item $WdLog -ErrorAction SilentlyContinue
        if ($fi -and $fi.Length -gt 1MB) {
            Set-Content -Path $WdLog -Value (Get-Content $WdLog -Tail 1500) -Encoding UTF8
        }
    } catch { }
}

# Native tools write to stderr; under some preferences that is terminating. Never let
# a console tool's chatter abort a repair.
function Invoke-Native {
    param([string]$File, [string[]]$Arguments)
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { & $File @Arguments 2>&1 | Out-Null; return $LASTEXITCODE }
    catch { return -1 } finally { $ErrorActionPreference = $prev }
}

function Repair-SLAcl {
    Invoke-Native icacls.exe @($DataDir,'/inheritance:d') | Out-Null
    Invoke-Native icacls.exe @($DataDir,'/grant','*S-1-5-18:(OI)(CI)F','*S-1-5-32-544:(OI)(CI)F') | Out-Null
    Invoke-Native icacls.exe @($DataDir,'/remove:g','*S-1-5-32-545','*S-1-5-11') | Out-Null
    # bin and public must stay readable: Notify.ps1 and MyTime.ps1 run AS the
    # restricted user, so they need read+execute (never write).
    Invoke-Native icacls.exe @($BinDir,'/grant','*S-1-5-32-545:(OI)(CI)RX') | Out-Null
    Invoke-Native icacls.exe @($PublicDir,'/grant','*S-1-5-32-545:(OI)(CI)RX') | Out-Null
}

$repairs = @()

# Import Core early, preferring the installed copy but falling back to the payload,
# so escalation helpers are available even when bin/ has been wiped.
foreach ($c in @((Join-Path $BinDir 'SessionLimits.Core.psm1'), (Join-Path $Payload 'SessionLimits.Core.psm1'))) {
    if (Test-Path $c) { Import-Module $c -Force -ErrorAction SilentlyContinue; break }
}

try {
    if (-not (Test-Path $Payload)) { WLog "payload missing at $Payload - cannot repair" 'ERROR'; exit 1 }

    # ---- 1. files ---------------------------------------------------------
    if (-not (Test-Path (Join-Path $BinDir 'Enforce.ps1'))) {
        $repairs += 'bin/Enforce.ps1 missing'
        foreach ($d in @($DataDir, $BinDir, $PublicDir)) {
            if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
        }
        foreach ($f in @('SessionLimits.Core.psm1','SessionLimits.Admin.psm1','SessionLimits.psd1',
                         'Enforce.ps1','Notify.ps1','MyTime.ps1','sl.cmd','New-SLShortcut.ps1')) {
            $sp = Join-Path $Payload $f
            if (Test-Path $sp) { Copy-Item $sp -Destination $BinDir -Force }
        }
        Repair-SLAcl
    }

    # ---- 2. config --------------------------------------------------------
    # Restore the BACKED-UP config, not the repo default: the shipped default has an
    # empty user list, so seeding it would leave the engine running with nobody
    # managed - enforcement that looks alive and enforces nothing.
    if (-not (Test-Path $CfgPath)) {
        if (Test-Path $CfgBackup) {
            Copy-Item $CfgBackup -Destination $CfgPath -Force
            $repairs += 'config.json restored from backup'
        } elseif (Test-Path (Join-Path $Payload 'config.default.json')) {
            Copy-Item (Join-Path $Payload 'config.default.json') -Destination $CfgPath -Force
            $repairs += 'config.json seeded from default (NO MANAGED USERS - policy must be re-added)'
        }
        Repair-SLAcl
    }

    # ---- 3. the Enforce task ---------------------------------------------
    Import-Module (Join-Path $BinDir 'SessionLimits.Core.psm1') -Force -ErrorAction SilentlyContinue
    $task = Get-ScheduledTask -TaskName 'Enforce' -TaskPath '\SessionLimits\' -ErrorAction SilentlyContinue

    if (-not $task) {
        $repairs += 'Enforce task missing'
        try {
            $xml = Get-SLEnforceTaskXml -InstallDir $BinDir
            Register-ScheduledTask -TaskName 'Enforce' -TaskPath '\SessionLimits\' -Xml $xml -Force -ErrorAction Stop | Out-Null
        } catch { WLog "could not register Enforce: $($_.Exception.Message)" 'ERROR' }
    } elseif ($task.State -eq 'Disabled') {
        $repairs += 'Enforce task was Disabled'
        try { Enable-ScheduledTask -TaskName 'Enforce' -TaskPath '\SessionLimits\' -ErrorAction Stop | Out-Null }
        catch { WLog "could not enable Enforce: $($_.Exception.Message)" 'ERROR' }
    }

    # ---- 4. liveness ------------------------------------------------------
    # Only meaningful once files and task are sound; otherwise the staleness is just
    # a symptom of what we already repaired above.
    if ($repairs.Count -eq 0) {
        if (-not (Test-Path $StatePath)) {
            $repairs += 'ledger absent despite healthy files and task'
            try { Start-ScheduledTask -TaskName 'Enforce' -TaskPath '\SessionLimits\' -ErrorAction Stop } catch { }
        } else {
            $age = [int]((Get-Date) - (Get-Item $StatePath).LastWriteTime).TotalSeconds
            if ($age -gt $StaleSeconds) {
                # A stale ledger that Enforce cannot parse will never un-stale itself:
                # restarting the task just reproduces the exception. On 2026-11-28 a
                # NUL-filled state.json put this branch into a 32-day loop, logging
                # "REPAIRED" 1,245 times while repairing nothing. Check readability and
                # quarantine the file, so the next tick starts from a clean ledger.
                $parseable = $false
                try { [void]((Get-Content $StatePath -Raw -Encoding UTF8) | ConvertFrom-Json); $parseable = $true } catch { }
                if (-not $parseable) {
                    $bad = "$StatePath.corrupt-$(Get-Date -Format 'yyyyMMddHHmmss')"
                    try { Move-Item -Path $StatePath -Destination $bad -Force; $repairs += "ledger CORRUPT, quarantined to $bad" }
                    catch { $repairs += 'ledger corrupt and could not be quarantined' }
                } else {
                    $repairs += "ledger stale by ${age}s"
                }
                try { Start-ScheduledTask -TaskName 'Enforce' -TaskPath '\SessionLimits\' -ErrorAction Stop } catch { }
            }
        }
    }

    # ---- 5. keep the config backup current -------------------------------
    # Only while healthy, so a wiped-and-reseeded config can never overwrite a good
    # backup with an empty one.
    if ($repairs.Count -eq 0 -and (Test-Path $CfgPath)) {
        try {
            # Compare FILE HASHES and copy bytes verbatim.
            #
            # The first version read with Get-Content -Raw and wrote with Set-Content.
            # Set-Content re-encodes (BOM, line endings), so the next read never matched
            # what had just been written - the backup was rewritten and logged on every
            # single run, burying real repair entries in noise. A watchdog log you have
            # to filter is a broken alarm.
            $live = Get-Content $CfgPath -Raw -Encoding UTF8
            if ($live -match '"users"\s*:\s*\{\s*"') {     # has at least one managed user
                $liveHash = (Get-FileHash -Path $CfgPath -Algorithm SHA256).Hash
                $prevHash = ''
                if (Test-Path $CfgBackup) { $prevHash = (Get-FileHash -Path $CfgBackup -Algorithm SHA256).Hash }
                if ($liveHash -ne $prevHash) {
                    Copy-Item -Path $CfgPath -Destination $CfgBackup -Force   # byte-for-byte
                    WLog 'config backup updated'
                }
            }
        } catch { }
    }

    # Rate-limit identical consecutive repairs. A repair that keeps recurring is a
    # repair that is NOT working, and logging it every few minutes buries everything
    # else - this log produced 1,245 near-identical lines in December. Log the first
    # occurrence, then every 60th (roughly every 2-3 hours) with the running count, so
    # persistence is still visible without drowning real events.
    if ($repairs.Count -gt 0) {
        $sig      = $repairs -join '; '
        $sigNorm  = [regex]::Replace($sig, '\d+', '#')   # ignore the changing numbers
        $counter  = Join-Path $ModDir 'repair-streak.txt'
        $prevSig  = ''; $prevNum = 0
        if (Test-Path $counter) {
            $parts = (Get-Content $counter -Raw -ErrorAction SilentlyContinue) -split '\|', 2
            if ($parts.Count -eq 2) { $prevNum = [int]$parts[0]; $prevSig = $parts[1] }
        }
        if ($sigNorm -eq $prevSig) {
            $n = $prevNum + 1
            Set-Content -Path $counter -Value "$n|$sigNorm" -Encoding UTF8
            if ($n % 60 -eq 0) {
                WLog "STILL FAILING (x$n): $sig" 'ERROR'
                # A repair that keeps recurring is not working, and the watchdog cannot
                # fix it alone. Escalate OUT of this log: to the Windows event log, and
                # to any signed-in administrator. Silent self-repair is how a 32-day
                # outage went unnoticed.
                try { Write-SLEvent -Message "SessionLimits self-repair is not working (x$n): $sig" -EntryType Error -EventId 9002 } catch { }
                try {
                    $admins = @(Get-SLAdminSids)
                    foreach ($s in (Get-SLSessions)) {
                        if ($s.State -ne 'Active') { continue }
                        $sid = Resolve-SLSid $s.UserName
                        if ($sid -and ($admins -contains $sid)) {
                            Start-Process -FilePath 'msg.exe' -WindowStyle Hidden -ErrorAction SilentlyContinue `
                                -ArgumentList @($s.UserName, '/TIME:120',
                                    "SessionLimits: enforcement is BROKEN and self-repair is failing. $sig")
                        }
                    }
                } catch { }
            }
        } else {
            Set-Content -Path $counter -Value "1|$sigNorm" -Encoding UTF8
            WLog ("REPAIRED: " + $sig) 'WARN'
        }
    } elseif (Test-Path (Join-Path $ModDir 'repair-streak.txt')) {
        Remove-Item (Join-Path $ModDir 'repair-streak.txt') -Force -ErrorAction SilentlyContinue
        WLog 'healthy again; repair streak cleared'
    }
} catch {
    WLog "unhandled: $($_.Exception.Message)" 'ERROR'
}
exit 0
