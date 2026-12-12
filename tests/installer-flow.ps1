#requires -Version 5.1
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'install.ps1')

function Assert-TiitFixture([bool]$Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}

function Test-TiitSameWindowsPath([string]$Left, [string]$Right) {
    $normalizedLeft = [HermesTiit.WindowsShortcuts]::ExpandShortPath(
        [IO.Path]::GetFullPath($Left).Replace('/', '\')).TrimEnd('\')
    $normalizedRight = [HermesTiit.WindowsShortcuts]::ExpandShortPath(
        [IO.Path]::GetFullPath($Right).Replace('/', '\')).TrimEnd('\')
    $normalizedLeft.Equals($normalizedRight, [StringComparison]::OrdinalIgnoreCase)
}

function New-TiitFixtureFile([string]$File, [string]$Content = '') {
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $File))
    [IO.File]::WriteAllText($File, $Content, $script:Utf8)
}

function New-TiitFixtureCheckout([string]$Directory, [bool]$Supported = $true) {
    foreach ($name in 'update.ps1', 'setup.ps1', 'distribution.yaml', 'panel.ps1') {
        New-TiitFixtureFile (Join-Path $Directory $name)
    }
    if ($Supported) {
        New-TiitFixtureFile (Join-Path $Directory 'runtime.ps1')
        New-TiitFixtureFile (Join-Path $Directory 'packaging\Launch.ps1')
    }
}

$temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\', '/')
$fixtureRoot = Join-Path $temp ('Hermes TIIT test ' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($fixtureRoot)
$oldLocalData = $env:LOCALAPPDATA
$oldHermesHome = $env:HERMES_HOME
$script:Scratch = $fixtureRoot
$fixtureRegistryRoot = 'HKCU:\Software\Hermes-TIIT-Fixture-' + [guid]::NewGuid().ToString('N')
$fixtureRegistryParent = Join-Path $fixtureRegistryRoot 'Uninstall'
$script:FixtureRegistry = Join-Path $fixtureRegistryParent 'Hermes-TIIT'
try {
    $nativeFixture = Join-Path $fixtureRoot 'native child.ps1'
    New-TiitFixtureFile $nativeFixture 'param([string]$PathValue) [Console]::Out.WriteLine($PathValue); exit 37'
    $shell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $expectedPath = Join-Path $fixtureRoot 'with space\'
    $child = Invoke-TiitProcess $shell @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $nativeFixture, $expectedPath)
    Assert-TiitFixture ($child.Code -eq 37 -and $child.Text -ceq $expectedPath) 'Native exit code or Windows argument quoting was lost.'

    function Get-TiitProgramsDirectory { Join-Path $fixtureRoot 'Меню 日本' }
    function Get-TiitDesktopDirectory { Join-Path $fixtureRoot 'Рабочий стол 日本' }
    function Get-TiitUninstallKey { $script:FixtureRegistry }
    $testPrograms = Get-TiitProgramsDirectory
    $testDesktop = Get-TiitDesktopDirectory
    [void][IO.Directory]::CreateDirectory($testPrograms)
    [void][IO.Directory]::CreateDirectory($testDesktop)
    $integrationRoot = Join-Path $fixtureRoot 'Подготовка 한글'
    $integrationCheckout = Join-Path $integrationRoot 'app'
    New-TiitFixtureCheckout $integrationCheckout
    New-TiitFixtureFile (Join-Path $integrationRoot 'install.lock')
    $script:PowerShell = $shell
    $script:Hermes = $shell
    $script:Git = (Get-Command git -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $script:UsesManagedHermesGit = $false
    $env:HERMES_HOME = $null
    Assert-TiitFixture (!(Test-Path -LiteralPath $fixtureRegistryParent)) 'The uninstall registry fixture is not clean.'
    Register-TiitLaunch $integrationRoot $integrationCheckout
    [void](New-ItemProperty -LiteralPath $fixtureRegistryParent -Name 'FixtureCanary' -Value 'keep' -PropertyType String)
    Register-TiitLaunch $integrationRoot $integrationCheckout
    Assert-TiitFixture ((Get-ItemPropertyValue -LiteralPath $fixtureRegistryParent -Name 'FixtureCanary') -ceq 'keep') 'Repeat registration changed the uninstall parent.'
    $statePath = Join-Path $integrationRoot 'launch.json'
    $launcher = Join-Path $integrationRoot 'Launch.ps1'
    $hermesDirectory = Split-Path -Parent $script:Hermes
    $systemGitDirectory = Split-Path -Parent $script:Git
    $registered = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
    $optionalKeys = @($registered.PSObject.Properties.Name)
    Assert-TiitFixture ($registered.gitDirectory -eq $systemGitDirectory -and
        $optionalKeys -notcontains 'managedHermesInstallDirectory' -and $optionalKeys -notcontains 'gcmDirectory' -and
        $optionalKeys -notcontains 'hermesHome') 'Register wrote unusable optional fields for system Git without local GCM.'

    $legacyPath = Join-Path $fixtureRoot 'legacy launch.json'
    $legacyJson = @{
        checkout = $integrationCheckout; hermesBin = $hermesDirectory; gitDirectory = $systemGitDirectory
        managedHermesInstallDirectory = @{}; gcmDirectory = @{}; hermesHome = @{}
    } | ConvertTo-Json -Compress
    New-TiitFixtureFile $legacyPath $legacyJson
    $invalid = @(
        '{"gitDirectory": "relative folder"}',
        '{"managedHermesInstallDirectory": {"unexpected": "value"}}',
        '{"gcmDirectory": ["C:\\nested"]}',
        '{"gitDirectory": "C:\\Win;C:\\Injected"}'
    )
    foreach ($json in $invalid) {
        $invalidState = ConvertFrom-Json -InputObject $json
        $invalidState | Add-Member -NotePropertyName hermesBin -NotePropertyValue $hermesDirectory
        if (!$invalidState.gitDirectory) { $invalidState | Add-Member -NotePropertyName gitDirectory -NotePropertyValue $systemGitDirectory }
        $rejected = $false
        try { [void](Get-TiitLaunchPaths $invalidState) } catch { $rejected = $true }
        Assert-TiitFixture $rejected "Invalid launcher metadata was accepted: $json"
    }

    $readerFixture = Join-Path $fixtureRoot 'launch path fixture.ps1'
    New-TiitFixtureFile $readerFixture @'
param([string]$Launcher, [string]$StatePath, [string]$ExpectedHermes, [string]$ExpectedGit)
$ErrorActionPreference = 'Stop'
. $Launcher
$state = Get-Content -LiteralPath $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
$paths = @(Get-TiitLaunchPaths $state)
if ($paths.Count -ne 2 -or $paths[0] -cne $ExpectedHermes -or $paths[1] -cne $ExpectedGit) {
    throw 'Unexpected launch paths from registered state.'
}
if (Get-TiitLaunchDirectory $state.hermesHome 'hermesHome' -Optional) { throw 'Legacy empty Hermes home was not ignored.' }
'paths-ok'
'@
    $readers = @($shell, (Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source) |
        Where-Object { $_ } | Select-Object -Unique
    foreach ($reader in $readers) {
        foreach ($config in @($statePath, $legacyPath)) {
            $probe = Invoke-TiitProcess $reader @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File',
                $readerFixture, $launcher, $config, $hermesDirectory, $systemGitDirectory)
            Assert-TiitFixture ($probe.Code -eq 0 -and $probe.Text -eq 'paths-ok') 'Native launcher could not read the registered or legacy system Git paths.'
        }
    }
    $script:HermesInstallDirectory = Join-Path $integrationRoot 'managed\hermes-agent'
    $managedTools = Join-Path (Split-Path -Parent $script:HermesInstallDirectory) 'tools'
    New-TiitFixtureFile (Join-Path $managedTools 'facts.json') '{"packages":{"git":{"entry":"git-fixture"}}}'
    New-TiitFixtureFile (Join-Path $managedTools 'git-fixture\cmd\git.exe')
    $managedGitDirectory = Join-Path $managedTools 'git-fixture\cmd'
    $script:UsesManagedHermesGit = $true
    Register-TiitLaunch $integrationRoot $integrationCheckout
    $registeredManaged = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
    Assert-TiitFixture ($registeredManaged.managedHermesInstallDirectory -ceq $script:HermesInstallDirectory -and
        $registeredManaged.PSObject.Properties.Name -notcontains 'gitDirectory') 'Managed Git and system Git locations were mixed.'
    foreach ($reader in $readers) {
        $probe = Invoke-TiitProcess $reader @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File',
            $readerFixture, $launcher, $statePath, $hermesDirectory, $managedGitDirectory)
        Assert-TiitFixture ($probe.Code -eq 0 -and $probe.Text -eq 'paths-ok') 'Native launcher did not read the separately registered managed Git path.'
    }
    Copy-Item -LiteralPath (Join-Path $script:PayloadDirectory 'Launch.ps1') -Destination (Join-Path $integrationCheckout 'packaging\Launch.ps1') -Force
    New-TiitFixtureFile (Join-Path $integrationCheckout 'panel.ps1') @'
[IO.File]::WriteAllText((Join-Path (Get-Location).Path 'panel-launch.txt'), [Threading.Thread]::CurrentThread.GetApartmentState())
'@
    $panelLaunch = Invoke-TiitProcess $shell @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $launcher)
    $panelReceipt = Join-Path $integrationCheckout 'panel-launch.txt'
    Assert-TiitFixture ($panelLaunch.Code -eq 0 -and (Test-Path -LiteralPath $panelReceipt -PathType Leaf) -and
        [IO.File]::ReadAllText($panelReceipt) -ceq 'STA') 'The registered launcher did not open the panel in its checkout without VBScript.'
    $links = @(Get-ChildItem -LiteralPath $testPrograms -Filter '*.lnk')
    Assert-TiitFixture ($links.Count -eq 2) 'The real COM registration did not create both shortcuts.'
    $shortcuts = @($links | ForEach-Object { [HermesTiit.WindowsShortcuts]::Read($_.FullName) })
    Assert-TiitFixture (@($shortcuts | Where-Object { !(Test-TiitSameWindowsPath $_.TargetPath $shell) }).Count -eq 0) 'A shortcut has the wrong target.'
    $installedIcon = Join-Path $integrationRoot 'Hermes-TIIT.ico'
    $sourceIcon = Join-Path (Split-Path -Parent $PSScriptRoot) 'assets\Hermes-TIIT.ico'
    Assert-TiitFixture ((Test-Path -LiteralPath $installedIcon -PathType Leaf) -and
        (Get-FileHash -LiteralPath $installedIcon).Hash -eq (Get-FileHash -LiteralPath $sourceIcon).Hash) 'The installer did not embed and install the source icon.'
    Assert-TiitFixture (@($shortcuts | Where-Object { !(Test-TiitSameWindowsPath $_.IconPath $installedIcon) }).Count -eq 0) 'Start Menu shortcuts do not use the installed brand icon.'
    Assert-TiitFixture (@($shortcuts | Where-Object WorkingDirectory -cne $integrationRoot).Count -eq 0) 'A shortcut lost its Unicode working directory.'
    $desktopLink = Join-Path $testDesktop 'Hermes TIIT.lnk'
    $desktopShortcut = [HermesTiit.WindowsShortcuts]::Read($desktopLink)
    Assert-TiitFixture ((Test-TiitSameWindowsPath $desktopShortcut.TargetPath $shell) -and
        (Test-TiitSameWindowsPath $desktopShortcut.IconPath $installedIcon)) 'The installer did not create its branded desktop shortcut.'
    $loginLink = Join-Path $testPrograms 'Вход в GitHub — Hermes TIIT.lnk'
    $loginShortcut = [HermesTiit.WindowsShortcuts]::Read($loginLink)
    $launchPath = Join-Path $integrationRoot 'Launch.ps1'
    Assert-TiitFixture ($loginShortcut.Arguments -ceq "-NoProfile -NoExit -ExecutionPolicy Bypass -File `"$launchPath`" -GitHubLogin") 'The interactive login shortcut lost its Unicode argument.'
    Assert-TiitFixture ($loginShortcut.Description -ceq 'Вход в GitHub для синхронизации личного опыта') 'The shortcut description lost Unicode characters.'
    Assert-TiitFixture ((Get-ItemPropertyValue -LiteralPath $script:FixtureRegistry -Name InstallLocation) -eq $integrationRoot) 'The real Windows Apps registration is missing.'

    [HermesTiit.WindowsShortcuts]::Write($loginLink, $shell, '-NoExit', $integrationRoot, 'Чужой ярлык')
    $foreignHash = (Get-FileHash -LiteralPath $loginLink).Hash
    $foreignRefused = $false
    try { Register-TiitLaunch $integrationRoot $integrationCheckout }
    catch { $foreignRefused = $_.Exception.Data['TiitInstallExitCode'] -eq 1 }
    Assert-TiitFixture ($foreignRefused -and (Get-FileHash -LiteralPath $loginLink).Hash -eq $foreignHash) 'Repeating installation changed a foreign shortcut with a Unicode name.'

    $updatedLauncher = @'
param([string]$InstallRoot, [switch]$GitHubLogin)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::Out.WriteLine([int]$GitHubLogin.IsPresent)
[Console]::Out.WriteLine($InstallRoot)
'@
    New-TiitFixtureFile (Join-Path $integrationCheckout 'packaging\Launch.ps1') $updatedLauncher
    $launched = Invoke-TiitProcess $shell @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $integrationRoot 'Launch.ps1'), '-GitHubLogin')
    Assert-TiitFixture ($launched.Code -eq 0 -and $launched.Text -match ('^1\r?\n' + [regex]::Escape($integrationRoot) + '$')) 'Installed shim did not run the current checkout launcher.'
    [HermesTiit.WindowsShortcuts]::Write($loginLink, $shell, $loginShortcut.Arguments, $integrationRoot, $loginShortcut.Description)
    $foreignPanel = Join-Path $testPrograms 'Hermes TIIT.lnk'
    [HermesTiit.WindowsShortcuts]::Write($foreignPanel, $shell, '-NoExit', $integrationRoot, 'Чужой ярлык')
    $foreignPanelHash = (Get-FileHash -LiteralPath $foreignPanel).Hash
    $removalFixture = Join-Path $fixtureRoot 'uninstall fixture.ps1'
    New-TiitFixtureFile $removalFixture @'
param([string]$Root, [string]$Key, [string]$Programs, [string]$Desktop)
$ErrorActionPreference = 'Stop'
. (Join-Path $Root 'Uninstall.ps1')
Remove-TiitIntegration $Root $Key $Programs $Desktop
'@
    $removal = Invoke-TiitProcess $shell @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File',
        $removalFixture, $integrationRoot, $script:FixtureRegistry, $testPrograms, $testDesktop)
    Assert-TiitFixture ($removal.Code -eq 0 -and !(Test-Path -LiteralPath $script:FixtureRegistry) -and !(Test-Path -LiteralPath $loginLink)) 'Windows removal left the owned registration or Unicode shortcut.'
    Assert-TiitFixture (!(Test-Path -LiteralPath $desktopLink)) 'Windows removal left the managed desktop shortcut.'
    Assert-TiitFixture ((Get-FileHash -LiteralPath $foreignPanel).Hash -eq $foreignPanelHash) 'Windows removal changed the foreign shortcut.'
    Assert-TiitFixture (!(Test-Path -LiteralPath (Join-Path $integrationRoot 'Shortcuts.cs'))) 'Windows removal left the installed shortcut helper.'
    Assert-TiitFixture (!(Test-Path -LiteralPath (Join-Path $integrationRoot 'Hermes-TIIT.ico'))) 'Windows removal left the installed brand icon.'
    Assert-TiitFixture ((Test-Path -LiteralPath $integrationCheckout) -and !(Test-Path -LiteralPath (Join-Path $integrationRoot 'Launch.ps1'))) 'Windows removal did not preserve the checkout and remove its integration.'
    Remove-Item -LiteralPath $foreignPanel
    $registerWindowsIntegration = ${function:Register-TiitLaunch}

    function Reset-TiitFixture([string]$Name) {
        $env:LOCALAPPDATA = Join-Path $fixtureRoot $Name
        $env:HERMES_HOME = Join-Path $env:LOCALAPPDATA 'hermes'
        $script:FixtureHermes = Join-Path $env:HERMES_HOME 'bin\hermes.exe'
        $script:FixtureGit = Join-Path $env:LOCALAPPDATA 'external\cmd\git.exe'
        $script:InstallRoot = Join-Path $env:LOCALAPPDATA 'Programs\Hermes-TIIT'
        $script:ManagedCheckout = Join-Path $script:InstallRoot 'app'
        $script:Version = '0.23.6'
        $script:VersionDetails = ' (fixture)'
        $script:PythonExists = $true
        $script:ProfileSource = ''
        $script:InterruptedProfile = $null
        $script:ForeignOrigin = $false
        $script:Dirty = $false
        $script:Branch = 'main'
        $script:GcmExists = $true
        $script:GcmAssetFails = $false
        $script:FixtureSupported = $true
        $script:LegacyRemoteSupports = $false
        $script:BootstrapCode = 0
        $script:UpdateCode = 0
        $script:RepairCode = 0
        $script:PostUpdateDirty = $false
        $script:FixtureRevision = 'a' * 40
        $script:ReportedRevision = $script:FixtureRevision
        $script:UseWindowsIntegration = $false
        $script:Calls = New-Object 'Collections.Generic.List[string]'
        New-TiitFixtureFile $script:FixtureGit
    }

    function Get-TiitApplication([string]$Name) {
        if ($Name -eq 'git' -and (Test-Path -LiteralPath $script:FixtureGit)) { return $script:FixtureGit }
    }

    function Get-TiitHermesPython([string]$InstallDirectory) {
        if ($script:PythonExists -and $InstallDirectory -eq (Join-Path $env:HERMES_HOME 'hermes-agent')) {
            return (Join-Path $InstallDirectory 'tools\python.exe')
        }
    }

    function Get-TiitAsset([string]$Url, [string]$Name, [string]$Sha256 = '') {
        $script:Calls.Add($Name)
        $file = Join-Path $script:Scratch $Name
        if ($Url -ceq $script:HermesBootstrap -and $Name -eq 'hermes-bootstrap.ps1') { New-TiitFixtureFile $file }
        elseif ($Name -match '^gcm-win-(x64|arm64)-3\.0\.1\.zip$' -and $Sha256 -match '^[a-f0-9]{64}$') {
            if ($script:GcmAssetFails) { throw 'fake output with secret CANARY-CREDENTIAL' }
            $fakePackage = Join-Path $script:Scratch 'fake-gcm\git-credential-manager.exe'
            New-TiitFixtureFile $fakePackage
            Compress-Archive -LiteralPath $fakePackage -DestinationPath $file
        } elseif ($Name -match '^PortableGit-2\.56\.1-(64-bit|arm64)\.7z\.exe$' -and $Sha256 -match '^[a-f0-9]{64}$') {
            New-TiitFixtureFile $file
        } elseif ($Url -match '^https://raw\.githubusercontent\.com/' -and $script:LegacyRemoteSupports) {
            New-TiitFixtureFile $file
        } else { throw "Unexpected fixture download: $Url" }
        return $file
    }

    $realProcess = ${function:Invoke-TiitProcess}
    function Invoke-TiitProcess([string]$File, [string[]]$Arguments, [int]$Seconds = 35, [hashtable]$Environment = @{},
        [switch]$PortableGitExtractor) {
        Assert-TiitFixture ($Seconds -gt 0) 'A child process has no deadline.'
        if ($PortableGitExtractor) {
            New-TiitFixtureFile (Join-Path $Arguments[0] 'cmd\git.exe')
            return @{ Code = 0; Text = '' }
        }
        if ($File -eq $script:FixtureHermes) {
            if ($Arguments[0] -eq '--version') {
                return @{ Code = 0; Text = "Hermes Agent v$($script:Version)$($script:VersionDetails)`nInstall directory: $env:HERMES_HOME\hermes-agent" }
            }
            if ($Arguments[2] -eq '--help') { return @{ Code = 0; Text = "usage: hermes profile $($Arguments[1]) --yes" } }
            if ($script:InterruptedProfile) {
                if ($Arguments[1] -eq 'show') { return @{ Code = 0; Text = "Path: $script:InterruptedProfile" } }
                if ($Arguments[1] -eq 'info') { return @{ Code = 1; Text = 'Profile manifest unavailable.' } }
            }
            if ($Arguments[1] -eq 'show' -and !$script:ProfileSource) {
                return @{ Code = 1; Text = "Error: Profile 'tiit' does not exist." }
            }
            return @{ Code = 0; Text = "Source: $script:ProfileSource" }
        }
        if ($File -eq $script:PowerShell) {
            if ($Arguments[5] -like '*hermes-bootstrap.ps1') {
                $script:Calls.Add('bootstrap')
                Assert-TiitFixture ($Arguments[6..8] -join ' ' -eq '-NonInteractive -Channel stable') 'Unexpected Hermes bootstrap flags.'
                Assert-TiitFixture ($env:LOCALAPPDATA -eq (Split-Path -Parent $env:HERMES_HOME)) 'Bootstrap child would inherit the wrong local application data directory.'
                if ($script:BootstrapCode -eq 0) { New-TiitFixtureFile $script:FixtureHermes }
                return @{ Code = $script:BootstrapCode; Text = 'CANARY-CREDENTIAL' }
            }
            if ($Arguments[5] -like '*update.ps1') {
                $script:Calls.Add('updater')
                Assert-TiitFixture ($Environment['GIT_ALLOW_PROTOCOL'] -eq 'https') 'Updater is missing the restricted public Git environment.'
                if ($script:LegacyRemoteSupports) { New-TiitFixtureCheckout (Split-Path -Parent $Arguments[5]) }
                if ($script:PostUpdateDirty) { $script:Dirty = $true }
                return @{ Code = $script:UpdateCode; Text = ('{"ok":true,"revision":"' + $script:ReportedRevision + '"}') }
            }
            if ($Arguments[5] -like '*setup.ps1') {
                $script:Calls.Add('repair')
                Assert-TiitFixture ($Arguments.Count -eq 7 -and $Arguments[6] -ceq '-Update' -and
                    $Arguments[5] -ceq (Join-Path $script:ProfileSource 'setup.ps1')) 'Repair did not call the active checkout setup with -Update.'
                Assert-TiitFixture ($Environment['GIT_ALLOW_PROTOCOL'] -eq 'https') 'Repair lost the restricted public Git environment.'
                return @{ Code = $script:RepairCode; Text = 'CANARY-CREDENTIAL' }
            }
        }
        if ((Split-Path -Leaf $File) -eq 'git.exe') {
            if ($Arguments[0] -eq '--version') { return @{ Code = 0; Text = 'git version 2.56.1' } }
            if ($Arguments[0] -eq 'credential-manager') {
                $capability = $script:GcmExists -or (
                    (Test-Path -LiteralPath (Join-Path $script:InstallRoot 'gcm\git-credential-manager.exe')) -and
                    ($env:Path -split ';') -contains (Join-Path $script:InstallRoot 'gcm'))
                if ($capability) { return @{ Code = 0; Text = '3.0.1' } }
                return @{ Code = 1; Text = '' }
            }
            if ($Arguments[0] -eq 'clone') {
                Assert-TiitFixture ($Arguments[-2] -ceq $script:TiitOrigin) 'Clone was not targeted at the canonical origin.'
                Assert-TiitFixture ($Environment['GIT_CONFIG_NOSYSTEM'] -eq '1' -and $Environment['GIT_CONFIG_GLOBAL'] -eq 'NUL') 'Clone trusts external Git URL rewrites.'
                $script:Calls.Add('clone')
                New-TiitFixtureCheckout $Arguments[-1] $script:FixtureSupported
                return @{ Code = 0; Text = '' }
            }
            if ($Arguments[0] -eq '-C') {
                $directory = $Arguments[1]
                switch ($Arguments[2]) {
                    'rev-parse' {
                        if ($Arguments[-1] -eq 'HEAD') { return @{ Code = 0; Text = $script:FixtureRevision } }
                        return @{ Code = 0; Text = $directory }
                    }
                    { $_ -in 'config', 'remote' } {
                        if ($script:ForeignOrigin) { return @{ Code = 0; Text = 'https://github.com/example/not-tiit.git' } }
                        return @{ Code = 0; Text = $script:TiitOrigin }
                    }
                    'branch' { return @{ Code = 0; Text = $script:Branch } }
                    'status' {
                        if ($script:Dirty) { return @{ Code = 0; Text = ' M SOUL.md' } }
                        return @{ Code = 0; Text = '' }
                    }
                    'ls-files' {
                        if (Test-Path -LiteralPath (Join-Path $directory $Arguments[-1])) { return @{ Code = 0; Text = $Arguments[-1] } }
                        return @{ Code = 1; Text = '' }
                    }
                }
            }
        }
        throw 'Unexpected child process in installer fixture.'
    }

    function Register-TiitLaunch([string]$Root, [string]$Checkout) {
        Assert-TiitFixture ($Root -eq $script:InstallRoot) 'Launcher target escaped fixture.'
        $script:Calls.Add('shortcut')
        $script:LaunchCheckout = $Checkout
        if ($script:UseWindowsIntegration) { & $registerWindowsIntegration $Root $Checkout }
    }

    function Write-TiitInstallStatus([string]$Message) {
        Assert-TiitFixture ($Message -notmatch 'CANARY-CREDENTIAL') 'A raw process or exception escaped into the log.'
        $script:LastMessage = $Message
    }

    Reset-TiitFixture 'new-install'
    $script:GcmExists = $false
    Assert-TiitFixture ((Invoke-TiitInstaller) -eq 0) "New installation failed: $script:LastMessage"
    Assert-TiitFixture (($script:Calls -join ',') -match 'hermes-bootstrap\.ps1,bootstrap,gcm-win-(x64|arm64)-3\.0\.1\.zip,clone,updater,shortcut') 'First install did not complete dependency and clone steps.'
    Assert-TiitFixture ($script:LaunchCheckout -eq $script:ManagedCheckout) 'Managed checkout did not reach the launcher.'
    Assert-TiitFixture (@(Get-ChildItem -LiteralPath $script:InstallRoot -Directory -Filter 'install-*').Count -eq 0) 'A staging directory was left after successful install.'

    $script:Calls.Clear()
    $script:ProfileSource = $script:ManagedCheckout
    Assert-TiitFixture ((Invoke-TiitInstaller) -eq 0) 'Repeat installation failed.'
    Assert-TiitFixture (($script:Calls -join ',') -eq 'updater,shortcut') 'Repeat installation duplicated dependencies or the clone.'

    $script:Calls.Clear()
    $lock = [IO.File]::Open((Join-Path $script:InstallRoot 'install.lock'), 'Open', 'ReadWrite', 'None')
    try { Assert-TiitFixture ((Invoke-TiitInstaller) -eq 1 -and $script:Calls.Count -eq 0) 'Concurrent installation was not stopped.' }
    finally { $lock.Dispose() }

    $script:Dirty = $true
    Assert-TiitFixture ((Invoke-TiitInstaller) -eq 1 -and $script:Calls.Count -eq 0) 'Dirty checkout reached updater.'
    $script:Dirty = $false
    $script:Branch = 'feature'
    Assert-TiitFixture ((Invoke-TiitInstaller) -eq 1 -and $script:Calls.Count -eq 0) 'Non-main checkout reached updater.'
    $script:Branch = 'main'
    $script:ForeignOrigin = $true
    Assert-TiitFixture ((Invoke-TiitInstaller) -eq 1 -and $script:Calls.Count -eq 0) 'Foreign origin reached updater.'

    Reset-TiitFixture 'recover-interrupted-profile'
    New-TiitFixtureFile $script:FixtureHermes
    Assert-TiitFixture ((Invoke-TiitInstaller) -eq 0) 'Managed fixture install failed.'
    $script:Calls.Clear()
    $script:InterruptedProfile = Join-Path $env:HERMES_HOME 'profiles\tiit'
    Assert-TiitFixture ((Invoke-TiitInstaller) -eq 1 -and $script:Calls.Count -eq 0) 'Unknown damaged profile reached updater.'
    New-TiitFixtureFile (Join-Path $env:HERMES_HOME 'profiles\.tiit-update-pending\receipt.json')
    Assert-TiitFixture ((Invoke-TiitInstaller) -eq 0 -and ($script:Calls -join ',') -eq 'updater,shortcut') 'Recovery did not reach managed updater.'

    Reset-TiitFixture 'local-data-fallback'
    $script:FixtureLocalData = $env:LOCALAPPDATA
    function Get-TiitWindowsLocalDataDirectory { $script:FixtureLocalData }
    $env:LOCALAPPDATA = $null
    Assert-TiitFixture ((Invoke-TiitInstaller) -eq 0 -and !$env:LOCALAPPDATA) 'Windows known-folder fallback did not prepare and restore LOCALAPPDATA.'

    Reset-TiitFixture 'owner-source'
    New-TiitFixtureFile $script:FixtureHermes
    $script:ProfileSource = Join-Path $env:LOCALAPPDATA 'existing clone'
    New-TiitFixtureCheckout $script:ProfileSource
    Assert-TiitFixture ((Invoke-TiitInstaller) -eq 0 -and $script:LaunchCheckout -eq $script:ProfileSource) 'Owned profile source was not reused.'
    Assert-TiitFixture (($script:Calls -join ',') -eq 'updater,shortcut') 'A second clone was created for an existing profile.'

    Reset-TiitFixture 'foreign-profile'
    New-TiitFixtureFile $script:FixtureHermes
    $script:ProfileSource = 'https://github.com/example/foreign-profile.git'
    Assert-TiitFixture ((Invoke-TiitInstaller) -eq 1 -and $script:Calls.Count -eq 0) 'A foreign profile was changed.'

    Reset-TiitFixture 'foreign-directory'
    $sentinel = Join-Path $script:InstallRoot 'foreign.txt'
    New-TiitFixtureFile $sentinel 'keep'
    Assert-TiitFixture ((Invoke-TiitInstaller) -eq 1 -and [IO.File]::ReadAllText($sentinel) -eq 'keep') 'Foreign installation files were changed.'
    Assert-TiitFixture ($script:Calls.Count -eq 0) 'Foreign installation triggered dependency setup.'

    Reset-TiitFixture 'old-hermes'
    New-TiitFixtureFile $script:FixtureHermes
    $script:Version = '0.23.3'
    Assert-TiitFixture ((Invoke-TiitInstaller) -eq 1 -and $script:Calls.Count -eq 0) 'Existing incompatible Hermes was overwritten.'

    Reset-TiitFixture 'stable-hermes-build'
    New-TiitFixtureFile $script:FixtureHermes
    $script:Version = '0.23.4+1075.g45e9584'
    $script:VersionDetails = ' (2026.9.24) · stable'
    Assert-TiitFixture ((Invoke-TiitInstaller) -eq 0 -and ($script:Calls -join ',') -eq 'clone,updater,shortcut') 'Stable managed Hermes with build metadata was rejected or overwritten.'

    foreach ($badVersion in @('0.23.3+1075.g45e9584', '0.23.4-rc.1+1075.g45e9584', '0.23.4+1075..g45e9584',
        '0.23.4garbage', '0.23.4.1', '0.23.4+')) {
        Reset-TiitFixture ('bad-version-' + [guid]::NewGuid().ToString('N'))
        New-TiitFixtureFile $script:FixtureHermes
        $script:Version = $badVersion
        Assert-TiitFixture ((Invoke-TiitInstaller) -eq 1 -and $script:Calls.Count -eq 0) "Invalid Hermes version reached dependency setup: $badVersion."
    }

    Reset-TiitFixture 'missing-python'
    New-TiitFixtureFile $script:FixtureHermes
    $script:PythonExists = $false
    Assert-TiitFixture ((Invoke-TiitInstaller) -eq 1 -and $script:Calls.Count -eq 0) 'Missing Hermes Python was accepted.'

    Reset-TiitFixture 'bootstrap-fail'
    $script:BootstrapCode = 29
    Assert-TiitFixture ((Invoke-TiitInstaller) -eq 29) 'Hermes bootstrap failure code was lost.'
    Assert-TiitFixture (($script:Calls -join ',') -eq 'hermes-bootstrap.ps1,bootstrap') 'Installation continued after Hermes failure.'

    Reset-TiitFixture 'missing-gcm'
    New-TiitFixtureFile $script:FixtureHermes
    $script:GcmExists = $false
    $script:GcmAssetFails = $true
    Assert-TiitFixture ((Invoke-TiitInstaller) -eq 1 -and $script:Calls.Count -eq 1) 'GCM dependency failure was accepted.'

    Reset-TiitFixture 'managed-git'
    New-TiitFixtureFile $script:FixtureHermes
    Remove-Item -LiteralPath $script:FixtureGit
    New-TiitFixtureFile (Join-Path $env:HERMES_HOME 'tools\facts.json') '{"packages":{"git":{"entry":"git-fixture"}}}'
    New-TiitFixtureFile (Join-Path $env:HERMES_HOME 'tools\git-fixture\cmd\git.exe')
    Assert-TiitFixture ((Invoke-TiitInstaller) -eq 0 -and ($script:Calls -join ',') -eq 'clone,updater,shortcut') 'Managed Git alongside hermes-agent was not reused.'
    Assert-TiitFixture $script:UsesManagedHermesGit 'Managed Git was recorded as a static dependency.'
    $fixtureHermesBin = Split-Path -Parent $script:FixtureHermes
    $state = @{ hermesBin = $fixtureHermesBin; managedHermesInstallDirectory = (Join-Path $env:HERMES_HOME 'hermes-agent') }
    New-TiitFixtureFile (Join-Path $env:HERMES_HOME 'tools\facts.json') '{"packages":{"git":{"entry":"git-replaced"}}}'
    $gitDirectory = Join-Path $env:HERMES_HOME 'tools\git-replaced\cmd'
    New-TiitFixtureFile (Join-Path $gitDirectory 'git.exe')
    Assert-TiitFixture (((Get-TiitLaunchPaths $state) -join ';') -ceq "$fixtureHermesBin;$gitDirectory") 'Launcher did not follow the current Hermes Git entry.'

    Reset-TiitFixture 'portable-git'
    New-TiitFixtureFile $script:FixtureHermes
    Remove-Item -LiteralPath $script:FixtureGit
    Assert-TiitFixture ((Invoke-TiitInstaller) -eq 0) 'Portable Git fallback did not work.'
    Assert-TiitFixture (($script:Calls -join ',') -match '^PortableGit-.*\.7z\.exe,clone,updater,shortcut$') 'Portable Git fallback did not get its release.'

    Reset-TiitFixture 'published-unsupported'
    New-TiitFixtureFile $script:FixtureHermes
    $script:FixtureSupported = $false
    Assert-TiitFixture ((Invoke-TiitInstaller) -eq 1 -and ($script:Calls -join ',') -eq 'clone') 'Legacy published main reached profile setup.'
    Assert-TiitFixture (!(Test-Path -LiteralPath $script:ManagedCheckout)) 'Unsupported clone was installed at the stable path.'

    Reset-TiitFixture 'legacy-existing'
    New-TiitFixtureFile $script:FixtureHermes
    $script:ProfileSource = Join-Path $env:LOCALAPPDATA 'existing clone'
    New-TiitFixtureCheckout $script:ProfileSource $false
    $script:LegacyRemoteSupports = $true
    Assert-TiitFixture ((Invoke-TiitInstaller) -eq 0) 'Legacy installed clone did not reach its existing updater.'
    Assert-TiitFixture (($script:Calls -join ',') -eq 'published-runtime.ps1,updater,shortcut') 'Legacy clone was not updated by the normal entry point.'

    Reset-TiitFixture 'updater-fail'
    New-TiitFixtureFile $script:FixtureHermes
    $script:UpdateCode = 31
    Assert-TiitFixture ((Invoke-TiitInstaller) -eq 31 -and $script:Calls -notcontains 'shortcut') 'Updater failure did not propagate.'
    Assert-TiitFixture (Test-Path -LiteralPath $script:ManagedCheckout -PathType Container) 'Installer lost a staged app required for retry.'

    Reset-TiitFixture 'repair-and-reinstall'
    New-TiitFixtureFile $script:FixtureHermes
    $script:UseWindowsIntegration = $true
    Assert-TiitFixture ((Invoke-TiitInstaller) -eq 0) "Registration fixture installation failed: $script:LastMessage"
    $script:ProfileSource = $script:ManagedCheckout
    $preservedFiles = @('config.yaml', '.env', 'state.db', 'skills\personal\SKILL.md', 'projects\sample.txt') |
        ForEach-Object { Join-Path $env:HERMES_HOME "profiles\tiit\$_" }
    foreach ($path in $preservedFiles) { New-TiitFixtureFile $path ('keep-' + [guid]::NewGuid().ToString('N')) }
    $originalHashes = (Get-FileHash -LiteralPath $preservedFiles).Hash -join ','

    $script:Calls.Clear()
    $script:UpdateCode = 31
    Assert-TiitFixture ((Invoke-TiitInstaller -Repair) -eq 31 -and ($script:Calls -join ',') -eq 'updater') 'Repair proceeded after updater failure.'
    $script:UpdateCode = 0
    $script:Calls.Clear()
    $script:PostUpdateDirty = $true
    Assert-TiitFixture ((Invoke-TiitInstaller -Repair) -eq 1 -and ($script:Calls -join ',') -eq 'updater') 'Repair proceeded after a local change during update.'
    $script:PostUpdateDirty = $false
    $script:Dirty = $false
    $script:Calls.Clear()
    $script:ReportedRevision = 'b' * 40
    Assert-TiitFixture ((Invoke-TiitInstaller -Repair) -eq 1 -and ($script:Calls -join ',') -eq 'updater') 'Repair proceeded on a revision different from the one verified by updater.'
    $script:ReportedRevision = $script:FixtureRevision

    Remove-Item -LiteralPath (Join-Path $testPrograms 'Hermes TIIT.lnk')
    $script:Calls.Clear()
    $script:RepairCode = 37
    Assert-TiitFixture ((Invoke-TiitInstaller -Repair) -eq 37 -and ($script:Calls -join ',') -eq 'updater,repair' -and
        !(Test-Path -LiteralPath (Join-Path $testPrograms 'Hermes TIIT.lnk'))) 'A failed repair lost the child exit code or rewrote registration.'
    $script:Calls.Clear()
    $script:RepairCode = 0
    Assert-TiitFixture ((Invoke-TiitInstaller -Repair) -eq 0 -and ($script:Calls -join ',') -eq 'updater,repair,shortcut' -and
        (Test-Path -LiteralPath (Join-Path $testPrograms 'Hermes TIIT.lnk'))) 'Retry did not reapply the current setup and restore registration.'

    $script:Scratch = $fixtureRoot
    $removed = & $realProcess $shell @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File',
        $removalFixture, $script:InstallRoot, $script:FixtureRegistry, $testPrograms, $testDesktop)
    Assert-TiitFixture ($removed.Code -eq 0 -and !(Test-Path -LiteralPath $script:FixtureRegistry) -and
        !(Test-Path -LiteralPath (Join-Path $testPrograms 'Hermes TIIT.lnk')) -and
        (Test-Path -LiteralPath $script:ManagedCheckout)) 'Removing the repaired application did not preserve its checkout and remove registration.'
    $script:Calls.Clear()
    Assert-TiitFixture ((Invoke-TiitInstaller) -eq 0 -and ($script:Calls -join ',') -eq 'updater,shortcut' -and
        (Test-Path -LiteralPath $script:FixtureRegistry) -and
        (Test-Path -LiteralPath (Join-Path $testPrograms 'Hermes TIIT.lnk'))) 'Reinstall after removal did not reuse the existing checkout and restore registration.'
    Assert-TiitFixture (((Get-FileHash -LiteralPath $preservedFiles).Hash -join ',') -ceq $originalHashes) 'Maintenance or removal changed personal fixture files.'
    Write-Output 'Installer checks passed: fresh install, repair, retry, removal and reinstall, lock, managed dependencies, conflicts, legacy upgrade, exit codes, and Windows integration.'
} finally {
    if (Test-Path -LiteralPath $script:FixtureRegistry) { Remove-Item -LiteralPath $script:FixtureRegistry -Force }
    if (Test-Path -LiteralPath $fixtureRegistryParent) { Remove-Item -LiteralPath $fixtureRegistryParent -Force }
    if (Test-Path -LiteralPath $fixtureRegistryRoot) { Remove-Item -LiteralPath $fixtureRegistryRoot -Force }
    $env:LOCALAPPDATA = $oldLocalData
    $env:HERMES_HOME = $oldHermesHome
    $target = Get-Item -LiteralPath $fixtureRoot -Force -ErrorAction SilentlyContinue
    if ($target -and (Split-Path -Parent $target.FullName) -eq $temp -and
        $target.Name -match '^Hermes TIIT test [a-f0-9]{32}$' -and
        !($target.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        Remove-Item -LiteralPath $target.FullName -Recurse -Force
    }
}
