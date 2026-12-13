#requires -Version 5.1
function Show-TiitMaxWindow([IntPtr]$Handle) {
    if (!('TiitMaxWindow' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class TiitMaxWindow {
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr handle);
    [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr handle, int command);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr handle);
}
'@
    }
    if ([TiitMaxWindow]::IsIconic($Handle)) { [void][TiitMaxWindow]::ShowWindowAsync($Handle, 9) }
    [void][TiitMaxWindow]::SetForegroundWindow($Handle)
}

function Open-TiitMaxBrowser([string]$SiteHost = 'web.max.ru') {
    if ($SiteHost.Length -gt 253 -or $SiteHost -cnotmatch '\A(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,61}[a-z0-9]\z' -or
        $SiteHost -match '^(?:con|prn|aux|nul|com\d|lpt\d)\.' -or $SiteHost -match '\.localhost$') {
        throw 'Нужен адрес сайта без порта и пути.'
    }
    $lock = [Threading.Mutex]::new($false, ('Local\HermesTIIT.Web.' + $SiteHost))
    $acquired = $false
    try {
        try { $acquired = $lock.WaitOne(0) } catch [Threading.AbandonedMutexException] { $acquired = $true }
        if (!$acquired) { throw 'BrowserBusy' }
        Start-TiitSiteWindow $SiteHost
    } finally {
        if ($acquired) { $lock.ReleaseMutex() }
        $lock.Dispose()
    }
}

function Start-TiitSiteWindow([string]$SiteHost) {
    $ErrorActionPreference = 'Stop'
    $base = $env:LOCALAPPDATA
    if (!$base -or $base -notmatch '\A[A-Za-z]:[\\/]' -or $base.Contains('"')) {
        throw 'Не удалось определить папку локальных данных Windows.'
    }
    $roots = @($env:ProgramW6432, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $base)
    $browser = foreach ($relative in 'Google\Chrome\Application\chrome.exe', 'Microsoft\Edge\Application\msedge.exe') {
        foreach ($root in $roots) {
            if (!$root) { continue }
            $candidate = Join-Path $root $relative
            if ([IO.File]::Exists($candidate)) { $candidate }
        }
    }
    $exe = $browser | Select-Object -First 1
    if (!$exe) { throw 'Для отдельного окна MAX установите Chrome или Microsoft Edge.' }
    $path = $base
    $parts = if ($SiteHost -ceq 'web.max.ru') { 'Hermes-TIIT','MaxBrowser' } else { 'Hermes-TIIT','WebProfiles',$SiteHost }
    foreach ($part in $parts) {
        $path = Join-Path $path $part
        $folder = [IO.Directory]::CreateDirectory($path)
        if ($folder.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Для профиля сайта нужна локальная папка без перенаправления.'
        }
    }
    foreach ($name in 'Default','Local State','DevToolsActivePort') {
        $child = Get-Item -LiteralPath (Join-Path $path $name) -Force -ErrorAction SilentlyContinue
        if ($child -and ($child.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'Перенаправление файлов профиля браузера запрещено.'
        }
    }
    # Only an explicit open request may focus an existing dedicated window.
    # Dot-sourcing the probe loads the shared path matcher without inspecting any pages.
    . (Join-Path $PSScriptRoot 'plugins\tiit-learning\max-status.ps1')
    $browsers = Get-CimInstance -ClassName Win32_Process -Filter "Name='chrome.exe' OR Name='msedge.exe'" -Property CommandLine,ProcessId -OperationTimeoutSec 5
    foreach ($instance in $browsers) {
        if (!(Test-TiitMaxProcess $instance.CommandLine $path)) { continue }
        if ($instance.CommandLine -match '(?:^|\s)"?--headless(?:=|\s|"|$)') { throw 'BrowserBusy' }
        $process = Get-Process -Id $instance.ProcessId -ErrorAction SilentlyContinue
        if (!$process) { continue }
        try {
            if ($process.MainWindowHandle -ne [IntPtr]::Zero) {
                Show-TiitMaxWindow $process.MainWindowHandle
                return
            }
            # Cover a second click while Chrome is starting. Background browsers
            # without a visible window can still open one after startup.
            if (([DateTime]::Now - $process.StartTime).TotalSeconds -lt 8) { return }
        } finally { $process.Dispose() }
    }
    $launch = New-Object Diagnostics.ProcessStartInfo
    $launch.FileName = $exe
    $launch.WorkingDirectory = [IO.Path]::GetDirectoryName($exe)
    $launch.UseShellExecute = $false
    $launch.Arguments = '--user-data-dir="' + $path + '" --no-first-run --no-default-browser-check --new-window https://' + $SiteHost + '/'
    $browserProcess = [Diagnostics.Process]::Start($launch)
    try { [void]$browserProcess.WaitForInputIdle(1200) }
    catch [InvalidOperationException] { Write-Verbose 'Окно передано существующему процессу браузера.' }
    finally { $browserProcess.Dispose() }
}

if ($MyInvocation.InvocationName -ne '.') { Open-TiitMaxBrowser }
