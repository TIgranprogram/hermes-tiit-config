@echo off
if /i "%~1"=="--console" goto console
if not exist "%SystemRoot%\System32\wscript.exe" goto console
start "" /wait "%SystemRoot%\System32\wscript.exe" "%~dp0Hermes-TIIT.vbs"
exit /b %errorlevel%

:console
pushd "%~dp0" || exit /b 1
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0panel.ps1"
set "result=%errorlevel%"
popd
if not "%result%"=="0" pause
exit /b %result%
