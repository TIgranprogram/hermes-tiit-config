#requires -Version 5.1
[CmdletBinding()]
param()

function Get-TiitResetIntegrationFiles([string]$Root, [string]$Programs, [string]$DesktopDirectory, [string]$PowerShell) {
    if (!$Programs -or !$DesktopDirectory) { throw 'Папки ярлыков текущего пользователя недоступны.' }
    Assert-TiitResetPath $Programs $true
    Assert-TiitResetPath $DesktopDirectory $true
    Import-TiitShortcutApi
    $launch = Quote-TiitArgument (Join-Path $Root 'Launch.ps1')
    $links = @(
        @{ Path = Join-Path $Programs 'Hermes TIIT.lnk'; Slot = 'start-panel.lnk'
            Arguments = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File $launch" }
        @{ Path = Join-Path $Programs 'Вход в GitHub — Hermes TIIT.lnk'; Slot = 'start-login.lnk'
            Arguments = "-NoProfile -NoExit -ExecutionPolicy Bypass -File $launch -GitHubLogin" }
        @{ Path = Join-Path $DesktopDirectory 'Hermes TIIT.lnk'; Slot = 'desktop.lnk'
            Arguments = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File $launch" }
    )
    foreach ($link in $links) {
        Assert-TiitResetPath $link.Path $false
        if (!(Test-Path -LiteralPath $link.Path)) { continue }
        $shortcut = [HermesTiit.WindowsShortcuts]::Read($link.Path)
        if (!(Test-TiitShortcutTarget $shortcut @{ Target = $PowerShell; Arguments = $link.Arguments })) {
            Stop-TiitInstall 'На месте ярлыка Hermes TIIT найден другой ярлык. Переименуйте его и повторите удаление.'
        }
        $link.Directory = $false
        [pscustomobject]$link
    }

    foreach ($name in @('Launch.ps1', 'Uninstall.ps1', 'Shortcuts.cs', 'DesktopShortcut.ps1', 'Hermes-TIIT.ico', 'launch.json', 'install-owner', 'install.lock')) {
        [pscustomobject]@{ Path = Join-Path $Root $name; Slot = $name; Directory = $false }
    }
}

function Get-TiitResetRegistration([string]$Key, [string]$Root, [string]$PowerShell) {
    $expectedCommand = (Quote-TiitArgument $PowerShell) + ' -NoProfile -ExecutionPolicy Bypass -File ' +
        (Quote-TiitArgument (Join-Path $Root 'Uninstall.ps1'))
    $entry = Get-Item -LiteralPath $Key
    try {
        if ($entry.GetValue('InstallLocation') -ne $Root -or $entry.GetValue('DisplayName') -cne 'Hermes TIIT' -or
            $entry.GetValue('UninstallString') -cne $expectedCommand -or $entry.SubKeyCount) {
            Stop-TiitInstall 'Запись установленных приложений не соответствует этой установке Hermes TIIT.'
        }
        $values = @{}
        foreach ($name in $entry.GetValueNames()) {
            $values[$name] = @{
                Kind = $entry.GetValueKind($name)
                Value = $entry.GetValue($name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            }
        }
        return $values
    } finally { $entry.Close() }
}

function Restore-TiitResetRegistration([string]$Key, [hashtable]$Values) {
    if (Test-Path -LiteralPath $Key) { throw 'Регистрацию изменили во время удаления.' }
    $entry = New-Item -Path $Key
    try {
        foreach ($name in $Values.Keys) {
            $entry.SetValue($name, $Values[$name].Value, $Values[$name].Kind)
        }
    } finally { $entry.Close() }
}

function Remove-TiitIntegration([string]$Root, [string]$Key, [string]$Programs, [string]$DesktopDirectory) {
    $ErrorActionPreference = 'Stop'
    if (!(Test-Path -LiteralPath $key) -or
        (Get-ItemPropertyValue -LiteralPath $key -Name InstallLocation) -ne $root) {
        throw 'Unexpected installation location.'
    }
    $lockPath = Join-Path $root 'install.lock'
    foreach ($entry in @($root, (Split-Path -Parent $root), $lockPath)) {
        if ((Get-Item -LiteralPath $entry -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Unexpected installation link.'
        }
    }
    $lock = [IO.File]::Open($lockPath, 'Open', 'ReadWrite', 'None')
    try {
        if (!$programs) { throw 'Start menu directory is unavailable.' }
        if (!('HermesTiit.WindowsShortcuts' -as [type])) {
            $helper = Get-Item -LiteralPath (Join-Path $root 'Shortcuts.cs') -Force
            if ($helper.PSIsContainer -or ($helper.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw 'Unexpected shortcut helper link.'
            }
            Add-Type -Path $helper.FullName
        }
        . (Join-Path $root 'DesktopShortcut.ps1')
        $powerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        [void](Remove-TiitDesktopShortcut -InstallRoot $root -PowerShell $powerShell -DesktopDirectory $DesktopDirectory)
        $launch = '"' + (Join-Path $root 'Launch.ps1') + '"'
        $links = @{
            'Hermes TIIT.lnk' = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File $launch"
            'Вход в GitHub — Hermes TIIT.lnk' = "-NoProfile -NoExit -ExecutionPolicy Bypass -File $launch -GitHubLogin"
        }
        foreach ($item in $links.GetEnumerator()) {
            $shortcutPath = Join-Path $programs $item.Key
            if (!(Test-Path -LiteralPath $shortcutPath -PathType Leaf)) { continue }
            $entry = Get-Item -LiteralPath $shortcutPath -Force
            if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected shortcut link.' }
            $shortcut = [HermesTiit.WindowsShortcuts]::Read($shortcutPath)
            if ($shortcut.TargetPath -eq $powerShell -and $shortcut.Arguments -eq $item.Value) {
                Remove-Item -LiteralPath $shortcutPath -Force
            }
        }
        foreach ($name in @('Launch.ps1', 'Uninstall.ps1', 'Shortcuts.cs', 'DesktopShortcut.ps1', 'Hermes-TIIT.ico', 'launch.json')) {
            $path = Join-Path $root $name
            if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path -Force }
        }
        Remove-Item -LiteralPath $key
    } finally { $lock.Dispose() }
}

if ($MyInvocation.InvocationName -ne '.') {
    $ErrorActionPreference = 'Stop'
    Add-Type -AssemblyName System.Windows.Forms
    try {
        $localData = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData) }
        $root = Join-Path $localData 'Programs\Hermes-TIIT'
        if ($root -ne $PSScriptRoot) { throw 'Unexpected installation location.' }
        $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\Hermes-TIIT'
        $programs = [Environment]::GetFolderPath([Environment+SpecialFolder]::Programs)
        Remove-TiitIntegration $root $key $programs
        [void][Windows.Forms.MessageBox]::Show(
            'Ярлыки и запись приложений удалены. Исходный клон и зависимости сохранены для профиля tiit.',
            'Hermes TIIT', 'OK', 'Information')
    } catch {
        [void][Windows.Forms.MessageBox]::Show(
            'Не удалось удалить Hermes TIIT. Проверьте, завершилась ли установка, и повторите попытку.',
            'Hermes TIIT', 'OK', 'Warning')
        exit 1
    }
}
