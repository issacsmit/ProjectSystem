@echo off
setlocal
REM ProjectSystem V1 setup entry: detect PowerShell 7, then hand off to the installer.
where pwsh.exe >nul 2>nul
if errorlevel 1 (
  echo PowerShell 7 is required. Install pwsh, then run Setup.cmd again.
  echo https://learn.microsoft.com/powershell/scripting/install/installing-powershell-on-windows
  exit /b 1
)
pwsh -NoProfile -File "%~dp0Install-ProjectSystem.ps1" -Interactive
exit /b %ERRORLEVEL%
