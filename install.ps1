#requires -Version 5.1
[CmdletBinding()]
param([switch]$Repair, [switch]$CleanInstall, [switch]$RemoveTiit, [switch]$ConfirmDataRemoval, [switch]$ResumeSync)

$script:TiitOrigin = 'https://github.com/TIgranprogram/hermes-tiit-config.git'
$script:HermesBootstrap = 'https://hermes-agent.nousresearch.com/install.ps1'
$script:Utf8 = [Text.UTF8Encoding]::new($false)

function Get-TiitInstallFileHash([string]$Path) {
    $algorithm = [Security.Cryptography.SHA256]::Create()
    $stream = $null
    try {
        $stream = [IO.File]::OpenRead($Path)
        return [BitConverter]::ToString($algorithm.ComputeHash($stream)).Replace('-', '')
    } finally {
        if ($stream) { $stream.Dispose() }
        $algorithm.Dispose()
    }
}

$script:Packages = @{
    AMD64 = @{
        Git = @('PortableGit-2.56.1-64-bit.7z.exe', '9dd04a608ceb5f6ab32a73709e0ecb159d211da71b697c45ff81f6dd0c6b49c7')
        Gcm = @('gcm-win-x64-3.0.1.zip', 'bc51abd9e613a856f909b5ea9244b5a265a4fc8a85383e2982d76034d80cfe3f')
    }
    ARM64 = @{
        Git = @('PortableGit-2.56.1-arm64.7z.exe', '0dca0d9f760924a7e6752235d7dd6eb1a9b508ee714b6ed15d89252e5a58c5c9')
        Gcm = @('gcm-win-arm64-3.0.1.zip', 'b282e6d8a2ec5047b420d28e895dc7db73529f9a98015a9ff9be31327c056d77')
    }
}

function Write-TiitInstallStatus([string]$Message) {
    [Console]::Out.WriteLine("TIIT-INSTALL $Message")
}

function Stop-TiitInstall([string]$Message, [int]$Code = 1) {
    $exception = [InvalidOperationException]::new($Message)
    $exception.Data['TiitInstallExitCode'] = $Code
    throw $exception
}

