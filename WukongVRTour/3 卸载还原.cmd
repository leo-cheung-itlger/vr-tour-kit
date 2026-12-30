@echo off
setlocal
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0app\Tour.ps1" Uninstall
set "rc=%errorlevel%"
if not "%rc%"=="0" echo.
pause
exit /b %rc%
