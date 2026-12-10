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

function Get-TiitLaunchPaths($State) {
    $git = $State.gitDirectory
    if ($State.managedHermesInstallDirectory) {
        $currentGit = Get-TiitHermesGitPath $State.managedHermesInstallDirectory
        if (!$currentGit) { throw 'Managed Git is missing.' }
        $git = Split-Path -Parent $currentGit
    }
    return @($State.hermesBin, $git, $State.gcmDirectory) | Where-Object { $_ }
}

if ($MyInvocation.InvocationName -ne '.') {
    $ErrorActionPreference = 'Stop'
    try {
        if (!$InstallRoot) {
            $state = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $PSScriptRoot 'launch.json') | ConvertFrom-Json
            $launcher = Join-Path $state.checkout 'packaging\Launch.ps1'
            if (!(Test-Path -LiteralPath $launcher -PathType Leaf)) { throw 'Launcher is missing.' }
            & $launcher -InstallRoot $PSScriptRoot -GitHubLogin:$GitHubLogin
            return
        }
        $state = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $InstallRoot 'launch.json') | ConvertFrom-Json
        $env:Path = (@(Get-TiitLaunchPaths $state) + @($env:Path -split ';')) -join ';'
        if ($state.hermesHome) { $env:HERMES_HOME = $state.hermesHome }
        if ($GitHubLogin) {
            & git credential-manager github login
            if ($LASTEXITCODE -ne 0) { Write-Host 'Вход в GitHub не завершён. Исправьте причину и снова откройте ярлык.' }
            return
        }
        $vbs = Join-Path $state.checkout 'Hermes-TIIT.vbs'
        if (!(Test-Path -LiteralPath $vbs -PathType Leaf)) { throw 'Launcher is missing.' }
        & (Join-Path $env:SystemRoot 'System32\wscript.exe') $vbs
    } catch {
        Add-Type -AssemblyName System.Windows.Forms
        [void][Windows.Forms.MessageBox]::Show(
            'Не удалось открыть Hermes TIIT. Запустите установщик ещё раз.',
            'Hermes TIIT', 'OK', 'Warning')
        exit 1
    }
}