function Quote-TiitArgument([AllowEmptyString()][string]$Value) {
    return '"' + (($Value -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
}

function Invoke-TiitProcess([string]$File, [string[]]$Arguments, [int]$Seconds = 35, [hashtable]$Environment = @{},
    [switch]$PortableGitExtractor) {
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $File
    $start.Arguments = ($Arguments | ForEach-Object { Quote-TiitArgument $_ }) -join ' '
    if ($PortableGitExtractor) { $start.Arguments = '-o' + (Quote-TiitArgument $Arguments[0]) + ' -y' }
    if ([IO.Path]::GetExtension($File) -in '.bat', '.cmd') {
        # cmd expansion still processes percent signs inside a quoted command line.
        if (($File + $start.Arguments).Contains('%')) { throw 'Unsupported batch launcher path.' }
        $start.FileName = Join-Path $env:SystemRoot 'System32\cmd.exe'
        $start.Arguments = '/d /v:off /s /c "' + (Quote-TiitArgument $File) + ' ' + $start.Arguments + '"'
    }
    $start.WorkingDirectory = $script:Scratch
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = $script:Utf8
    foreach ($key in @($start.EnvironmentVariables.Keys)) {
        if ($key -match '^(GIT_|HERMES_REPO_URL$)') { $start.EnvironmentVariables.Remove($key) }
    }
    $start.EnvironmentVariables['GIT_TERMINAL_PROMPT'] = '0'
    $start.EnvironmentVariables['GCM_INTERACTIVE'] = 'Never'
    foreach ($key in $Environment.Keys) { $start.EnvironmentVariables[$key] = $Environment[$key] }
    $process = [Diagnostics.Process]::Start($start)
    try {
        $process.StandardInput.Close()
        $output = $process.StandardOutput.ReadToEndAsync()
        $errors = $process.StandardError.ReadToEndAsync()
        if (!$process.WaitForExit($Seconds * 1000)) {
            $killerStart = [Diagnostics.ProcessStartInfo]::new(
                (Join-Path $env:SystemRoot 'System32\taskkill.exe'), "/PID $($process.Id) /T /F")
            $killerStart.UseShellExecute = $false
            $killerStart.CreateNoWindow = $true
            $killer = [Diagnostics.Process]::Start($killerStart)
            try { [void]$killer.WaitForExit(5000) } finally { $killer.Dispose() }
            if (!$process.HasExited) { $process.Kill() }
            return [pscustomobject]@{ Code = 124; Text = '' }
        }
        [void][Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($output, $errors), 5000)
        return [pscustomobject]@{ Code = $process.ExitCode; Text = if ($output.IsCompleted) { $output.Result.Trim() } else { '' } }
    } finally { $process.Dispose() }
}

function Invoke-TiitGit([string[]]$Arguments, [int]$Seconds = 35) {
    Invoke-TiitProcess $script:Git $Arguments $Seconds $script:PublicGitEnvironment
}

function Get-TiitGitText([string[]]$Arguments) {
    $result = Invoke-TiitGit $Arguments
    if ($result.Code -eq 0) { return $result.Text }
}

function Get-TiitApplication([string]$Name) {
    $command = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($command -and $command.Source -notmatch '(?i)\\WindowsApps\\') { return $command.Source }
}

function Add-TiitPath([string]$Directory) {
    $env:Path = (@($Directory) + @($env:Path -split ';' | Where-Object { $_ -and $_ -ne $Directory })) -join ';'
}

function Assert-TiitPlainEntry([string]$Path, [bool]$Directory) {
    $entry = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($entry -and ($entry.PSIsContainer -ne $Directory -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint))) {
        Stop-TiitInstall 'Установка остановлена: служебный путь занят файлом или ссылкой другого приложения.'
    }
}

function Get-TiitAsset([string]$Url, [string]$Name, [string]$Sha256 = '') {
    $destination = Join-Path $script:Scratch $Name
    $oldProtocols = [Net.ServicePointManager]::SecurityProtocol
    try {
        [Net.ServicePointManager]::SecurityProtocol = $oldProtocols -bor [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $destination -TimeoutSec 180
    } finally { [Net.ServicePointManager]::SecurityProtocol = $oldProtocols }
    if ($Sha256 -and (Get-TiitInstallFileHash $destination) -ne $Sha256) {
        Stop-TiitInstall 'Контрольная сумма зависимости не совпала. Полученный файл не запущен.'
    }
    return $destination
}

function Get-TiitHermes([string]$HermesHome) {
    $explicit = Join-Path $HermesHome 'bin\hermes.exe'
    if (Test-Path -LiteralPath $explicit -PathType Leaf) { return $explicit }
    return Get-TiitApplication 'hermes'
}

function Initialize-TiitHermes([string]$HermesHome) {
    $hermes = Get-TiitHermes $HermesHome
    if (!$hermes) {
        if (Test-Path -LiteralPath (Join-Path $HermesHome 'hermes-agent')) {
            Stop-TiitInstall 'Найдены файлы Hermes без рабочего CLI. Восстановите текущую установку Hermes и повторите запуск.'
        }
        Write-TiitInstallStatus 'Загружаю и запускаю официальный установщик Hermes Agent.'
        $bootstrap = Get-TiitAsset $script:HermesBootstrap 'hermes-bootstrap.ps1'
        $result = Invoke-TiitProcess $script:PowerShell @(
            '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $bootstrap,
            '-NonInteractive', '-Channel', 'stable'
        ) 1800
        if ($result.Code -ne 0) {
            Stop-TiitInstall ('Официальный установщик Hermes завершился с кодом {0}. Повторите запуск после устранения причины.' -f $result.Code) $result.Code
        }
        $hermes = Get-TiitHermes $HermesHome
        if (!$hermes) { Stop-TiitInstall 'Установщик Hermes завершился, но рабочий CLI не найден.' }
    } else {
        Write-TiitInstallStatus 'Проверяю установленный Hermes Agent.'
    }
    $version = Invoke-TiitProcess $hermes @('--version')
    # Stable managed Windows builds append SemVer build metadata to the release version.
    $versionMatch = [regex]::Match($version.Text, '(?m)^Hermes Agent v?(?<version>[0-9]+\.[0-9]+\.[0-9]+)(?:\+[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*)?(?:[ \t]|\r?$)')
    $locationMatch = [regex]::Match($version.Text, '(?m)^Install directory:\s*(?<path>.+?)\s*$')
    if ($version.Code -ne 0 -or !$versionMatch.Success -or !$locationMatch.Success -or
        [version]$versionMatch.Groups['version'].Value -lt [version]'0.23.4') {
        Stop-TiitInstall 'Нужен рабочий Hermes Agent CLI версии 0.23.4 или новее. Обновите или восстановите текущую установку Hermes.'
    }
    $script:HermesInstallDirectory = $locationMatch.Groups['path'].Value.Trim().Trim('"')
    foreach ($command in @('install', 'update')) {
        $help = Invoke-TiitProcess $hermes @('profile', $command, '--help')
        if ($help.Code -ne 0 -or $help.Text -notmatch '(?m)^usage:\s+hermes profile ' -or $help.Text -notmatch '--yes\b') {
            Stop-TiitInstall 'Текущий Hermes CLI не поддерживает необходимые команды установки и обновления профиля.'
        }
    }
    if (!(Get-TiitHermesPython $script:HermesInstallDirectory)) {
        Stop-TiitInstall 'Не удалось запустить управляемый Python Hermes. Восстановите текущую установку Hermes.'
    }
    $script:Hermes = $hermes
    Add-TiitPath (Split-Path -Parent $hermes)
}

function Get-TiitProfileSource([string]$ManagedCheckout) {
    $profile = Invoke-TiitProcess $script:Hermes @('profile', 'show', 'tiit')
    if ($profile.Code -ne 0) {
        if ($profile.Text -match "(?i)Profile\s+'tiit'\s+does not exist") { return }
        Stop-TiitInstall 'Не удалось безопасно определить состояние существующего профиля tiit.'
    }
    $info = Invoke-TiitProcess $script:Hermes @('profile', 'info', 'tiit')
    $source = [regex]::Match($info.Text, '(?m)^Source:\s*(?<path>.+?)\s*$').Groups['path'].Value.Trim().Trim('"')
    if ($info.Code -ne 0 -or $source -notmatch '^(?:[a-zA-Z]:[\\/]|\\\\[^\\])' -or
        !(Test-Path -LiteralPath $source -PathType Container)) {
        # A stopped distribution write can temporarily leave no readable
        # manifest. The managed updater can validate the journal's ownership.
        $profilePath = [regex]::Match($profile.Text, '(?m)^Path:\s*(?<path>.+?)\s*$').Groups['path'].Value.Trim().Trim('"')
        if ($profilePath -match '^(?:[a-zA-Z]:[\\/]|\\\\[^\\])' -and
            (Split-Path -Leaf $profilePath) -eq 'tiit' -and (Test-Path -LiteralPath $ManagedCheckout -PathType Container)) {
            $parent = Split-Path -Parent $profilePath
            if ((Split-Path -Leaf $parent) -eq 'profiles') {
                $journal = Join-Path $parent '.tiit-update-pending'
                Assert-TiitPlainEntry $journal $true
                if (Test-Path -LiteralPath $journal -PathType Container) { return $ManagedCheckout }
            }
        }
        Stop-TiitInstall 'Профиль tiit уже существует и принадлежит другому источнику. Откройте пульт из исходного клона профиля.'
    }
    return [IO.Path]::GetFullPath($source).TrimEnd('\', '/')
}

function Install-TiitDependency([ValidateSet('Git', 'Gcm')][string]$Name, [string]$Destination) {
    $architecture = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    if (!$script:Packages.ContainsKey($architecture)) { Stop-TiitInstall 'Эта сборка поддерживает Windows x64 и ARM64.' }
    $package = $script:Packages[$architecture][$Name]
    $extracted = Join-Path $script:Scratch "$Name-extracted"
    if ($Name -eq 'Git') {
        Write-TiitInstallStatus 'Загружаю переносимый Git for Windows.'
        $asset = Get-TiitAsset ('https://github.com/git-for-windows/git/releases/download/v2.56.1.windows.1/' + $package[0]) $package[0] $package[1]
        $result = Invoke-TiitProcess $asset @($extracted) 240 -PortableGitExtractor
        if ($result.Code -ne 0 -or !(Test-Path -LiteralPath (Join-Path $extracted 'cmd\git.exe') -PathType Leaf)) {
            Stop-TiitInstall 'Не удалось распаковать Git for Windows.'
        }
    } else {
        Write-TiitInstallStatus 'Загружаю Git Credential Manager для синхронизации опыта.'
        $asset = Get-TiitAsset ('https://github.com/git-ecosystem/git-credential-manager/releases/download/v3.0.1/' + $package[0]) $package[0] $package[1]
        Expand-Archive -LiteralPath $asset -DestinationPath $extracted
        if (!(Test-Path -LiteralPath (Join-Path $extracted 'git-credential-manager.exe') -PathType Leaf)) {
            Stop-TiitInstall 'В проверенном архиве не найден Git Credential Manager.'
        }
    }
    if (Test-Path -LiteralPath $Destination) { Stop-TiitInstall 'Служебная папка зависимости уже существует. Проверьте предыдущую установку.' }
    [IO.Directory]::Move($extracted, $Destination)
}

function Initialize-TiitGit([string]$Root) {
    $gitPath = Join-Path $Root 'git'
    $gcmPath = Join-Path $Root 'gcm'
    Assert-TiitPlainEntry $gitPath $true
    Assert-TiitPlainEntry $gcmPath $true
    if (Test-Path -LiteralPath (Join-Path $gcmPath 'git-credential-manager.exe') -PathType Leaf) { Add-TiitPath $gcmPath }
    $managedGit = Get-TiitHermesGitPath $script:HermesInstallDirectory
    $candidates = @((Get-TiitApplication 'git'), $managedGit, (Join-Path $gitPath 'cmd\git.exe')) |
        Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) } | Select-Object -Unique
    foreach ($candidate in $candidates) {
        if ((Invoke-TiitProcess $candidate @('--version')).Code -eq 0) {
            $script:Git = $candidate
            break
        }
    }
    if (!$script:Git) {
        Install-TiitDependency 'Git' $gitPath
        $script:Git = Join-Path $gitPath 'cmd\git.exe'
    }
    if ((Invoke-TiitProcess $script:Git @('--version')).Code -ne 0) { Stop-TiitInstall 'Не удалось запустить Git.' }
    $script:UsesManagedHermesGit = $script:Git -eq $managedGit
    Add-TiitPath (Split-Path -Parent $script:Git)
}

function Initialize-TiitGcm([string]$Root) {
    if ((Invoke-TiitGit @('credential-manager', '--version')).Code -eq 0) { return }
    $destination = Join-Path $Root 'gcm'
    Install-TiitDependency 'Gcm' $destination
    Add-TiitPath $destination
    if ((Invoke-TiitGit @('credential-manager', '--version')).Code -ne 0) {
        Stop-TiitInstall 'Git Credential Manager был загружен, но выбранный Git не смог его запустить.'
    }
}

function Assert-TiitCheckout([string]$Directory) {
    Assert-TiitPlainEntry $Directory $true
    $root = Get-TiitGitText @('-C', $Directory, 'rev-parse', '--show-toplevel')
    $origin = Get-TiitGitText @('-C', $Directory, 'config', '--local', '--get-all', 'remote.origin.url')
    $effective = Invoke-TiitProcess $script:Git @('-C', $Directory, 'remote', 'get-url', '--all', 'origin')
    if (!$root -or [IO.Path]::GetFullPath($root).TrimEnd('\', '/') -ne $Directory.TrimEnd('\', '/') -or
        $origin -cne $script:TiitOrigin -or $effective.Code -ne 0 -or $effective.Text -cne $script:TiitOrigin) {
        Stop-TiitInstall 'Папка приложения или источник профиля принадлежат другому репозиторию. Укажите штатный клон Hermes TIIT с официальным origin.'
    }
    $branch = Get-TiitGitText @('-C', $Directory, 'branch', '--show-current')
    if ($branch -cne 'main') { Stop-TiitInstall 'Переключите существующий клон Hermes TIIT на ветку main и повторите установку.' }
    $changes = Get-TiitGitText @('-C', $Directory, 'status', '--porcelain=v1', '--untracked-files=all')
    if ($null -eq $changes -or $changes) {
        Stop-TiitInstall 'В существующем клоне Hermes TIIT есть локальные изменения. Сохраните их и повторите установку.'
    }
    foreach ($name in @('update.ps1', 'setup.ps1', 'distribution.yaml', 'panel.ps1')) {
        $path = Join-Path $Directory $name
        Assert-TiitPlainEntry $path $false
        if (!(Test-Path -LiteralPath $path -PathType Leaf)) { Stop-TiitInstall 'В клоне отсутствуют обязательные файлы Hermes TIIT.' }
    }
}

function Test-TiitPublishedSupport([string]$Directory, [switch]$RequirePanelAssets) {
    $required = @('runtime.ps1', 'packaging/Launch.ps1')
    if ($RequirePanelAssets) {
        $required += @('task-runtime.ps1', 'panel-tasks.ps1', 'skills/tiit-offer-prep/SKILL.md',
            'tools/offer/prepare.py', 'tools/offer/site.py', 'tools/offer/README.md')
    }
    foreach ($file in $required) {
        $path = Join-Path $Directory $file
        Assert-TiitPlainEntry $path $false
        if (!(Test-Path -LiteralPath $path -PathType Leaf) -or
            (Get-TiitGitText @('-C', $Directory, 'ls-files', '--error-unmatch', '--', $file)) -cne $file) { return $false }
    }
    return $true
}

function Save-TiitFile([string]$Path, [byte[]]$Content) {
    Assert-TiitPlainEntry $Path $false
    $temp = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllBytes($temp, $Content)
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temp, $Path, [NullString]::Value) }
        else { [IO.File]::Move($temp, $Path) }
    } finally { [IO.File]::Delete($temp) }
}

