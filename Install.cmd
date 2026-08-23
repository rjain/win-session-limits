@echo off
REM Install.cmd - double-click or run from any prompt.
REM Self-elevates and bypasses execution policy, so no flags to remember.
setlocal

net session >nul 2>&1
if %errorlevel%==0 goto :elevated

echo Requesting administrator rights...
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
exit /b

:elevated
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Install.ps1" %*
echo.
pause
