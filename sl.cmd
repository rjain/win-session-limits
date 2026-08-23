@echo off
REM sl.cmd - open an admin console with SessionLimits loaded.
REM Self-elevates and bypasses execution policy. Installed to C:\Program Files\SessionLimits.
setlocal

net session >nul 2>&1
if %errorlevel%==0 goto :elevated

powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
exit /b

:elevated
powershell.exe -NoProfile -ExecutionPolicy Bypass -NoExit -Command ^
 "Import-Module 'C:\Program Files\SessionLimits\SessionLimits.Admin.psm1' -Force; Get-SLStatus; Write-Host '  Get-SLStatus | Grant-SLBonus | Set-SLQuota | Set-SLCurfew | Suspend-SLUser | Enable-SLUser | Disable-SLUser | sl-menu' -ForegroundColor DarkGray; Write-Host ''"
