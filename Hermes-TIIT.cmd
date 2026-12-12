@echo off
if /i "%~1"=="--console" goto console
pushd "%~dp0" || exit /b 1
start "" /wait /min "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File "%~dp0panel.ps1"
set "result=%errorlevel%"
popd
exit /b %result%

:console
pushd "%~dp0" || exit /b 1
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0panel.ps1"
set "result=%errorlevel%"
popd
if not "%result%"=="0" pause
exit /b %result%
