@echo off
pushd "%~dp0" || exit /b 1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0setup.ps1" -Menu
set "result=%errorlevel%"
popd
if not "%result%"=="0" pause
exit /b %result%
