#requires -Version 5.1

function Get-TiitDesktopDirectory([string]$DesktopDirectory) {
    if (!$DesktopDirectory) {
        $DesktopDirectory = [Environment]::GetFolderPath([Environment+SpecialFolder]::DesktopDirectory)
    }
    if (!$DesktopDirectory -or !(Test-Path -LiteralPath $DesktopDirectory -PathType Container)) {
        throw 'Не удалось найти рабочий стол текущего пользователя.'
    }
    return [IO.Path]::GetFullPath($DesktopDirectory)
}

function Import-TiitShortcutApi {
    if (!('HermesTiit.WindowsShortcuts' -as [type])) {
        Add-Type -Path (Join-Path $PSScriptRoot 'Shortcuts.cs')
    }
}

function Test-TiitShortcutPath([string]$Left, [string]$Right) {
    if (!$Left -or !$Right -or ![IO.Path]::IsPathRooted($Left) -or ![IO.Path]::IsPathRooted($Right)) { return $false }
    try {
        $leftPath = [IO.Path]::GetFullPath($Left).TrimEnd('\', '/')
        $rightPath = [IO.Path]::GetFullPath($Right).TrimEnd('\', '/')
        if ([string]::Equals($leftPath, $rightPath, [StringComparison]::OrdinalIgnoreCase)) { return $true }
        Import-TiitShortcutApi
        return [string]::Equals([HermesTiit.WindowsShortcuts]::ExpandShortPath($leftPath),
            [HermesTiit.WindowsShortcuts]::ExpandShortPath($rightPath), [StringComparison]::OrdinalIgnoreCase)
    } catch { return $false }
}

function Test-TiitRegularFile([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    return ($null -ne $item -and !$item.PSIsContainer -and !($item.Attributes -band [IO.FileAttributes]::ReparsePoint))
}

function Get-TiitManagedDesktopTarget([string]$InstallRoot, [string]$PowerShell) {
    if (!$PowerShell) { $PowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe' }
    $launch = Join-Path $InstallRoot 'Launch.ps1'
    return [pscustomobject]@{
        Target = [IO.Path]::GetFullPath($PowerShell)
        Arguments = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}"' -f $launch
        WorkingDirectory = $InstallRoot
    }
}

function Test-TiitShortcutTarget($Shortcut, $Expected) {
    return ((Test-TiitShortcutPath $Shortcut.TargetPath $Expected.Target) -and
        [string]::Equals($Shortcut.Arguments, $Expected.Arguments, [StringComparison]::OrdinalIgnoreCase))
}

function Set-TiitDesktopShortcut {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Checkout, [string]$InstallRoot, [string]$PowerShell, [string]$DesktopDirectory)

    $checkoutPath = [IO.Path]::GetFullPath($Checkout)
    $panel = Join-Path $checkoutPath 'panel.ps1'
    if (!(Test-TiitRegularFile $panel)) { throw 'Не найден пульт Hermes TIIT.' }
    if (!$PowerShell) { $PowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe' }
    $portable = [pscustomobject]@{
        Target = [IO.Path]::GetFullPath($PowerShell)
        Arguments = '-NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}"' -f $panel
        WorkingDirectory = $checkoutPath
    }
    $legacyPortable = [pscustomobject]@{
        Target = Join-Path $env:SystemRoot 'System32\wscript.exe'
        Arguments = '"{0}"' -f (Join-Path $checkoutPath 'Hermes-TIIT.vbs')
        WorkingDirectory = $checkoutPath
    }
    $target = $portable
    $icon = Join-Path $checkoutPath 'assets\Hermes-TIIT.ico'
    $requiredInstall = [bool]$InstallRoot
    if (!$InstallRoot) {
        $localData = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA }
            else { [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData) }
        if ($localData) { $InstallRoot = Join-Path $localData 'Programs\Hermes-TIIT' }
    }
    if ($InstallRoot) {
        $InstallRoot = [IO.Path]::GetFullPath($InstallRoot)
        $launchState = Join-Path $InstallRoot 'launch.json'
        $launcher = Join-Path $InstallRoot 'Launch.ps1'
        $matches = $false
        if ((Test-TiitRegularFile $launchState) -and (Test-TiitRegularFile $launcher)) {
            try {
                $state = [IO.File]::ReadAllText($launchState) | ConvertFrom-Json -ErrorAction Stop
                $matches = $state.checkout -is [string] -and (Test-TiitShortcutPath $state.checkout $checkoutPath)
            } catch { }
        }
        if ($matches) {
            $target = Get-TiitManagedDesktopTarget $InstallRoot $PowerShell
            $installedIcon = Join-Path $InstallRoot 'Hermes-TIIT.ico'
            if (Test-TiitRegularFile $installedIcon) { $icon = $installedIcon }
        } elseif ($requiredInstall) { throw 'Запускатель установки Hermes TIIT не соответствует этому клону.' }
    }
    if (!(Test-TiitRegularFile $icon)) { throw 'Не найден значок Hermes TIIT.' }

    $desktop = Get-TiitDesktopDirectory $DesktopDirectory
    $shortcutPath = Join-Path $desktop 'Hermes TIIT.lnk'
    $ownedTargets = @($target, $portable, $legacyPortable)
    Import-TiitShortcutApi
    $entry = Get-Item -LiteralPath $shortcutPath -Force -ErrorAction SilentlyContinue
    if ($entry) {
        if ($entry.PSIsContainer -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return 'conflict' }
        try { $shortcut = [HermesTiit.WindowsShortcuts]::Read($shortcutPath) } catch { return 'conflict' }
        $matchesTarget = Test-TiitShortcutTarget $shortcut $target
        if (!($ownedTargets | Where-Object { Test-TiitShortcutTarget $shortcut $_ })) { return 'conflict' }
        if ($matchesTarget -and (Test-TiitShortcutPath $shortcut.WorkingDirectory $target.WorkingDirectory) -and
            (Test-TiitShortcutPath $shortcut.IconPath $icon) -and $shortcut.IconIndex -eq 0) { return 'unchanged' }
    }

    $pending = Join-Path $desktop ('.hermes-tiit-' + [guid]::NewGuid().ToString('N') + '.lnk')
    try {
        [HermesTiit.WindowsShortcuts]::Write($pending, $target.Target, $target.Arguments,
            $target.WorkingDirectory, 'Пульт профиля Hermes TIIT', $icon, 0)
        if ($entry) {
            # Do not replace a shortcut that changed hands while we staged ours.
            if (!(Test-TiitRegularFile $shortcutPath)) { return 'conflict' }
            try { $current = [HermesTiit.WindowsShortcuts]::Read($shortcutPath) } catch { return 'conflict' }
            if (!($ownedTargets | Where-Object { Test-TiitShortcutTarget $current $_ })) {
                return 'conflict'
            }
            [IO.File]::Replace($pending, $shortcutPath, [NullString]::Value)
            return 'updated'
        }
        try { [IO.File]::Move($pending, $shortcutPath) } catch {
            if (Get-Item -LiteralPath $shortcutPath -Force -ErrorAction SilentlyContinue) { return 'conflict' }
            throw
        }
        return 'created'
    } finally {
        if (Test-Path -LiteralPath $pending -PathType Leaf) { Remove-Item -LiteralPath $pending -Force }
    }
}

function Remove-TiitDesktopShortcut {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$InstallRoot, [string]$PowerShell, [string]$DesktopDirectory)

    $desktop = Get-TiitDesktopDirectory $DesktopDirectory
    $shortcutPath = Join-Path $desktop 'Hermes TIIT.lnk'
    if (!(Test-TiitRegularFile $shortcutPath)) { return $false }
    Import-TiitShortcutApi
    try { $shortcut = [HermesTiit.WindowsShortcuts]::Read($shortcutPath) } catch { return $false }
    $target = Get-TiitManagedDesktopTarget ([IO.Path]::GetFullPath($InstallRoot)) $PowerShell
    if (!(Test-TiitShortcutTarget $shortcut $target)) { return $false }
    Remove-Item -LiteralPath $shortcutPath -Force -ErrorAction Stop
    return $true
}
