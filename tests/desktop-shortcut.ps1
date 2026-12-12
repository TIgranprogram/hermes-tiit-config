#requires -Version 5.1
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'packaging/DesktopShortcut.ps1')
Import-TiitShortcutApi
$tempRoot = [HermesTiit.WindowsShortcuts]::ExpandShortPath([IO.Path]::GetFullPath([IO.Path]::GetTempPath())).TrimEnd('\')
$root = Join-Path $tempRoot ('TIIT desktop test ' + [guid]::NewGuid().ToString('N'))
$oldLocalData = $env:LOCALAPPDATA
$oldPath = $env:Path

function Assert-TiitDesktop($Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}

try {
    $desktop = Join-Path $root 'Перенаправленный рабочий стол'
    $checkout = Join-Path $root 'Клон с пробелами'
    $installRoot = Join-Path $root 'Данные установки\Programs\Hermes-TIIT'
    $env:LOCALAPPDATA = Join-Path $root 'Данные установки'
    foreach ($directory in @($desktop, (Join-Path $checkout 'assets'), $installRoot)) {
        [void][IO.Directory]::CreateDirectory($directory)
    }
    Copy-Item -LiteralPath (Join-Path $repo 'Hermes-TIIT.vbs') -Destination $checkout
    Copy-Item -LiteralPath (Join-Path $repo 'packaging/Launch.ps1') -Destination $installRoot
    $icon = Join-Path $checkout 'assets/Hermes-TIIT.ico'
    Copy-Item -LiteralPath (Join-Path $repo 'assets/Hermes-TIIT.ico') -Destination $icon
    $shortcut = Join-Path $desktop 'Hermes TIIT.lnk'
    Assert-TiitDesktop ((Set-TiitDesktopShortcut -Checkout $checkout -DesktopDirectory $desktop) -eq 'created') 'Portable shortcut was not created.'
    $data = [HermesTiit.WindowsShortcuts]::Read($shortcut)
    Assert-TiitDesktop ($data.Arguments -ceq ('"{0}"' -f (Join-Path $checkout 'Hermes-TIIT.vbs')) -and
        (Test-TiitShortcutPath $data.IconPath $icon) -and $data.IconIndex -eq 0) 'Portable link lost its Unicode launcher or icon.'
    $firstHash = (Get-FileHash -LiteralPath $shortcut).Hash
    Assert-TiitDesktop ((Set-TiitDesktopShortcut -Checkout $checkout -DesktopDirectory $desktop) -eq 'unchanged' -and
        (Get-FileHash -LiteralPath $shortcut).Hash -eq $firstHash) 'Idempotent setup rewrote its own shortcut.'

    $launchState = @{ checkout = $checkout; managedHermesInstallDirectory = $root } | ConvertTo-Json -Compress
    [IO.File]::WriteAllText((Join-Path $installRoot 'launch.json'), $launchState, [Text.UTF8Encoding]::new($false))
    Assert-TiitDesktop ((Set-TiitDesktopShortcut -Checkout $checkout -DesktopDirectory $desktop) -eq 'updated') 'Installed launcher was not selected.'
    $data = [HermesTiit.WindowsShortcuts]::Read($shortcut)
    Assert-TiitDesktop ($data.Arguments.EndsWith(('"{0}"' -f (Join-Path $installRoot 'Launch.ps1'))) -and
        (Test-TiitShortcutPath $data.IconPath $icon)) 'Installed launcher upgrade did not retain the available checkout icon.'
    Copy-Item -LiteralPath $icon -Destination (Join-Path $installRoot 'Hermes-TIIT.ico')
    Assert-TiitDesktop ((Set-TiitDesktopShortcut -Checkout $checkout -InstallRoot $installRoot -DesktopDirectory $desktop) -eq 'updated' -and
        (Test-TiitShortcutPath ([HermesTiit.WindowsShortcuts]::Read($shortcut).IconPath) (Join-Path $installRoot 'Hermes-TIIT.ico'))) 'Managed shortcut ignored the installed icon.'
    Assert-TiitDesktop ((Remove-TiitDesktopShortcut -InstallRoot $installRoot -DesktopDirectory $desktop) -and
        !(Test-Path -LiteralPath $shortcut)) 'Managed uninstall left its shortcut.'

    $foreignTarget = Join-Path $env:SystemRoot 'System32\notepad.exe'
    [HermesTiit.WindowsShortcuts]::Write($shortcut, $foreignTarget, '', $root, 'Foreign link')
    $foreignHash = (Get-FileHash -LiteralPath $shortcut).Hash
    Assert-TiitDesktop ((Set-TiitDesktopShortcut -Checkout $checkout -DesktopDirectory $desktop) -eq 'conflict' -and
        !(Remove-TiitDesktopShortcut -InstallRoot $installRoot -DesktopDirectory $desktop) -and
        (Get-FileHash -LiteralPath $shortcut).Hash -eq $foreignHash) 'An unrelated same-name shortcut changed.'

    $fixture = Join-Path $root 'update-checkout'
    $fixtureDesktop = Join-Path $root 'update-desktop'
    $fixtureProfile = Join-Path $root 'update-profile'
    $fixtureBin = Join-Path $root 'update-bin'
    foreach ($directory in @($fixtureDesktop, $fixtureProfile, $fixtureBin,
        (Join-Path $fixture 'packaging'), (Join-Path $fixture 'assets'))) {
        [void][IO.Directory]::CreateDirectory($directory)
    }
    foreach ($file in @('setup.ps1', 'runtime.ps1', 'Hermes-TIIT.vbs', 'packaging/DesktopShortcut.ps1',
        'packaging/Shortcuts.cs', 'assets/Hermes-TIIT.ico')) {
        Copy-Item -LiteralPath (Join-Path $repo $file) -Destination (Join-Path $fixture $file)
    }
    # Override only desktop discovery in the fixture. The real update entry
    # point, link writer, and argument construction are still exercised.
    Add-Content -LiteralPath (Join-Path $fixture 'packaging/DesktopShortcut.ps1') -Value @'
function Get-TiitDesktopDirectory([string]$DesktopDirectory) { return $env:TIIT_TEST_DESKTOP }
'@ -Encoding UTF8
    [IO.File]::WriteAllText((Join-Path $fixtureProfile 'distribution.yaml'), 'name: tiit')
    $env:TIIT_TEST_DESKTOP = $fixtureDesktop
    $env:TIIT_TEST_CHECKOUT = $fixture
    $env:TIIT_TEST_PROFILE = $fixtureProfile
    [IO.File]::WriteAllLines((Join-Path $fixtureBin 'hermes.cmd'), @(
        '@echo off', 'if "%2"=="show" echo Path: %TIIT_TEST_PROFILE%',
        'if "%2"=="info" echo Source: %TIIT_TEST_CHECKOUT%', 'exit /b 0'), [Text.Encoding]::ASCII)
    $env:Path = "$fixtureBin;$oldPath"
    $shell = (Get-Process -Id $PID).Path
    & $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $fixture 'setup.ps1') -Update
    $fixtureLink = Join-Path $fixtureDesktop 'Hermes TIIT.lnk'
    Assert-TiitDesktop ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $fixtureLink -PathType Leaf) -and
        (Test-TiitShortcutPath ([HermesTiit.WindowsShortcuts]::Read($fixtureLink).IconPath) (Join-Path $fixture 'assets/Hermes-TIIT.ico'))) 'setup.ps1 -Update did not create its shortcut.'
    Write-Output 'Desktop shortcut creation, migration, ownership and direct update passed.'
} finally {
    $env:LOCALAPPDATA = $oldLocalData
    $env:Path = $oldPath
    $env:TIIT_TEST_DESKTOP = $null
    $env:TIIT_TEST_CHECKOUT = $null
    $env:TIIT_TEST_PROFILE = $null
    if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($root)) -eq $tempRoot -and
        [IO.Path]::GetFileName($root) -match '^TIIT desktop test [a-f0-9]{32}$' -and (Test-Path -LiteralPath $root)) {
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}
