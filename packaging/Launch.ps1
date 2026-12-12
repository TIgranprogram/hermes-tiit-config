#requires -Version 5.1
[CmdletBinding()]
param([switch]$GitHubLogin, [string]$InstallRoot)

function Get-TiitHermesGitPath([string]$InstallDirectory) {
    if (!$InstallDirectory) { return }
    foreach ($directory in @((Split-Path -Parent $InstallDirectory), $InstallDirectory)) {
        if (!$directory) { continue }
        $tools = Join-Path $directory 'tools'
        $facts = Join-Path $tools 'facts.json'
        if (!(Test-Path -LiteralPath $facts -PathType Leaf)) { continue }
        try { $entry = (Get-Content -LiteralPath $facts -Raw | ConvertFrom-Json).packages.git.entry } catch { continue }
        if ($entry -match '^git-[A-Za-z0-9.+_-]+$') {
            $git = Join-Path $tools "$entry\cmd\git.exe"
            if (Test-Path -LiteralPath $git -PathType Leaf) { return $git }
        }
    }
}

function Get-TiitLaunchDirectory([object]$Value, [string]$Field, [switch]$Optional) {
    # Windows PowerShell serialized missing optional values as {} in older installs.
    $legacyEmpty = $Value -is [pscustomobject] -and @($Value.PSObject.Properties).Count -eq 0
    if ($Optional -and ($null -eq $Value -or $legacyEmpty)) { return }
    if ($Value -isnot [string] -or $Value -notmatch '^(?:[A-Za-z]:[\\/]|\\\\[^\\/]+\\[^\\/]+)' -or
        $Value -match '[\x00-\x1f"<>|*?]') { throw "Invalid launcher directory: $Field." }
    return [IO.Path]::GetFullPath($Value)
}

function Get-TiitLaunchPaths($State) {
    $hermes = Get-TiitLaunchDirectory $State.hermesBin 'hermesBin'
    $git = Get-TiitLaunchDirectory $State.gitDirectory 'gitDirectory' -Optional
    $managed = Get-TiitLaunchDirectory $State.managedHermesInstallDirectory 'managedHermesInstallDirectory' -Optional
    $gcm = Get-TiitLaunchDirectory $State.gcmDirectory 'gcmDirectory' -Optional
    if ($git -and $managed) { throw 'Conflicting Git locations.' }
    if ($managed) {
        $currentGit = Get-TiitHermesGitPath $managed
        if (!$currentGit) { throw 'Managed Git is missing.' }
        $git = Split-Path -Parent $currentGit
    }
    if (!$git) { throw 'Git location is missing.' }
    foreach ($directory in @($hermes, $git, $gcm) | Where-Object { $_ }) {
        if ($directory.Contains(';')) { throw 'Invalid PATH entry in the launcher configuration.' }
        $directory
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $ErrorActionPreference = 'Stop'
    try {
        if (!$InstallRoot) {
            $state = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $PSScriptRoot 'launch.json') | ConvertFrom-Json
            $checkout = Get-TiitLaunchDirectory $state.checkout 'checkout'
            $launcher = Join-Path $checkout 'packaging\Launch.ps1'
            if (!(Test-Path -LiteralPath $launcher -PathType Leaf)) { throw 'Launcher is missing.' }
            & $launcher -InstallRoot $PSScriptRoot -GitHubLogin:$GitHubLogin
            return
        }
        $state = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $InstallRoot 'launch.json') | ConvertFrom-Json
        $checkout = Get-TiitLaunchDirectory $state.checkout 'checkout'
        $hermesHome = Get-TiitLaunchDirectory $state.hermesHome 'hermesHome' -Optional
        $env:Path = (@(Get-TiitLaunchPaths $state) + @($env:Path -split ';')) -join ';'
        if ($hermesHome) { $env:HERMES_HOME = $hermesHome }
        if ($GitHubLogin) {
            & git credential-manager github login
            if ($LASTEXITCODE -ne 0) { Write-Host 'Вход в GitHub не завершён. Исправьте причину и снова откройте ярлык.' }
            return
        }
        $panel = Join-Path $checkout 'panel.ps1'
        if (!(Test-Path -LiteralPath $panel -PathType Leaf)) { throw 'Panel is missing.' }
        $shell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $arguments = '-NoProfile -STA -ExecutionPolicy Bypass -File "{0}"' -f $panel
        $process = Start-Process -FilePath $shell -ArgumentList $arguments -WorkingDirectory $checkout -WindowStyle Hidden -PassThru
        try {
            $process.WaitForExit()
            if ($process.ExitCode -ne 0) { throw 'Panel failed.' }
        } finally { $process.Dispose() }
    } catch {
        Add-Type -AssemblyName System.Windows.Forms
        [void][Windows.Forms.MessageBox]::Show(
            'Не удалось открыть Hermes TIIT. Запустите установщик ещё раз.',
            'Hermes TIIT', 'OK', 'Warning')
        exit 1
    }
}
