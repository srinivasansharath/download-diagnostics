@echo off
powershell.exe -NoLogo -NoProfile -File "%~dp0run.ps1" %*
set "diagnostic_exit=%ERRORLEVEL%"
pause
exit /b %diagnostic_exit%
