#Requires -Version 5.1
<#
    New-SLShortcut.ps1 - create a desktop shortcut that opens an elevated
    PowerShell, loads SessionLimits, shows status, and leaves you at the prompt.

    Run directly, or let Install.ps1 call it. Does not require elevation itself -
    it only writes a .lnk to your own Desktop.
#>
[CmdletBinding()]
param(
    [string]$InstallDir = 'C:\ProgramData\SessionLimits\bin',
    [string]$Name       = 'SessionLimits Admin',
    [switch]$AllUsers
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$psExe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$module = Join-Path $InstallDir 'SessionLimits.Admin.psm1'

# -NoExit is what leaves the user at a working prompt afterwards.
# Set-Location is explicit because an elevated process otherwise starts in system32,
# regardless of the shortcut's WorkingDirectory.
$inner = @(
    "Set-Location '$InstallDir'"
    "Import-Module '$module' -Force"
    'Get-SLStatus'
    "Write-Host '  Type sl-help for the command list.' -ForegroundColor DarkGray"
    "Write-Host ''"
) -join '; '

$desktop = if ($AllUsers) { [Environment]::GetFolderPath('CommonDesktopDirectory') }
           else           { [Environment]::GetFolderPath('Desktop') }
$lnkPath = Join-Path $desktop "$Name.lnk"

$ws = New-Object -ComObject WScript.Shell
$sc = $ws.CreateShortcut($lnkPath)
$sc.TargetPath       = $psExe
$sc.Arguments        = "-NoProfile -ExecutionPolicy Bypass -NoExit -Command `"$inner`""
$sc.WorkingDirectory = $InstallDir
$sc.IconLocation     = "$psExe,0"
$sc.Description      = 'SessionLimits admin console (elevated)'
$sc.WindowStyle      = 1
$sc.Save()

# Mark it "Run as administrator". WScript.Shell exposes no property for this, so the
# flag has to be patched into the .lnk header: byte 0x15, bit 0x20.
$bytes = [System.IO.File]::ReadAllBytes($lnkPath)
$bytes[0x15] = $bytes[0x15] -bor 0x20
[System.IO.File]::WriteAllBytes($lnkPath, $bytes)

$verify = [System.IO.File]::ReadAllBytes($lnkPath)[0x15]
Write-Host "Shortcut created: $lnkPath" -ForegroundColor Green
Write-Host ("  run-as-admin flag: {0}" -f $(if ($verify -band 0x20) { 'set' } else { 'NOT SET' })) -ForegroundColor DarkGray
