@echo off
pushd "%~dp0" || exit /b 1
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0panel.ps1"
set "result=%errorlevel%"
popd
if not "%result%"=="0" pause
exit /b %result%
