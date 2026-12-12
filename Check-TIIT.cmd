@echo off
setlocal DisableDelayedExpansion
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%~dp0tests\check-local.ps1"
set "result=%errorlevel%"
if /i not "%~1"=="-NoPause" if not defined CI pause
exit /b %result%