function Get-TiitProgramsDirectory { [Environment]::GetFolderPath([Environment+SpecialFolder]::Programs) }

function Get-TiitWindowsLocalDataDirectory { [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData) }

function Get-TiitUninstallKey { 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\Hermes-TIIT' }

function Register-TiitLaunch([string]$Root, [string]$Checkout) {
    $programs = Get-TiitProgramsDirectory
    if (!$programs) { Stop-TiitInstall 'Не удалось найти папку меню «Пуск» текущего пользователя.' }
    $launch = Quote-TiitArgument (Join-Path $Root 'Launch.ps1')
    $links = @{
        'Hermes TIIT.lnk' = @{
            Arguments = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File $launch"
            Description = 'Пульт профиля Hermes TIIT'
            IconPath = Join-Path $Root 'Hermes-TIIT.ico'
        }
        'Вход в GitHub — Hermes TIIT.lnk' = @{
            Arguments = "-NoProfile -NoExit -ExecutionPolicy Bypass -File $launch -GitHubLogin"
            Description = 'Вход в GitHub для синхронизации личного опыта'
            IconPath = Join-Path $Root 'Hermes-TIIT.ico'
        }
    }
    if (!('HermesTiit.WindowsShortcuts' -as [type])) {
        Add-Type -Path (Join-Path $script:PayloadDirectory 'Shortcuts.cs')
    }
    foreach ($item in $links.GetEnumerator()) {
        $shortcutPath = Join-Path $programs $item.Key
        Assert-TiitPlainEntry $shortcutPath $false
        if (!(Test-Path -LiteralPath $shortcutPath -PathType Leaf)) { continue }
        $shortcut = [HermesTiit.WindowsShortcuts]::Read($shortcutPath)
        if ($shortcut.TargetPath -ne $script:PowerShell -or $shortcut.Arguments -ne $item.Value.Arguments) {
            Stop-TiitInstall 'В меню «Пуск» уже есть другой ярлык Hermes TIIT. Переименуйте его и повторите установку.'
        }
    }
    $key = Get-TiitUninstallKey
    if ((Test-Path -LiteralPath $key) -and (Get-ItemPropertyValue -LiteralPath $key -Name 'InstallLocation' -ErrorAction SilentlyContinue) -ne $Root) {
        Stop-TiitInstall 'В Windows уже зарегистрирована другая установка Hermes TIIT.'
    }

    foreach ($name in @('Launch.ps1', 'Uninstall.ps1', 'Shortcuts.cs', 'DesktopShortcut.ps1')) {
        Save-TiitFile (Join-Path $Root $name) ([IO.File]::ReadAllBytes((Join-Path $script:PayloadDirectory $name)))
    }
    $iconSource = Join-Path $script:PayloadDirectory 'Hermes-TIIT.ico'
    if (!(Test-Path -LiteralPath $iconSource -PathType Leaf)) {
        $iconSource = Join-Path (Split-Path -Parent $script:PayloadDirectory) 'assets\Hermes-TIIT.ico'
    }
    if (!(Test-Path -LiteralPath $iconSource -PathType Leaf)) { Stop-TiitInstall 'Не найден фирменный значок Hermes TIIT.' }
    Save-TiitFile (Join-Path $Root 'Hermes-TIIT.ico') ([IO.File]::ReadAllBytes($iconSource))
    $gcmPath = Join-Path $Root 'gcm'
    $state = @{
        checkout = Get-TiitLaunchDirectory $Checkout 'checkout'
        hermesBin = Get-TiitLaunchDirectory (Split-Path -Parent $script:Hermes) 'hermesBin'
    }
    if ($env:HERMES_HOME) { $state.hermesHome = Get-TiitLaunchDirectory $env:HERMES_HOME 'hermesHome' }
    if ($script:UsesManagedHermesGit) {
        $state.managedHermesInstallDirectory = Get-TiitLaunchDirectory $script:HermesInstallDirectory 'managedHermesInstallDirectory'
    } else {
        $state.gitDirectory = Get-TiitLaunchDirectory (Split-Path -Parent $script:Git) 'gitDirectory'
    }
    if (Test-Path -LiteralPath (Join-Path $gcmPath 'git-credential-manager.exe') -PathType Leaf) {
        $state.gcmDirectory = Get-TiitLaunchDirectory $gcmPath 'gcmDirectory'
    }
    Save-TiitFile (Join-Path $Root 'launch.json') ($script:Utf8.GetBytes(($state | ConvertTo-Json -Compress)))

    foreach ($item in $links.GetEnumerator()) {
        $shortcutPath = Join-Path $programs $item.Key
        [HermesTiit.WindowsShortcuts]::Write($shortcutPath, $script:PowerShell, $item.Value.Arguments, $Root,
            $item.Value.Description, $item.Value.IconPath, 0)
    }

    $desktopState = Set-TiitDesktopShortcut -Checkout $Checkout -InstallRoot $Root -PowerShell $script:PowerShell
    if ($desktopState -eq 'conflict') {
        Write-TiitInstallStatus 'На рабочем столе уже есть посторонний Hermes TIIT.lnk; он оставлен без изменений.'
    }

    if (!(Test-Path -LiteralPath $key)) {
        $parentKey = Split-Path -Parent $key
        if (!(Test-Path -LiteralPath $parentKey)) {
            # A clean Windows profile can lack the per-user Uninstall key.
            $parent = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($parentKey.Substring('HKCU:\'.Length))
            $parent.Dispose()
        }
        [void](New-Item -Path $key)
        [void](New-ItemProperty -LiteralPath $key -Name 'InstallLocation' -Value $Root -PropertyType String)
    }
    $properties = @{
        DisplayName = 'Hermes TIIT'
        DisplayIcon = Join-Path $Root 'Hermes-TIIT.ico'
        Publisher = 'Hermes TIIT'
        InstallLocation = $Root
        UninstallString = (Quote-TiitArgument $script:PowerShell) + ' -NoProfile -ExecutionPolicy Bypass -File ' + (Quote-TiitArgument (Join-Path $Root 'Uninstall.ps1'))
        NoModify = 1
        NoRepair = 1
    }
    foreach ($property in $properties.GetEnumerator()) {
        $type = if ($property.Value -is [int]) { 'DWord' } else { 'String' }
        [void](New-ItemProperty -LiteralPath $key -Name $property.Key -Value $property.Value -PropertyType $type -Force)
    }
}

function Assert-TiitResetPath([string]$Path, [bool]$Directory) {
    $current = $Path
    do {
        $entry = Get-Item -LiteralPath $current -Force -ErrorAction SilentlyContinue
        if ($entry -and ($entry.PSIsContainer -ne $Directory -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint))) {
            Stop-TiitInstall 'Сброс остановлен: обнаружена ссылка или конфликт файлов.'
        }
        $current = Split-Path -Parent $current
        $Directory = $true
    } while ($current)
}

function Assert-TiitResetOwner([string]$Path) {
    $owner = (Get-Acl -LiteralPath $Path).GetOwner([Security.Principal.SecurityIdentifier])
    if ($owner -notin $resetOwners) {
        Stop-TiitInstall 'Сброс остановлен: обнаружены данные другого владельца.'
    }
}

function Assert-TiitResetIdle([string]$Profile, [string]$Checkout) {
    $pidPath = Join-Path $Profile 'gateway.pid'
    Assert-TiitResetPath $pidPath $false
    if (Test-Path -LiteralPath $pidPath) {
        $pidInfo = [IO.File]::ReadAllText($pidPath).Trim()
        try { $gatewayProcessId = [int]$pidInfo } catch { $gatewayProcessId = [int](ConvertFrom-Json -InputObject $pidInfo).pid }
        if ($gatewayProcessId -le 0 -or (Get-Process -Id $gatewayProcessId -ErrorAction SilentlyContinue)) {
            Stop-TiitInstall 'Закройте активный сеанс или шлюз Hermes TIIT и повторите.'
        }
    }
    $sessionId = (Get-Process -Id $PID).SessionId
    $tiitScript = '(?i)[\\/](?:panel|setup|update|experience|Launch)\.ps1(?=["\s]|$)'
    foreach ($process in Get-CimInstance Win32_Process -Filter "SessionId=$sessionId") {
        if ($process.ProcessId -eq $PID) { continue }
        $command = $process.CommandLine
        $hermesProcess = $process.Name -match '^(?:hermes|python|pythonw)(?:[\w.-]*)\.exe$'
        if (($hermesProcess -and (!$command -or $process.Name -match '^hermes' -or
                $command -match '(?i)hermes(?:_cli\b|-agent[\\/]|\.exe\b|[\\/]cli\.py\b)')) -or
            ($command -match $tiitScript -and $command.IndexOf($Checkout, [StringComparison]::OrdinalIgnoreCase) -ge 0) -or
            ($command -match '(?i)[\\/]Hermes-TIIT[\\/]Launch\.ps1(?=["\s]|$)')) {
            Stop-TiitInstall 'Закройте окна Hermes, пульт и синхронизацию TIIT перед повтором.'
        }
    }
}

function Test-TiitResetWithin([string]$Path, [string]$Parent) {
    $parentPath = $Parent.TrimEnd('\', '/')
    return ($Path -eq $parentPath -or $Path.StartsWith($parentPath + '\', [StringComparison]::OrdinalIgnoreCase))
}

function Get-TiitResetProfile([string]$Checkout) {
    $show = Invoke-TiitProcess $script:Hermes @('profile', 'show', 'tiit')
    $location = [regex]::Match($show.Text, '(?m)^Path:\s*(?<path>.+?)\s*$')
    if ($show.Code -ne 0 -or !$location.Success) {
        Stop-TiitInstall 'Hermes не подтвердил расположение профиля tiit.'
    }
    $profile = Get-TiitLaunchDirectory $location.Groups['path'].Value.Trim().Trim('"') 'profile'
    $parent = Split-Path -Parent $profile
    if ((Split-Path -Leaf $profile) -ne 'tiit' -or (Split-Path -Leaf $parent) -ne 'profiles' -or
        (Test-TiitResetWithin $profile $Checkout) -or (Test-TiitResetWithin $Checkout $profile)) {
        Stop-TiitInstall 'Hermes сообщил небезопасное расположение профиля tiit.'
    }
    $manifest = Join-Path $profile 'distribution.yaml'
    Assert-TiitResetPath $manifest $false
    if (!(Test-Path -LiteralPath $manifest -PathType Leaf)) { Stop-TiitInstall 'В профиле отсутствует дистрибутив Hermes TIIT.' }
    $info = Invoke-TiitProcess $script:Hermes @('profile', 'info', 'tiit')
    $source = [regex]::Match($info.Text, '(?m)^Source:\s*(?<path>.+?)\s*$')
    if ($info.Code -ne 0 -or !$source.Success -or
        (Get-TiitLaunchDirectory $source.Groups['path'].Value.Trim().Trim('"') 'profile source').TrimEnd('\', '/') -ne $Checkout) {
        Stop-TiitInstall 'Профиль tiit принадлежит другому источнику. Его данные сохранены.'
    }
    return $profile
}

function Assert-TiitResetProjects([string]$ProjectList, $Items) {
    Assert-TiitResetPath $ProjectList $false
    if (!(Test-Path -LiteralPath $ProjectList -PathType Leaf)) { return }
    try { $saved = [IO.File]::ReadAllText($ProjectList) | ConvertFrom-Json }
    catch { return } # The panel does not load malformed project lists either.
    $paths = if ($saved -is [pscustomobject]) { $saved.paths } else { $saved }
    foreach ($path in $paths) {
        if ($path -isnot [string] -or !(Test-Path -LiteralPath $path -PathType Container)) { continue }
        $fullPath = (Get-Item -LiteralPath $path -Force).FullName
        foreach ($item in $Items) {
            if ($item.Directory -and (Test-TiitResetWithin $fullPath $item.Path)) {
                Stop-TiitInstall 'Один из проектов расположен внутри данных Hermes TIIT. Переместите проект перед очисткой.'
            }
        }
    }
}

function Get-TiitResetMarkerContent { 'Hermes TIIT: automatic experience sync paused after clean installation (v1).' }

function Get-TiitResetMarker([string]$LocalData) {
    return (Join-Path $LocalData 'Hermes-TIIT-Panel\experience\disabled-hooks\sync-disabled-after-clean-install.txt')
}

function Get-TiitResetFingerprint([string]$Path, [bool]$Directory, [string]$CopyTo, [switch]$VerifyContentOnly) {
    $entry = Get-Item -LiteralPath $Path -Force
    if ($entry.PSIsContainer -ne $Directory -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        Stop-TiitInstall 'Сброс остановлен: внутри данных обнаружена ссылка или конфликт файлов.'
    }
    if (!$VerifyContentOnly) { Assert-TiitResetOwner $Path }
    if ($Directory) {
        if ($CopyTo) { [void][IO.Directory]::CreateDirectory($CopyTo) }
        $entries = @(Get-ChildItem -LiteralPath $Path -Force | Sort-Object Name | ForEach-Object {
            $childCopy = if ($CopyTo) { Join-Path $CopyTo $_.Name }
            @( $_.Name; Get-TiitResetFingerprint $_.FullName $_.PSIsContainer $childCopy -VerifyContentOnly:$VerifyContentOnly )
        })
        $sha = [Security.Cryptography.SHA256]::Create()
        try { return 'D' + [Convert]::ToBase64String($sha.ComputeHash($script:Utf8.GetBytes(($entries -join "`n")))) }
        finally { $sha.Dispose() }
    }
    $hash = Get-TiitInstallFileHash $Path
    if ($CopyTo) { [IO.File]::Copy($Path, $CopyTo, $false) }
    return 'F' + $hash
}

function Move-TiitResetItem([string]$Source, [string]$Destination, [bool]$Directory) {
    Assert-TiitResetPath $Source $Directory
    Assert-TiitResetPath $Destination $Directory
    if ($Directory) { [IO.Directory]::Move($Source, $Destination) }
    else { [IO.File]::Move($Source, $Destination) }
}

function New-TiitResetBackup([string]$Path, [Security.Principal.SecurityIdentifier]$User) {
    [void][IO.Directory]::CreateDirectory($Path)
    $security = [Security.AccessControl.DirectorySecurity]::new()
    $security.SetAccessRuleProtection($true, $false)
    $inheritance = [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    $security.SetOwner($User)
    $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
        $User, 'FullControl', $inheritance, 'None', 'Allow'))
    Set-Acl -LiteralPath $Path -AclObject $security
    $actual = Get-Acl -LiteralPath $Path
    $rules = @($actual.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
    if (!$actual.AreAccessRulesProtected -or $rules.Count -ne 1 -or $rules[0].IdentityReference -ne $User) {
        Stop-TiitInstall 'Не удалось ограничить доступ к резервной папке текущим пользователем.'
    }
}

function Invoke-TiitReset([string]$Root, [switch]$RemoveTiit, [switch]$ResumeSync) {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try { $resetUser = $identity.User; $resetOwners = @($resetUser, $identity.Owner) } finally { $identity.Dispose() }
    $localData = [IO.Path]::GetFullPath($env:LOCALAPPDATA)
    $root = [IO.Path]::GetFullPath($Root)
    $key = Get-TiitUninstallKey
    $ownerPath = Join-Path $root 'install-owner'
    $lockPath = Join-Path $root 'install.lock'
    $statePath = Join-Path $root 'launch.json'
    foreach ($path in @($ownerPath, $lockPath, $statePath)) {
        Assert-TiitResetPath $path $false
        if (!(Test-Path -LiteralPath $path -PathType Leaf)) {
            Stop-TiitInstall 'Установку Hermes TIIT не удалось подтвердить. Сначала выполните переустановку с сохранением данных.'
        }
        Assert-TiitResetOwner $path
    }
    Assert-TiitResetOwner $root
    if ([IO.File]::ReadAllText($ownerPath) -cne $script:TiitOrigin) {
        Stop-TiitInstall 'Папка принадлежит другой установке. Данные не изменены.'
    }
    try { $lock = [IO.File]::Open($lockPath, 'Open', 'ReadWrite', 'Delete') }
    catch [IO.IOException] { Stop-TiitInstall 'Установка Hermes TIIT уже выполняется. Повторите позже.' }
    $oldHermesHome = $env:HERMES_HOME
    $script:Scratch = $root
    try {
        $registration = Get-TiitResetRegistration $key $root $script:PowerShell
        $panel = Join-Path $localData 'Hermes-TIIT-Panel'
        $experience = Join-Path $panel 'experience'
        $marker = Get-TiitResetMarker $localData
        if ($ResumeSync) {
            Assert-TiitResetPath $marker $false
            Assert-TiitResetOwner $marker
            if ([IO.File]::ReadAllText($marker) -cne (Get-TiitResetMarkerContent)) {
                Stop-TiitInstall 'Пауза синхронизации не подтверждена. Файл сохранён без изменений.'
            }
            Remove-Item -LiteralPath $marker
            Write-TiitInstallStatus 'Пауза снята. Откройте пульт для синхронизации личного опыта.'
            return
        }

        $state = [IO.File]::ReadAllText($statePath) | ConvertFrom-Json
        $checkout = (Get-TiitLaunchDirectory $state.checkout 'checkout').TrimEnd('\', '/')
        Assert-TiitResetPath $checkout $true
        $managedCheckout = Join-Path $root 'app'
        if ((Test-TiitResetWithin $checkout $root) -and $checkout -ne $managedCheckout) {
            Stop-TiitInstall 'Источник профиля конфликтует с папкой установки.'
        }
        $env:HERMES_HOME = Get-TiitLaunchDirectory $state.hermesHome 'hermesHome' -Optional
        if ($env:HERMES_HOME) { Assert-TiitResetPath $env:HERMES_HOME $true }
        $hermesBin = Get-TiitLaunchDirectory $state.hermesBin 'hermesBin'
        $script:Hermes = Join-Path $hermesBin 'hermes.exe'
        Assert-TiitResetPath $script:Hermes $false
        $gitDirectory = Get-TiitLaunchDirectory $state.gitDirectory 'gitDirectory' -Optional
        if (!$gitDirectory) { $gitDirectory = Get-TiitHermesGitPath (Get-TiitLaunchDirectory $state.managedHermesInstallDirectory 'managedHermesInstallDirectory' -Optional) }
        $script:Git = if ($gitDirectory) { Join-Path $gitDirectory 'git.exe' } else { Get-TiitApplication 'git' }
        Assert-TiitResetPath $script:Git $false
        if (!(Test-Path -LiteralPath $script:Hermes -PathType Leaf) -or !(Test-Path -LiteralPath $script:Git -PathType Leaf)) {
            Stop-TiitInstall 'Нужны рабочие Hermes и Git из регистрации этой установки.'
        }
        $script:PublicGitEnvironment['GIT_OPTIONAL_LOCKS'] = '0'
        $script:PublicGitEnvironment['GIT_CONFIG_COUNT'] = '4'
        $script:PublicGitEnvironment['GIT_CONFIG_KEY_3'] = 'core.fsmonitor'
        $script:PublicGitEnvironment['GIT_CONFIG_VALUE_3'] = 'false'
        Assert-TiitCheckout $checkout
        if (!(Test-TiitPublishedSupport $checkout)) { Stop-TiitInstall 'Источник профиля не поддерживает обслуживание Hermes TIIT.' }
        $profile = Get-TiitResetProfile $checkout
        $profilesDirectory = Split-Path -Parent $profile
        $journal = Join-Path $profilesDirectory '.tiit-update-pending'
        Assert-TiitResetPath $journal $true
        if (Test-Path -LiteralPath $journal) { Stop-TiitInstall 'Сначала завершите начатое обновление профиля tiit.' }
        $tombstone = Join-Path $profilesDirectory '.deleted\tiit'
        Assert-TiitResetPath $tombstone $true
        if (Test-Path -LiteralPath $tombstone) { Stop-TiitInstall 'Hermes хранит незавершённое удаление tiit. Восстановите профиль перед повтором.' }
        Assert-TiitResetIdle $profile $checkout

        $privateStore = Join-Path $experience 'repo'
        $syncLockPath = Join-Path $experience 'sync.lock'
        Assert-TiitResetPath $privateStore $true
        Assert-TiitResetPath $syncLockPath $false
        if (Test-Path -LiteralPath $syncLockPath) {
            try { $syncLock = [IO.File]::Open($syncLockPath, 'Open', 'ReadWrite', 'None'); $syncLock.Dispose() }
            catch [IO.IOException] { Stop-TiitInstall 'Дождитесь завершения синхронизации личного опыта.' }
        }
        if (Test-Path -LiteralPath $privateStore) {
            Assert-TiitResetPath (Join-Path $privateStore '.git') $true
            if (((Get-TiitGitText @('-C', $privateStore, 'rev-parse', '--show-toplevel')) -replace '/', '\') -ne $privateStore -or
                (Get-TiitGitText @('-C', $privateStore, 'config', '--local', '--get-all', 'remote.origin.url')) -cne
                    'https://github.com/TIgranprogram/hermes-tiit-experience.git') {
                Stop-TiitInstall 'Локальное хранилище опыта принадлежит другому репозиторию.'
            }
        }
        $items = @(
            [pscustomobject]@{ Path = $profile; Slot = 'profile'; Directory = $true }
            [pscustomobject]@{ Path = Join-Path $panel 'projects.json'; Slot = 'projects.json'; Directory = $false }
            [pscustomobject]@{ Path = Join-Path $panel 'model-choice.json'; Slot = 'model-choice.json'; Directory = $false }
            [pscustomobject]@{ Path = $experience; Slot = 'experience'; Directory = $true }
        )
        if ($RemoveTiit) {
            $items += @(Get-TiitResetIntegrationFiles $root (Get-TiitProgramsDirectory) (Get-TiitDesktopDirectory) $script:PowerShell |
                Where-Object Path -ne $lockPath)
            if (Test-Path -LiteralPath $managedCheckout) {
                Assert-TiitResetPath (Join-Path $managedCheckout '.git') $true
                if ($managedCheckout -ne $checkout) { Assert-TiitCheckout $managedCheckout }
                $items += [pscustomobject]@{ Path = $managedCheckout; Slot = 'app'; Directory = $true }
            }
            foreach ($tool in @{ git = 'cmd\git.exe'; gcm = 'git-credential-manager.exe' }.GetEnumerator()) {
                $directory = Join-Path $root $tool.Key
                $entry = Join-Path $directory $tool.Value
                Assert-TiitResetPath $entry $false
                if (Test-Path -LiteralPath $directory) {
                    if (!(Test-Path -LiteralPath $entry -PathType Leaf)) { Stop-TiitInstall 'В папке зависимости найдены файлы неизвестной установки.' }
                    $items += [pscustomobject]@{ Path = $directory; Slot = $tool.Key; Directory = $true }
                }
            }
            $activeProfile = Join-Path (Split-Path -Parent $profilesDirectory) 'active_profile'
            Assert-TiitResetPath $activeProfile $false
            if ((Test-Path -LiteralPath $activeProfile) -and [IO.File]::ReadAllText($activeProfile).Trim() -ceq 'tiit') {
                $items += [pscustomobject]@{ Path = $activeProfile; Slot = 'active_profile'; Directory = $false }
            }
        }
        Assert-TiitResetProjects (Join-Path $panel 'projects.json') $items

        $backupRoot = Join-Path $localData 'Hermes-TIIT-Backups'
        Assert-TiitResetPath $backupRoot $true
        for ($ancestor = $backupRoot; $ancestor; $ancestor = Split-Path -Parent $ancestor) {
            if ((Get-Item -LiteralPath (Join-Path $ancestor '.git') -Force -ErrorAction SilentlyContinue) -or
                ((Test-Path -LiteralPath (Join-Path $ancestor 'objects') -PathType Container) -and
                    (Test-Path -LiteralPath (Join-Path $ancestor 'HEAD') -PathType Leaf) -and
                    (Test-Path -LiteralPath (Join-Path $ancestor 'config') -PathType Leaf))) {
                Stop-TiitInstall 'Резервная папка оказалась внутри репозитория Git.'
            }
        }
        if (Test-Path -LiteralPath $backupRoot) { Assert-TiitResetOwner $backupRoot }
        $existing = @(
            foreach ($item in $items) {
                Assert-TiitResetPath $item.Path $item.Directory
                if ((Test-TiitResetWithin $backupRoot $item.Path) -or (Test-TiitResetWithin $item.Path $backupRoot) -or
                    [IO.Path]::GetPathRoot($item.Path) -ne [IO.Path]::GetPathRoot($backupRoot)) {
                    Stop-TiitInstall 'Для безопасного перемещения нужна резервная папка на том же диске вне исходных данных.'
                }
                if (Test-Path -LiteralPath $item.Path) { $item }
            }
        )
        $backup = Join-Path $backupRoot ((Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N'))
        Write-TiitInstallStatus 'Проверяю локальные данные и создаю резервную копию Hermes TIIT.'
        New-TiitResetBackup $backup $resetUser
        $copies = Join-Path $backup 'copy'
        $originals = Join-Path $backup 'originals'
        [void][IO.Directory]::CreateDirectory($copies)
        [void][IO.Directory]::CreateDirectory($originals)
        $receiptPath = Join-Path $backup 'restore.clixml'
        @{ Paths = $existing; Registry = if ($RemoveTiit) { $key }; RegistryValues = if ($RemoveTiit) { $registration } } |
            Export-Clixml -LiteralPath $receiptPath -Depth 6
        [void](Import-Clixml -LiteralPath $receiptPath)
        $fingerprints = @{}
        foreach ($item in $existing) {
            $copyPath = Join-Path $copies $item.Slot
            $fingerprints[$item.Slot] = Get-TiitResetFingerprint $item.Path $item.Directory $copyPath
            if ((Get-TiitResetFingerprint $copyPath $item.Directory -VerifyContentOnly) -cne $fingerprints[$item.Slot]) {
                Stop-TiitInstall 'Резервная копия не прошла проверку. Исходные данные сохранены.'
            }
        }
        Write-TiitInstallStatus "Резервная копия Hermes TIIT: $backup"

        $moved = New-Object 'Collections.Generic.List[object]'
        $registryRemoved = $false
        $profileInstallStarted = $false
        $markerCreated = $false
        try {
            Assert-TiitResetIdle $profile $checkout
            Assert-TiitCheckout $checkout
            foreach ($item in $existing) {
                if ((Get-TiitResetFingerprint $item.Path $item.Directory) -cne $fingerprints[$item.Slot]) {
                    Stop-TiitInstall 'Данные изменились во время резервирования. Закройте Hermes и повторите.'
                }
                Move-TiitResetItem $item.Path (Join-Path $originals $item.Slot) $item.Directory
                $moved.Add($item)
            }
            if ($RemoveTiit) {
                [void](Get-TiitResetRegistration $key $root $script:PowerShell)
                Remove-Item -LiteralPath $key
                $registryRemoved = $true
                Move-TiitResetItem $lockPath (Join-Path $originals 'install.lock') $false
                Write-TiitInstallStatus 'Hermes TIIT удалён. Профиль и данные пульта сохранены в резервной папке.'
            } else {
                Assert-TiitResetPath $marker $false
                if (Test-Path -LiteralPath $experience) { Stop-TiitInstall 'Хранилище опыта изменилось во время установки.' }
                [void][IO.Directory]::CreateDirectory((Split-Path -Parent $marker))
                $markerCreated = $true
                $markerStream = [IO.File]::Open($marker, 'CreateNew', 'Write', 'None')
                try {
                    $content = $script:Utf8.GetBytes((Get-TiitResetMarkerContent))
                    $markerStream.Write($content, 0, $content.Length)
                } finally { $markerStream.Dispose() }
                if ((Get-TiitGitText @('-C', $checkout, 'ls-files', '--error-unmatch', '--', 'setup.ps1')) -cne 'setup.ps1') {
                    Stop-TiitInstall 'Исходный установщик профиля не подтверждён.'
                }
                $profileInstallStarted = $true
                Add-TiitPath (Split-Path -Parent $script:Git)
                Add-TiitPath $hermesBin
                $result = Invoke-TiitProcess $script:PowerShell @(
                    '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $checkout 'setup.ps1'), '-Action', 'Install'
                ) 120 $script:PublicGitEnvironment
                if ($result.Code -ne 0) { Stop-TiitInstall 'Hermes не смог создать чистый профиль tiit.' $result.Code }
                if ((Get-TiitResetProfile $checkout) -ne $profile) { Stop-TiitInstall 'Hermes создал профиль по другому пути.' }
                Write-TiitInstallStatus 'Чистый профиль tiit создан. Прежние данные в резерве. Возобновить синхронизацию можно отдельным действием в мастере.'
            }
        } catch {
            $failure = $_
            $rollbackFailed = $false
            if ($profileInstallStarted -and (Test-Path -LiteralPath $profile)) {
                try {
                    if ((Get-TiitResetProfile $checkout) -ne $profile) { throw 'Профиль занял другой источник.' }
                    Move-TiitResetItem $profile (Join-Path $backup 'failed-profile') $true
                } catch { $rollbackFailed = $true }
            }
            if ($markerCreated) {
                try { Move-TiitResetItem $experience (Join-Path $backup 'failed-experience') $true }
                catch { $rollbackFailed = $true }
            }
            for ($index = $moved.Count - 1; $index -ge 0; $index--) {
                $item = $moved[$index]
                try { Move-TiitResetItem (Join-Path $originals $item.Slot) $item.Path $item.Directory }
                catch { $rollbackFailed = $true }
            }
            if ($registryRemoved) {
                try { Restore-TiitResetRegistration $key $registration }
                catch { $rollbackFailed = $true }
            }
            if ($rollbackFailed) { Stop-TiitInstall "Автоматический откат не завершился. Проверьте резервную копию: $backup" }
            Write-TiitInstallStatus 'Изменения отменены. Исходные данные возвращены на место.'
            throw $failure
        }
    } finally {
        $env:HERMES_HOME = $oldHermesHome
        $lock.Dispose()
    }
}

function Invoke-TiitInstaller([switch]$Repair, [switch]$CleanInstall, [switch]$RemoveTiit, [switch]$ConfirmDataRemoval,
    [switch]$ResumeSync) {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    if ([Console]::IsOutputRedirected) { [Console]::OutputEncoding = $script:Utf8 }
    $originalPath = $env:Path
    $originalLocalData = $env:LOCALAPPDATA
    $lock = $null
    $script:Git = $null
    $script:Scratch = $null
    $root = $null
    $fallback = 'Установка не завершена. Проверьте локальные файлы и повторите запуск.'
    $unsupported = 'Опубликованная ветка main ещё не содержит поддержку установщика. Повторите после публикации совместимого выпуска.'
    try {
        if ((@($Repair, $CleanInstall, $RemoveTiit, $ResumeSync) | Where-Object { $_ } | Measure-Object).Count -gt 1 -or
            [bool]$ConfirmDataRemoval -ne ($CleanInstall -or $RemoveTiit)) {
            Stop-TiitInstall 'Выберите один режим. Сброс и удаление требуют отдельного подтверждения.'
        }
        $script:PowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $script:PublicGitEnvironment = @{
            GIT_CONFIG_COUNT = '3'
            GIT_CONFIG_KEY_0 = 'credential.helper'; GIT_CONFIG_VALUE_0 = ''
            GIT_CONFIG_KEY_1 = 'core.hooksPath'; GIT_CONFIG_VALUE_1 = 'NUL'
            GIT_CONFIG_KEY_2 = 'protocol.allow'; GIT_CONFIG_VALUE_2 = 'never'
            GIT_ALLOW_PROTOCOL = 'https'
            GIT_CONFIG_NOSYSTEM = '1'
            GIT_CONFIG_GLOBAL = 'NUL'
        }
        # Explorer may still have the PATH it inherited before a dependency was installed.
        foreach ($scope in 'User', 'Machine') {
            $value = [Environment]::GetEnvironmentVariable('Path', $scope)
            if ($value) { $env:Path += ';' + [Environment]::ExpandEnvironmentVariables($value) }
        }
        if (!$env:LOCALAPPDATA) { $env:LOCALAPPDATA = Get-TiitWindowsLocalDataDirectory }
        $root = Join-Path $env:LOCALAPPDATA 'Programs\Hermes-TIIT'
        if ($CleanInstall -or $RemoveTiit -or $ResumeSync) {
            $fallback = 'Не удалось безопасно выполнить обслуживание. Проверьте профиль, ярлыки и доступ к локальным данным.'
            Invoke-TiitReset $root -RemoveTiit:$RemoveTiit -ResumeSync:$ResumeSync
            return 0
        }
        Assert-TiitPlainEntry (Split-Path -Parent $root) $true
        Assert-TiitPlainEntry $root $true
        [void][IO.Directory]::CreateDirectory($root)
        $lockPath = Join-Path $root 'install.lock'
        $owner = Join-Path $root 'install-owner'
        Assert-TiitPlainEntry $owner $false
        Assert-TiitPlainEntry $lockPath $false
        if (!(Test-Path -LiteralPath $owner) -and @(Get-ChildItem -LiteralPath $root -Force | Where-Object Name -ne 'install.lock').Count) {
            Stop-TiitInstall 'Папка установки Hermes TIIT уже содержит файлы другой установки. Освободите её перед повторным запуском.'
        }
        try { $lock = [IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None') }
        catch [IO.IOException] { Stop-TiitInstall 'Установка Hermes TIIT уже выполняется. Повторите позже.' }
        if (!(Test-Path -LiteralPath $owner)) { Save-TiitFile $owner ($script:Utf8.GetBytes($script:TiitOrigin)) }
        if ([IO.File]::ReadAllText($owner) -cne $script:TiitOrigin) { Stop-TiitInstall 'Служебная папка принадлежит другой установке.' }

        $script:Scratch = Join-Path $root ('install-' + [guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($script:Scratch)
        $hermesHome = if ($env:HERMES_HOME) { $env:HERMES_HOME } else { Join-Path $env:LOCALAPPDATA 'hermes' }
        $fallback = 'Не удалось подготовить Hermes Agent. Проверьте доступ к официальному сайту Hermes и повторите запуск.'
        Initialize-TiitHermes $hermesHome
        $checkout = Join-Path $root 'app'
        $source = Get-TiitProfileSource $checkout
        if ($source) { $checkout = $source }

        $fallback = 'Не удалось подготовить Git. Проверьте доступ к GitHub и повторите запуск.'
        Initialize-TiitGit $root
        Assert-TiitPlainEntry $checkout $true
        if (Test-Path -LiteralPath $checkout) {
            Assert-TiitCheckout $checkout
            if (!(Test-TiitPublishedSupport $checkout)) {
                # The existing updater can advance a legacy clone and then run the new setup.
                # Confirm the published branch contains the new runtime before invoking legacy setup.
                try {
                    [void](Get-TiitAsset 'https://raw.githubusercontent.com/TIgranprogram/hermes-tiit-config/main/runtime.ps1' 'published-runtime.ps1')
                } catch { Stop-TiitInstall $unsupported }
            }
        } elseif ($source) { Stop-TiitInstall 'Исходный клон профиля tiit недоступен. Восстановите его перед установкой.' }

        $fallback = 'Не удалось подготовить Git Credential Manager. Проверьте доступ к GitHub и повторите запуск.'
        Initialize-TiitGcm $root
        if (!(Test-Path -LiteralPath $checkout)) {
            Write-TiitInstallStatus 'Клонирую опубликованную ветку main из GitHub.'
            $candidate = Join-Path $script:Scratch 'app'
            $clone = Invoke-TiitGit @('clone', '--single-branch', '--branch', 'main', '--no-tags', '--', $script:TiitOrigin, $candidate) 180
            if ($clone.Code -ne 0) { Stop-TiitInstall 'Не удалось получить публичный репозиторий Hermes TIIT с GitHub.' $clone.Code }
            Assert-TiitCheckout $candidate
            if (!(Test-TiitPublishedSupport $candidate -RequirePanelAssets)) { Stop-TiitInstall $unsupported }
            [IO.Directory]::Move($candidate, $checkout)
        }
        Write-TiitInstallStatus 'Проверяю обновление и подготавливаю профиль tiit.'
        $fallback = 'Не удалось подготовить профиль tiit. Повторите запуск после проверки Hermes и состояния клона.'
        $updated = Invoke-TiitProcess $script:PowerShell @(
            '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $checkout 'update.ps1')
        ) 180 $script:PublicGitEnvironment
        if ($updated.Code -ne 0) {
            # Report an allowlisted reason from the updater, without printing its raw outputs.
            $updateMessage = switch -Regex ($updated.Text) {
                'локальная ветка разошлась' { 'Локальная ветка разошлась с origin/main. Разберите изменения в клоне и повторите установку.'; break }
                'Обновление уже выполняется' { 'Пульт уже обновляет Hermes TIIT. Повторите установку позже.'; break }
                'игнорируемые файлы' { 'Git не смог применить обновление. Проверьте локальные и игнорируемые файлы клона.'; break }
                default { $fallback }
            }
            Stop-TiitInstall $updateMessage $updated.Code
        }
        $updateResult = ConvertFrom-Json -InputObject $updated.Text
        if (!(Test-TiitPublishedSupport $checkout -RequirePanelAssets)) { Stop-TiitInstall $unsupported }
        if ($updateResult.ok -ne $true) { Stop-TiitInstall $fallback }

        if ($Repair) {
            Write-TiitInstallStatus 'Восстанавливаю файлы профиля tiit из проверенной версии с резервированием.'
            $fallback = 'Не удалось восстановить профиль tiit. Проверьте состояние клона и повторите восстановление.'
            Assert-TiitCheckout $checkout
            $revision = Get-TiitGitText @('-C', $checkout, 'rev-parse', 'HEAD')
            if ($revision -notmatch '^[0-9a-f]{40,64}$' -or $updateResult.revision -ne $revision -or
                (Get-TiitGitText @('-C', $checkout, 'ls-files', '--error-unmatch', '--', 'setup.ps1')) -cne 'setup.ps1') {
                Stop-TiitInstall $fallback
            }
            $repaired = Invoke-TiitProcess $script:PowerShell @(
                '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $checkout 'setup.ps1'), '-Update'
            ) 90 $script:PublicGitEnvironment
            if ($repaired.Code -ne 0) { Stop-TiitInstall $fallback $repaired.Code }
        }

        Write-TiitInstallStatus 'Добавляю Hermes TIIT в меню «Пуск» и список приложений Windows.'
        $fallback = 'Профиль подготовлен, но Windows не удалось зарегистрировать ярлык или запись удаления. Повторите установку.'
        Register-TiitLaunch $root $checkout
        Write-TiitInstallStatus 'Готово. Откройте Hermes TIIT из меню «Пуск». Для модели и приватной синхронизации нужен вход в соответствующие аккаунты.'
        return 0
    } catch {
        $failureCode = $_.Exception.Data['TiitInstallExitCode']
        if ($failureCode) {
            Write-TiitInstallStatus $_.Exception.Message
            return [int]$failureCode
        }
        Write-TiitInstallStatus $fallback
        return 1
    } finally {
        if ($root -and $script:Scratch -and [IO.Directory]::Exists($script:Scratch)) {
            $parent = Get-Item -LiteralPath $root -Force -ErrorAction SilentlyContinue
            $scratch = Get-Item -LiteralPath $script:Scratch -Force -ErrorAction SilentlyContinue
            if ($parent -and $scratch -and $scratch.Name -match '^install-[0-9a-f]{32}$' -and
                !(($parent.Attributes -bor $scratch.Attributes) -band [IO.FileAttributes]::ReparsePoint) -and
                (Split-Path -Parent $scratch.FullName) -eq $parent.FullName) {
                Remove-Item -LiteralPath $scratch.FullName -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
        if ($lock) { $lock.Dispose() }
        $env:Path = $originalPath
        $env:LOCALAPPDATA = $originalLocalData
    }
}

. (Join-Path $PSScriptRoot 'runtime.ps1')
$script:PayloadDirectory = if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'Launch.ps1') -PathType Leaf) { $PSScriptRoot }
    else { Join-Path $PSScriptRoot 'packaging' }
. (Join-Path $script:PayloadDirectory 'Launch.ps1')
. (Join-Path $script:PayloadDirectory 'DesktopShortcut.ps1')
. (Join-Path $script:PayloadDirectory 'Uninstall.ps1')
if ($MyInvocation.InvocationName -ne '.') {
    exit (Invoke-TiitInstaller -Repair:$Repair -CleanInstall:$CleanInstall -RemoveTiit:$RemoveTiit -ConfirmDataRemoval:$ConfirmDataRemoval -ResumeSync:$ResumeSync)
}
