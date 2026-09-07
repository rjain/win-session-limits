@echo off
REM sl.cmd - single entry point. Self-elevates, bypasses execution policy, and
REM loads the module for you. Installed to C:\ProgramData\SessionLimits\bin (on PATH).
REM
REM   sl                                        interactive console, shows status
REM   sl Get-SLStatus                           run one command
REM   sl Grant-SLBonus -User rahul -Minutes 30   ...with arguments
REM
REM The --keep sentinel is added when this script re-launches itself elevated, so a
REM one-shot command opened in a NEW window keeps that window open long enough to
REM read the output. Running from an already-elevated prompt writes to the current
REM console and returns normally.
setlocal EnableDelayedExpansion

set "SLDIR=%~dp0"
set "SLMOD=%SLDIR%SessionLimits.Admin.psm1"

net session >nul 2>&1
if %errorlevel%==0 goto :elevated

if "%~1"=="" (
  powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
) else (
  powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~f0' -ArgumentList '--keep %*' -Verb RunAs"
)
exit /b

:elevated
set "KEEP="
set "ARGS=%*"
if /i "%~1"=="--keep" (
  set "KEEP=-NoExit"
  set "ARGS=!ARGS:*--keep =!"
  rem bare sentinel leaves ARGS untouched (no trailing space to match) - treat as no args
  if /i "!ARGS!"=="--keep" set "ARGS="
)

if "!ARGS!"=="" (
  powershell -NoProfile -ExecutionPolicy Bypass -NoExit -Command "Import-Module '%SLMOD%' -Force; Get-SLStatus; Write-Host '  sl-help for the command list' -ForegroundColor DarkGray; Write-Host ''"
) else (
  powershell -NoProfile -ExecutionPolicy Bypass !KEEP! -Command "Import-Module '%SLMOD%' -Force; !ARGS!"
)
