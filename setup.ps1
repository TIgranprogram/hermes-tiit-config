#requires -Version 5.1
[CmdletBinding()]
param(
    [switch]$Update,
    [switch]$CheckProfile,
    [ValidateSet('Install', 'Chat', 'StudyProject', 'AuditSkills', 'LibraryChat', 'DeleteStudyAdvice', 'OpenSkillFolder', 'OpenSkillFile', 'TransferProfileInfo', 'Nous', 'Model', 'Tools', 'Mcp', 'McpLibrary', 'Gateway', 'Sync', 'Connect', 'SaveModel', 'EnableTool', 'DisableTool', 'EnableAllTools', 'Skills')]
    [string]$Action = 'Install',
    [ValidateSet(7, 30, 90)]
    [int]$Days = 30,
    [ValidatePattern('\A(?-i:[a-z0-9][a-z0-9_-]{0,63})\z')]
    [string]$Provider,
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._:/@+-]{0,159}$')]
    [string]$ModelId,
    [ValidatePattern('\A(?=[\p{L}\p{Nd} ._()@-]*[\p{L}\p{Nd}._()@-])[\p{L}\p{Nd} ._()@-]{1,48}\z')]
    [string]$AccountLabel,
    [ValidateSet('web', 'terminal', 'file', 'memory', 'browser')]
    [string]$Tool,
    [string]$ProjectDirectory,
    [switch]$ForceStudy,
    [ValidatePattern('\A(?-i:all|[a-f0-9]{32})\z')]
    [string]$AdviceId,
    [string]$SkillId,
    [switch]$Yolo,
    [switch]$Pause
)

$ErrorActionPreference = 'Stop'
$runtimeResolver = Join-Path $PSScriptRoot 'runtime.ps1'
if (!(Test-Path -LiteralPath $runtimeResolver -PathType Leaf)) { throw 'Не найден общий обработчик Python runtime.ps1.' }
. $runtimeResolver
if ([Console]::IsOutputRedirected -and [Console]::IsErrorRedirected) {
    [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
}

function Invoke-HermesChecked([string[]]$Command, [string]$Failure, [switch]$Quiet) {
    $ErrorActionPreference = 'Continue'
    if ($Quiet) {
        & hermes @Command 2>$null
    } else {
        & hermes @Command
    }
    if ($LASTEXITCODE -ne 0) { throw "$Failure (код Hermes: $LASTEXITCODE)." }
}

function Resolve-TiitStudyDirectory([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { throw 'Выберите папку проекта для изучения.' }
    try {
        $directory = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if ($directory.PSProvider.Name -ne 'FileSystem' -or !$directory.PSIsContainer) {
            throw 'Invalid project directory'
        }
        $entry = Get-ChildItem -LiteralPath $directory.FullName -Force -ErrorAction Stop | Select-Object -First 1
    } catch {
        throw 'Выбранная папка проекта недоступна.'
    }
    if ($null -eq $entry) { throw 'Выбранная папка проекта пуста.' }
    if ($directory.FullName.StartsWith('\\')) {
        # Windows PowerShell 5.1 misquotes a native argument with spaces
        # when its last character is a backslash. A UNC share has a name
        # without the trailing separator, including at the share root.
        return $directory.FullName.TrimEnd([char[]]'\/')
    }
    return $directory.FullName
}

function Read-TiitModelLogin([string]$ProviderId, [string]$ProfileDirectory) {
    try {
        $accountsScript = Join-Path $PSScriptRoot 'accounts.ps1'
        $shell = (Get-Process -Id $PID).Path
        $probe = Invoke-TiitRuntimeProcess $shell @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
            '-File', $accountsScript, '-Action', 'Status', '-Provider', $ProviderId, '-ProfileDirectory', $ProfileDirectory) 70
        if ($probe.Started -and !$probe.TimedOut -and $probe.ExitCode -eq 0) {
            $status = ConvertFrom-Json -InputObject $probe.Stdout
            if ($status.provider -ceq $ProviderId -and $status.state -cin 'saved', 'missing') { return $status }
        }
    } catch { }
    throw 'Не удалось проверить сохранённый вход выбранного провайдера.'
}

function Enable-TiitBuiltinTools {
    # Hermes's native writer drops no_mcp when saving the toolset selection.
    $rawConfig = @(Invoke-HermesChecked @('-p', 'tiit', 'config', 'get', 'platform_toolsets.cli', '--json') `
        'Не удалось проверить настройки инструментов CLI' -Quiet)
    try { $saved = @(ConvertFrom-Json -InputObject ($rawConfig -join "`n")) } catch {
        throw 'Не удалось прочитать настройки групп инструментов CLI.'
    }
    if ($saved -match '(?:^|["''\[\s,])no_mcp(?:$|["''\]\s,])') {
        throw 'Hermes снимает блокировку MCP при массовом включении. Профиль tiit явно блокирует MCP, поэтому настройка групп не применена.'
    }

    # The same writer can clear global agent.disabled_toolsets and affect other platforms.
    $rawRestrictions = @(Invoke-HermesChecked @('-p', 'tiit', 'config', 'get', 'agent.disabled_toolsets', '--json') `
        'Не удалось проверить общие ограничения инструментов' -Quiet)
    try { $restrictions = @(ConvertFrom-Json -InputObject ($rawRestrictions -join "`n")) } catch {
        throw 'Не удалось прочитать общие ограничения инструментов.'
    }
    if (@($restrictions | Where-Object { $null -ne $_ -and [string]$_ -notmatch '^\s*(?:\[\s*\])?\s*$' }).Count) {
        throw 'Массовое включение Hermes меняет общие ограничения для всех платформ. Общие ограничения сохранены, настройки CLI не изменены.'
    }

    # The installed CLI has no --all switch or JSON for tools list. Its separate built-in section
    # reports the keys it can enable for this platform, without treating plugin or MCP rows as targets.
    $escape = '\x1b\[[0-?]*[ -/]*[@-~]'
    $listing = @(Invoke-HermesChecked @('-p', 'tiit', 'tools', 'list', '--platform', 'cli') `
        'Не удалось получить список групп инструментов CLI' -Quiet) -replace $escape, ''
    $header = [Array]::IndexOf([string[]]$listing, 'Built-in toolsets (cli):')
    if ($header -lt 0) { throw 'Установленный Hermes не сообщил список встроенных групп CLI.' }
    $toolsets = @(foreach ($line in ($listing | Select-Object -Skip ($header + 1))) {
        if ($line -match '^(?:Plugin toolsets \(cli\)|MCP servers):\s*$') { break }
        if (!$line.Trim() -or $line -match '^ {6}\S.* removed by agent\.disabled_toolsets:') { continue }
        if ($line -cnotmatch '^ {2}\S+\s+(?:enabled|disabled)\s+(?<name>[a-z][a-z0-9_-]*)\s{2,}\S') {
            throw 'Формат списка встроенных групп CLI изменился. Настройка групп не применена.'
        }
        $name = $Matches['name']
        # Speech-to-text has a separate provider setting (stt.enabled), not a CLI group switch.
        if ($name -ne 'stt') { $name }
    })
    if (!$toolsets.Count) { throw 'Hermes не сообщил группы CLI для включения.' }

    $rawReceipt = @(Invoke-HermesChecked (@('-p', 'tiit', 'tools', 'enable', '--platform', 'cli') + $toolsets) `
        'Не удалось включить встроенные группы инструментов CLI' -Quiet)
    # Some Hermes versions print rejection details but still return an exit code of zero.
    $receipt = [regex]::Match((($rawReceipt -join "`n") -replace $escape, ''), '(?m)^(?:\S+ )?Enabled: (?<names>[^\r\n]+)\r?$')
    $confirmed = $receipt.Groups['names'].Value -split ',\s*'
    if (!$receipt.Success -or $confirmed.Count -ne $toolsets.Count -or @(Compare-Object $toolsets $confirmed -CaseSensitive).Count) {
        throw 'Hermes не подтвердил включение всех встроенных групп CLI.'
    }
    Write-Output ('Встроенные группы CLI включены для новых сеансов ({0}). Сервисы без нужного подключения останутся недоступны.' -f $toolsets.Count)
}

# The native distribution writer and learning installer replace several independent
# paths. Save just those paths, leaving live sessions and unrelated personal files alone.
function Get-TiitUpdatePaths {
    @('SOUL.md', 'config.yaml', 'distribution.yaml', '.env.EXAMPLE', 'skills\project-start',
        'plugins\tiit-learning\__init__.py', 'plugins\tiit-learning\plugin.yaml',
        '.tiit-experience-launch.json', '.tiit-learning-active', 'plugins\tiit-learning\check_history.py',
        'plugins\tiit-learning\max-status.ps1', 'plugins\tiit-learning\web_session.py',
        'plugins\tiit-learning\max_chat.py', 'plugins\tiit-learning\max_files.py',
        'skills\tiit-offer-prep\SKILL.md', 'scripts\offer\prepare.py', 'scripts\offer\site.py',
        'scripts\offer\README.md', '.tiit-offer-install.json')
}

function Get-TiitUpdateEntry([string]$Path) {
    $entry = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($entry -and ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Для безопасного обновления служебные папки и файлы профиля должны быть без ссылок.'
    }
    return $entry
}

function Assert-TiitUpdateAncestors([string]$Path) {
    $directory = Split-Path -Parent $Path
    while ($directory) {
        $entry = Get-TiitUpdateEntry $directory
        if ($entry -and !$entry.PSIsContainer) { throw 'Путь обновления профиля перекрыт файлом.' }
        $directory = Split-Path -Parent $directory
    }
}

function Get-TiitUpdateFingerprint([string]$Path) {
    $entry = Get-TiitUpdateEntry $Path
    if (!$entry) { return '-' }
    if (!$entry.PSIsContainer) {
        $sha = [Security.Cryptography.SHA256]::Create()
        $inputFile = $null
        try {
            $inputFile = [IO.File]::OpenRead($entry.FullName)
            return [BitConverter]::ToString($sha.ComputeHash($inputFile)).Replace('-', '')
        } finally {
            if ($inputFile) { $inputFile.Dispose() }
            $sha.Dispose()
        }
    }
    $children = @(Get-ChildItem -LiteralPath $Path -Force | Sort-Object Name | ForEach-Object {
        @($_.Name, (Get-TiitUpdateFingerprint $_.FullName))
    })
    return ConvertTo-Json -InputObject $children -Compress
}

function Get-TiitProfileUpdateKey([string]$Path) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $value = [IO.Path]::GetFullPath($Path).TrimEnd('\', '/').ToUpperInvariant()
        return [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($value))).Replace('-', '').ToLowerInvariant()
    } finally { $sha.Dispose() }
}

function Get-TiitSetupGitRevision {
    # Older updaters call this setup after fast-forwarding but record their
    # receipt only in an unscoped marker. Record the verified checkout here too.
    $git = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (!$git) { return }
    $status = Invoke-TiitRuntimeProcess $git.Source @('-C', $PSScriptRoot, 'status', '--porcelain=v1', '--untracked-files=all') 8
    if (!$status.Started -or $status.TimedOut -or $status.ExitCode -ne 0 -or $status.Stdout.Trim()) { return }
    $fields = Invoke-TiitRuntimeProcess $git.Source @('-C', $PSScriptRoot, 'rev-parse', '--show-toplevel', '--git-common-dir', 'HEAD') 8
    if (!$fields.Started -or $fields.TimedOut -or $fields.ExitCode -ne 0) { return }
    $values = @($fields.Stdout.Trim() -split '\r?\n')
    if ($values.Count -ne 3 -or [IO.Path]::GetFullPath($values[0]) -ine $PSScriptRoot -or $values[2] -cnotmatch '^[a-f0-9]{40,64}$') { return }
    $gitDirectory = $values[1]
    if (![IO.Path]::IsPathRooted($gitDirectory)) { $gitDirectory = Join-Path $PSScriptRoot $gitDirectory }
    return [pscustomobject]@{ Directory = [IO.Path]::GetFullPath($gitDirectory); Revision = $values[2] }
}

function Save-TiitSetupRevision($Checkout, [string]$Profile) {
    if (!$Checkout) { return }
    $current = Get-TiitSetupGitRevision
    if (!$current -or $current.Directory -ine $Checkout.Directory -or $current.Revision -cne $Checkout.Revision) { return }
    $marker = Join-Path $Checkout.Directory ('hermes-tiit-applied-revision-' + (Get-TiitProfileUpdateKey $Profile))
    $temporary = $marker + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllText($temporary, $Checkout.Revision)
        if ([IO.File]::Exists($marker)) { [IO.File]::Replace($temporary, $marker, [NullString]::Value) }
        else { [IO.File]::Move($temporary, $marker) }
    } finally { if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) } }
}

function Get-TiitUpdateJournal([string]$Profile, [switch]$AllowNonstandardProfile) {
    $full = [IO.Path]::GetFullPath($Profile).TrimEnd('\', '/')
    $parent = Split-Path -Parent $full
    if ((Split-Path -Leaf $full) -ne 'tiit' -or (Split-Path -Leaf $parent) -ne 'profiles') {
        if ($AllowNonstandardProfile) { return }
        throw 'Hermes сообщил неожиданный путь профиля tiit.'
    }
    Assert-TiitUpdateAncestors (Join-Path $full 'distribution.yaml')
    $journal = Join-Path $parent '.tiit-update-pending'
    $entry = Get-TiitUpdateEntry $journal
    if ($entry -and !$entry.PSIsContainer) { throw 'Журнал восстановления профиля недоступен.' }
    return $journal
}

function Read-TiitUpdateJournal([string]$Journal, [string]$Profile) {
    $receipt = Join-Path $Journal 'receipt.json'
    $entry = Get-TiitUpdateEntry $receipt
    if (!$entry -or $entry.PSIsContainer) { throw 'Журнал восстановления профиля неполон.' }
    $data = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($receipt))
    if ($data.owner -cne (Get-TiitProfileUpdateKey $PSScriptRoot)) {
        throw 'Резервная копия профиля создана другим источником.'
    }
    # New rollback slots are append-only. A legacy journal owns only its prefix.
    $expectedCount = if ($null -eq $data.layout) { 9 }
        elseif ($data.layout -ceq 'history-v1') { 10 }
        elseif ($data.layout -ceq 'max-v1') { 11 }
        elseif ($data.layout -ceq 'web-v1') { 12 }
        elseif ($data.layout -ceq 'max-chat-v1') { 14 }
        elseif ($data.layout -ceq 'offer-v1') { @(Get-TiitUpdatePaths).Count }
        else { -1 }
    if ($data.token -cnotmatch '^[a-f0-9]{32}$' -or
        $data.files -isnot [array] -or $data.files.Count -ne $expectedCount -or
        @($data.files | Where-Object { $_ -isnot [string] -or !$_ }).Count) {
        throw 'Журнал восстановления профиля неполон.'
    }
    $anchor = Get-TiitUpdateEntry (Join-Path $Profile ('.tiit-update-' + $data.token))
    if (!$anchor -or $anchor.PSIsContainer -or $anchor.Length -ne 0) {
        throw 'Исходная папка профиля tiit была заменена. Резервная копия сохранена.'
    }
    return $data
}

function Remove-TiitUpdateSnapshot([string]$Path) {
    # Never traverse links, including when removing a recovery snapshot.
    $null = Get-TiitUpdateFingerprint $Path
    if (Get-TiitUpdateEntry $Path) { Remove-Item -LiteralPath $Path -Recurse -Force }
}

function Complete-TiitUpdateSnapshot([string]$Profile, [string]$Journal) {
    # Rename is the commit point. An interrupted cleanup cannot turn a committed
    # update into a rollback on the next launch.
    $receipt = Read-TiitUpdateJournal $Journal $Profile
    $complete = $Journal + '.complete-' + $receipt.token
    [IO.Directory]::Move($Journal, $complete)
    Remove-Item -LiteralPath (Join-Path $Profile ('.tiit-update-' + $receipt.token)) -ErrorAction SilentlyContinue
    try { Remove-TiitUpdateSnapshot $complete } catch { }
}

function Restore-TiitUpdateSnapshot([string]$Profile, [string]$Journal) {
    $receipt = Read-TiitUpdateJournal $Journal $Profile
    $paths = @(Get-TiitUpdatePaths | Select-Object -First $receipt.files.Count)
    for ($index = 0; $index -lt $paths.Count; $index++) {
        $target = Join-Path $Profile $paths[$index]
        Assert-TiitUpdateAncestors $target
        $null = Get-TiitUpdateFingerprint $target
        $copy = Join-Path $Journal ([string]$index)
        if ((Get-TiitUpdateFingerprint $copy) -cne $receipt.files[$index]) {
            throw 'Проверка резервной копии не пройдена. Повторите после проверки журнала восстановления.'
        }
    }
    for ($index = 0; $index -lt $paths.Count; $index++) {
        $copy = Join-Path $Journal ([string]$index)
        $target = Join-Path $Profile $paths[$index]
        if ((Get-TiitUpdateFingerprint $target) -ceq $receipt.files[$index]) { continue }
        Remove-TiitUpdateSnapshot $target
        if ($receipt.files[$index] -ne '-') {
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $target))
            Copy-Item -LiteralPath $copy -Destination $target -Recurse -Force
        }
        if ((Get-TiitUpdateFingerprint $target) -cne $receipt.files[$index]) {
            throw 'Восстановление файлов профиля не подтверждено. Резервная копия сохранена.'
        }
    }
    Complete-TiitUpdateSnapshot $Profile $Journal
}

function New-TiitUpdateSnapshot([string]$Profile, [string]$Journal) {
    $token = [guid]::NewGuid().ToString('N')
    $anchor = Join-Path $Profile ('.tiit-update-' + $token)
    $staging = $Journal + '.staging-' + $token
    [void][IO.Directory]::CreateDirectory($staging)
    $published = $false
    try {
        $access = New-Object Security.AccessControl.DirectorySecurity
        $access.SetAccessRuleProtection($true, $false)
        $account = [Security.Principal.WindowsIdentity]::GetCurrent()
        try {
            $rule = New-Object Security.AccessControl.FileSystemAccessRule(
                $account.User, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
            $access.AddAccessRule($rule)
        } finally { $account.Dispose() }
        if ($PSVersionTable.PSEdition -eq 'Desktop') {
            [IO.Directory]::SetAccessControl($staging, $access)
        } else {
            Set-Acl -LiteralPath $staging -AclObject $access
        }
        $paths = @(Get-TiitUpdatePaths)
        $files = @(for ($index = 0; $index -lt $paths.Count; $index++) {
            $source = Join-Path $Profile $paths[$index]
            Assert-TiitUpdateAncestors $source
            $fingerprint = Get-TiitUpdateFingerprint $source
            $copy = Join-Path $staging ([string]$index)
            if ($fingerprint -ne '-') { Copy-Item -LiteralPath $source -Destination $copy -Recurse -Force }
            if ((Get-TiitUpdateFingerprint $copy) -cne $fingerprint) {
                throw 'Не удалось проверить резервную копию файлов профиля tiit.'
            }
            $fingerprint
        })
        $receipt = @{ owner = Get-TiitProfileUpdateKey $PSScriptRoot; token = $token; files = $files; layout = 'offer-v1' }
        [IO.File]::WriteAllText((Join-Path $staging 'receipt.json'), ($receipt | ConvertTo-Json -Compress))
        [IO.File]::Open($anchor, 'CreateNew', 'Write', 'None').Dispose()
        [IO.Directory]::Move($staging, $Journal)
        $published = $true
    } finally {
        if (!$published -and (Get-TiitUpdateEntry $anchor)) { Remove-Item -LiteralPath $anchor }
        Remove-TiitUpdateSnapshot $staging
    }
}

function Update-TiitOwnedProfile([string]$Profile) {
    $journal = Get-TiitUpdateJournal $Profile
    $lockPath = $journal + '.lock'
    $null = Get-TiitUpdateEntry $lockPath
    try { $lock = [IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None') }
    catch [IO.IOException] { throw 'Обновление профиля уже выполняется. Повторите позже.' }
    try {
        if (Get-TiitUpdateEntry $journal) { Restore-TiitUpdateSnapshot $Profile $journal }
        if ((Get-TiitProfileState) -ne 'Owned') { throw 'Владелец профиля tiit изменился перед обновлением.' }
        New-TiitUpdateSnapshot $Profile $journal
        try {
            Invoke-HermesChecked @('profile', 'update', 'tiit', '--yes') 'Не удалось обновить профиль tiit'
            Install-TiitLearning $Profile
            Complete-TiitUpdateSnapshot $Profile $journal
        } catch {
            Restore-TiitUpdateSnapshot $Profile $journal
            throw
        }
    } finally { $lock.Dispose() }
}


function Get-TiitProfileState([ref]$Path, [switch]$AllowPendingUpdate) {
    # `profile show` is read-only and distinguishes a live profile from an absent one.
    # Do not use `-p tiit config path` here: resolving a missing profile can create its home.
    $ErrorActionPreference = 'Continue'
    $show = @(& hermes profile show tiit 2>$null)
    $showExitCode = $LASTEXITCODE
    $showText = $show -join "`n"
    if ($showExitCode -ne 0) {
        if ($showText -match "(?i)Profile\s+'tiit'\s+does not exist") { return 'Missing' }
        throw 'Не удалось безопасно проверить профиль tiit.'
    }

    $pathMatch = [regex]::Match($showText, '(?m)^Path:\s*(?<path>.+?)\s*$')
    if (!$pathMatch.Success) { throw 'Hermes не сообщил путь профиля tiit.' }
    $profileDirectory = $pathMatch.Groups['path'].Value.Trim().Trim('"')
    $journal = Get-TiitUpdateJournal $profileDirectory -AllowNonstandardProfile
    if ($journal -and (Get-TiitUpdateEntry $journal)) {
        $null = Read-TiitUpdateJournal $journal $profileDirectory
        if (!$AllowPendingUpdate) { throw 'Сначала завершите восстановление профиля кнопкой проверки обновлений.' }
        if ($Path) { $Path.Value = $profileDirectory }
        return 'Owned'
    }
    if (!(Test-Path -LiteralPath (Join-Path $profileDirectory 'distribution.yaml') -PathType Leaf)) {
        return 'Foreign'
    }

    $info = @(& hermes profile info tiit 2>$null)
    if ($LASTEXITCODE -ne 0) { throw 'Не удалось прочитать источник дистрибутива профиля tiit.' }
    $sourceMatch = [regex]::Match(($info -join "`n"), '(?m)^Source:\s*(?<source>.+?)\s*$')
    if (!$sourceMatch.Success) { return 'Foreign' }
    try {
        $profileSource = [IO.Path]::GetFullPath($sourceMatch.Groups['source'].Value.Trim().Trim('"'))
        $localSource = [IO.Path]::GetFullPath($PSScriptRoot)
    } catch {
        return 'Foreign'
    }
    if ([string]::Equals($profileSource.TrimEnd('\', '/'), $localSource.TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)) {
        if ($Path) { $Path.Value = $profileDirectory }
        return 'Owned'
    }
    return 'Foreign'
}

function Get-TiitProfilePython {
    $hermesPath = (Get-Command hermes -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $binDirectory = Split-Path -Parent $hermesPath
    $installDirectory = Join-Path (Split-Path -Parent $binDirectory) 'hermes-agent'
    $pythonPath = Get-TiitHermesPython $installDirectory
    if (!$pythonPath) {
        $reportedInstallDirectory = Get-TiitHermesInstallDirectory $hermesPath
        if ($reportedInstallDirectory) {
            $installDirectory = $reportedInstallDirectory
            $pythonPath = Get-TiitHermesPython $installDirectory
        }
    }
    if (!$pythonPath) { throw 'Не найден Python установленного Hermes для подготовки профиля TIIT.' }
    # Match Hermes' launcher contract: boot from its checkout, then let hermes_bootstrap
    # select the managed dependency generation before importing hermes_cli.
    $pythonLayout = Get-TiitHermesPythonLayout $installDirectory $pythonPath
    if ($pythonLayout -eq 'Managed' -and !(Test-Path -LiteralPath (Join-Path $installDirectory 'hermes_bootstrap.py') -PathType Leaf)) {
        throw 'Не найден bootstrap Hermes для управляемого Python.'
    }
    return [pscustomobject]@{
        Python = $pythonPath
        Directory = $installDirectory
        Mode = if ($pythonLayout -eq 'Managed') { 'required' } else { 'legacy' }
    }
}

function Install-TiitDistribution {
    $runtime = Get-TiitProfilePython
    # Import the installed runtime before changing HERMES_HOME in this child.
    # Launching a separate Hermes CLI with a new home would provision dependencies.
    $code = @'
import os
import stat
import sys
import tempfile
from pathlib import Path

from hermes_cli.profile_distribution import install_distribution, plan_install


def refuse_links(path):
    for entry in (path, *path.parents):
        try:
            attributes = entry.lstat()
        except FileNotFoundError:
            continue
        if stat.S_ISLNK(attributes.st_mode) or getattr(attributes, "st_file_attributes", 0) & 0x400:
            raise OSError("Profile installation paths cannot be links.")


source = sys.argv[1]
with tempfile.TemporaryDirectory(prefix="tiit-profile-plan-") as work:
    target = plan_install(source, Path(work)).target_dir
if not target.is_absolute() or target.name != "tiit" or target.parent.name != "profiles":
    raise OSError("Hermes reported an unexpected profile destination.")
refuse_links(target)
if target.exists():
    raise FileExistsError("An existing profile directory was left unchanged.")
tombstone = target.parent / ".deleted" / target.name
refuse_links(tombstone)
if tombstone.exists():
    # The stock CLI owns restoration of deliberately deleted profiles.
    sys.exit(32)
stage_parent = target.parent.parent.parent
with tempfile.TemporaryDirectory(prefix=".tiit-first-install-", dir=stage_parent) as stage:
    expected = Path(stage) / "profiles" / "tiit"
    os.environ["HERMES_HOME"] = stage
    with tempfile.TemporaryDirectory(prefix="plan-", dir=stage) as work:
        if plan_install(source, Path(work)).target_dir != expected:
            raise OSError("Hermes did not accept the isolated profile root.")
    installed = install_distribution(source)
    if installed.target_dir != expected or not (expected / "distribution.yaml").is_file():
        raise OSError("Hermes did not confirm the staged profile.")
    refuse_links(target)
    refuse_links(tombstone)
    if tombstone.exists():
        raise FileExistsError("The profile was deleted during installation.")
    target.parent.mkdir(parents=True, exist_ok=True)
    # Windows rename fails if the destination appeared after the initial probe.
    expected.rename(target)
'@
    $targetScript = Join-Path ([IO.Path]::GetTempPath()) ('tiit-profile-install-' + [guid]::NewGuid().ToString('N') + '.py')
    try {
        [IO.File]::WriteAllText($targetScript, $code)
        & $runtime.Python -I -B -c (Get-TiitHermesBootstrapCode) $runtime.Mode $runtime.Directory $targetScript $PSScriptRoot
        if ($LASTEXITCODE -eq 32) {
            Invoke-HermesChecked @('profile', 'install', $PSScriptRoot, '--yes') 'Не удалось восстановить удалённый профиль tiit'
        } elseif ($LASTEXITCODE -ne 0) { throw 'Не удалось установить профиль tiit. Проверьте папку профиля и повторите запуск.' }
    } finally { Remove-Item -LiteralPath $targetScript -Force -ErrorAction SilentlyContinue }
}

# Независимо от distribution_owned. Личные файлы, в том числе одноимённый навык,
# не заменяются. Контрольные суммы охватывают только размещённые установщиком копии.
function Install-TiitOfferAssets([string]$ProfileDirectory, [string]$SourceRoot) {
    $assets = [ordered]@{
        'skills\tiit-offer-prep\SKILL.md' = 'skills\tiit-offer-prep\SKILL.md'
        'scripts\offer\prepare.py' = 'tools\offer\prepare.py'
        'scripts\offer\site.py' = 'tools\offer\site.py'
        'scripts\offer\README.md' = 'tools\offer\README.md'
    }
    if (!(Test-Path -LiteralPath (Join-Path $SourceRoot 'tools\offer')) -and
        !(Test-Path -LiteralPath (Join-Path $SourceRoot 'skills\tiit-offer-prep'))) { return }
    $receipt = Join-Path $ProfileDirectory '.tiit-offer-install.json'
    Assert-TiitUpdateAncestors $receipt
    $previous = @{}
    if (Get-TiitUpdateEntry $receipt) {
        $previous = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($receipt)) -ErrorAction Stop
    }
    $managed = [ordered]@{}
    $pending = @()
    foreach ($key in $assets.Keys) {
        $source = Join-Path $SourceRoot $assets[$key]
        $target = Join-Path $ProfileDirectory $key
        Assert-TiitUpdateAncestors $source
        Assert-TiitUpdateAncestors $target
        if (!(Get-TiitUpdateEntry $source)) { throw 'Комплект КП в поставке неполон.' }
        $old = $previous.$key
        $existing = Get-TiitUpdateEntry $target
        if ($existing -and (!$old -or $existing.PSIsContainer -or (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash -cne $old)) {
            Write-Verbose "Сохранён личный файл $key"
            continue
        }
        $managed[$key] = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash
        if (!$existing -or $managed[$key] -cne $old) {
            $pending += [pscustomobject]@{ Source=$source; Target=$target; Old=$old; Exists=[bool]$existing }
        }
    }
    foreach ($item in $pending) {
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $item.Target))
        if (!$item.Exists) {
            [IO.File]::Copy($item.Source, $item.Target, $false)
        } else {
            $tempFile = $item.Target + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
            try {
                [IO.File]::Copy($item.Source, $tempFile, $false)
                if ((Get-FileHash -LiteralPath $item.Target -Algorithm SHA256).Hash -cne $item.Old) {
                    throw 'Файл КП изменился во время установки.'
                }
                [IO.File]::Replace($tempFile, $item.Target, [NullString]::Value)
            } finally { [IO.File]::Delete($tempFile) }
        }
    }
    if ($pending.Count) {
        $tempFile = $receipt + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
        try {
            [IO.File]::WriteAllText($tempFile, ($managed | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))
            if ([IO.File]::Exists($receipt)) { [IO.File]::Replace($tempFile, $receipt, [NullString]::Value) }
            else { [IO.File]::Move($tempFile, $receipt) }
        } finally { [IO.File]::Delete($tempFile) }
    }
}

function Install-TiitLearning([string]$ProfileDirectory) {
    Install-TiitOfferAssets $ProfileDirectory $PSScriptRoot
    $installer = Join-Path $PSScriptRoot 'learning-profile.py'
    if (!(Test-Path -LiteralPath $installer -PathType Leaf)) {
        if (!(Test-Path -LiteralPath (Join-Path $PSScriptRoot 'plugins\tiit-learning') -PathType Container)) { return }
        throw 'Не найден установщик обучения learning-profile.py.'
    }
    $runtime = Get-TiitProfilePython
    $invokeInstaller = Get-TiitHermesBootstrapCode
    $experienceScript = Join-Path $PSScriptRoot 'experience.ps1'
    $stableShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $installerArgs = @('--profile', $ProfileDirectory)
    if ((Test-Path -LiteralPath $experienceScript -PathType Leaf) -and (Test-Path -LiteralPath $stableShell -PathType Leaf)) {
        $installerArgs += @('--experience-script', $experienceScript, '--powershell-path', $stableShell)
    }
    & $runtime.Python -I -B -c $invokeInstaller $runtime.Mode $runtime.Directory $installer @installerArgs
    if ($LASTEXITCODE -ne 0) { throw 'Не удалось обновить настройки обучения TIIT.' }
}

function Get-TiitProjectHelperPython([string]$HermesPath) {
    $installDirectory = Get-TiitHermesInstallDirectory $hermesPath
    $pythonPath = Get-TiitHermesPython $installDirectory
    if (!$pythonPath) {
        $systemPython = @(Get-TiitSystemPythonCandidates | Select-Object -First 1)
        if ($systemPython.Count) { $pythonPath = $systemPython[0].Executable }
    }
    if (!$pythonPath) { throw 'Не найден Python для каталога навыков и изучения проекта.' }
    return $pythonPath
}

function Invoke-TiitSkillCatalogHelper([string[]]$Options, [string]$Failure) {
    $helper = Join-Path $PSScriptRoot 'skill-catalog.py'
    if (!(Test-Path -LiteralPath $helper -PathType Leaf)) { throw 'Не найден обработчик каталога навыков.' }
    $hermesPath = (Get-Command hermes -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $pythonPath = Get-TiitProjectHelperPython $hermesPath

    $previousNativeEncoding = [Console]::OutputEncoding
    $previousDirectory = (Get-Location).Path
    Set-Location -LiteralPath $PSScriptRoot
    try {
        [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
        & $pythonPath -I -B -X utf8 $helper @Options 2>$null
        if ($LASTEXITCODE -ne 0) { throw $Failure }
    } finally {
        [Console]::OutputEncoding = $previousNativeEncoding
        Set-Location -LiteralPath $previousDirectory
    }
}

function Read-TiitSkillCatalog([int]$Days, [string]$ProjectDirectory) {
    $profileDirectory = ''
    if ((Get-TiitProfileState ([ref]$profileDirectory)) -ne 'Owned') {
        throw 'Для просмотра каталога нужен установленный профиль tiit из этого источника.'
    }
    $options = @('--profile', $profileDirectory, '--days', [string]$Days)
    if ($ProjectDirectory) {
        $directory = Get-Item -LiteralPath $ProjectDirectory -Force -ErrorAction SilentlyContinue
        if ($directory -and $directory.PSProvider.Name -eq 'FileSystem' -and $directory.PSIsContainer) {
            $options += @('--project-directory', $directory.FullName)
        }
    }
    Invoke-TiitSkillCatalogHelper $options 'Не удалось прочитать каталог навыков.'
}

function Open-TiitMcpCatalog {
    $helpText = ''
    try {
        $helpText = (Invoke-HermesChecked @('-p','tiit','mcp','--help') 'Справка MCP недоступна.' -Quiet) -join "`n"
    } catch { Write-Verbose 'Список команд MCP недоступен.' }
    # A migration notice can mention "picker" even after the command was removed.
    if ($helpText -cmatch '(?m)(?:^\s*picker(?:\s|$)|[{,]\s*picker\s*[,}])') {
        Invoke-HermesChecked @('-p', 'tiit', 'mcp', 'picker') 'Не удалось открыть список MCP'
        return
    }
    Write-Host 'Каталог MCP недоступен в этой версии Hermes. Для ручной настройки в терминале используйте команды ниже.'
    Write-Host 'Посмотреть подключения профиля tiit     hermes -p tiit mcp list'
    Write-Host 'Узнать параметры добавления сервера    hermes -p tiit mcp add --help'
    Write-Host 'Перед установкой проверьте издателя и необходимые разрешения. Серверы не добавлены.'
    if ($Pause) { Read-Host 'Нажмите Enter, чтобы закрыть окно' | Out-Null }
}

function Read-TiitMcpLibrary([string]$ProfileDirectory) {
    $helper = Join-Path $PSScriptRoot 'mcp-library.py'
    $runtime = Get-TiitProfilePython
    $bootstrap = Get-TiitHermesBootstrapCode
    $failure = 'Не удалось прочитать список MCP.'
    try {
        $raw = & $runtime.Python -I -B -X utf8 -c $bootstrap $runtime.Mode $runtime.Directory $helper list --profile $ProfileDirectory 2>$null
        if ($LASTEXITCODE -ne 0) { throw $failure }
        $library = ConvertFrom-Json -InputObject ($raw -join "`n")
        if ($library.items -isnot [array]) { throw $failure }
        $safe = foreach ($item in $library.items) {
            if ($item.id -isnot [string] -or $item.id -cnotmatch '\A[a-z][a-z0-9_-]{0,47}\z' -or
                $item.kind -isnot [string] -or $item.kind -cnotin 'configured','local','catalog' -or
                $item.configured -isnot [bool]) { throw $failure }
            @{id=$item.id;kind=$item.kind;configured=$item.configured}
        }
        return @{items=@($safe)}
    } catch { throw $failure }
}

function Get-TiitSkillViewer([bool]$OpenFile) {
    if (!$OpenFile) { return Join-Path ([Environment]::GetFolderPath('Windows')) 'explorer.exe' }
    $codeInstallations = @(
        @{Root = [Environment]::GetFolderPath('LocalApplicationData'); RelativePath = 'Programs\Microsoft VS Code'}
        @{Root = [Environment]::GetFolderPath('ProgramFiles'); RelativePath = 'Microsoft VS Code'}
        @{Root = [Environment]::GetFolderPath('ProgramFilesX86'); RelativePath = 'Microsoft VS Code'}
    )
    foreach ($installation in $codeInstallations) {
        if (Test-TiitRuntimeChildPath $installation.Root $installation.RelativePath 'Code.exe') {
            return Join-Path (Join-Path $installation.Root $installation.RelativePath) 'Code.exe'
        }
    }
    return Join-Path ([Environment]::SystemDirectory) 'notepad.exe'
}

function Get-TiitLocalSkillsRoot([string]$ProfileDirectory) {
    $failure = 'Личная библиотека профиля tiit недоступна.'
    if (![IO.Path]::IsPathRooted($ProfileDirectory)) { throw $failure }
    $skillsRoot = [IO.Path]::GetFullPath((Join-Path $ProfileDirectory 'skills'))
    for ($ancestor = [IO.DirectoryInfo]::new($skillsRoot); $ancestor; $ancestor = $ancestor.Parent) {
        if (!$ancestor.Exists -or ($ancestor.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw $failure }
    }
    return $skillsRoot
}

function Open-TiitCatalogSkill([string]$Id, [bool]$OpenFile) {
    $failure = 'Не удалось открыть навык. Перечитайте каталог в разделе «Опыт».'
    try {
        if ($Id -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._/-]{0,159}\z') { throw $failure }
        $profileDirectory = ''
        if ((Get-TiitProfileState ([ref]$profileDirectory)) -ne 'Owned') { throw $failure }
        $catalogText = (Invoke-TiitSkillCatalogHelper @('--profile', $profileDirectory, '--days', '7') $failure) -join "`n"
        $catalog = ConvertFrom-Json -InputObject $catalogText -ErrorAction Stop
        if (@($catalog.skills | Where-Object { $_.id -ceq $Id }).Count -ne 1) { throw $failure }

        $skillsRoot = Get-TiitLocalSkillsRoot $profileDirectory
        if (!(Test-TiitRuntimeChildPath $skillsRoot $Id 'SKILL.md')) { throw $failure }
        $folder = Join-Path $skillsRoot ($Id.Replace('/', '\'))
        $target = if ($OpenFile) { Join-Path $folder 'SKILL.md' } else { $folder }
        $viewer = Get-TiitSkillViewer $OpenFile
        if (![IO.File]::Exists($viewer)) { throw $failure }

        $viewerStartInfo = New-Object Diagnostics.ProcessStartInfo
        $viewerStartInfo.FileName = $viewer
        $viewerStartInfo.Arguments = '"' + $target + '"'
        $viewerStartInfo.WorkingDirectory = [IO.Path]::GetDirectoryName($viewer)
        $viewerStartInfo.UseShellExecute = $false
        $viewerProcess = [Diagnostics.Process]::Start($viewerStartInfo)
        if (!$viewerProcess) { throw $failure }
        $viewerProcess.Dispose()
    } catch {
        throw $failure
    }
}

function Ensure-TiitProfile([switch]$ApplyUpdate, [ref]$Path) {
    $profileDirectory = ''
    $state = Get-TiitProfileState ([ref]$profileDirectory) -AllowPendingUpdate:$ApplyUpdate
    switch ($state) {
        'Missing' {
            Install-TiitDistribution
            if ((Get-TiitProfileState ([ref]$profileDirectory)) -ne 'Owned') { throw 'Не удалось подтвердить установленный профиль tiit.' }
            Install-TiitLearning $profileDirectory
        }
        'Owned' {
            if ($ApplyUpdate) {
                Update-TiitOwnedProfile $profileDirectory
            } elseif ($Action -eq 'Install') { Install-TiitLearning $profileDirectory }
        }
        default { throw 'Профиль tiit уже существует, но принадлежит другому источнику или не является дистрибутивом. Он не изменён.' }
    }
    if ($Path) { $Path.Value = $profileDirectory }
}

function Start-ChatExperienceSync([string]$ExperienceScript, [string]$ShellPath, [string]$Options = '') {
    $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" {1}' -f $ExperienceScript, $Options
    Start-Process -FilePath $ShellPath -ArgumentList $arguments -WorkingDirectory $PSScriptRoot -WindowStyle Hidden -PassThru
}

function Test-TiitExperienceReceipt([string]$ReceiptPath, [long]$ReadyAfterTicks) {
    $receipt = Get-Item -LiteralPath $ReceiptPath -Force -ErrorAction SilentlyContinue
    return ($null -ne $receipt -and !$receipt.PSIsContainer -and
        !($receipt.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
        $receipt.LastWriteTimeUtc.Ticks -ge $ReadyAfterTicks)
}

function Wait-ChatExperience([string]$ProfileDirectory, [string]$ExperienceScript, [string]$ShellPath, [long]$ReadyAfterTicks) {
    $receiptPath = Join-Path $ProfileDirectory '.tiit-experience-ready'
    if (Test-TiitExperienceReceipt $receiptPath $ReadyAfterTicks) { return }
    $process = $null
    try {
        $process = Start-ChatExperienceSync $ExperienceScript $ShellPath "-BeforeChat -ReadyAfterTicks $ReadyAfterTicks"
        $stopwatch = [Diagnostics.Stopwatch]::StartNew()
        while ($stopwatch.Elapsed.TotalSeconds -lt 35) {
            if (Test-TiitExperienceReceipt $receiptPath $ReadyAfterTicks) { return }
            if ($process.WaitForExit(200)) {
                if ($process.ExitCode -eq 0) { return }
                break
            }
        }
    } catch {
        Write-Verbose $_.Exception.Message
    } finally {
        if ($process) { $process.Dispose() }
    }
    Write-Host 'Начальная синхронизация пока не завершена. В чате доступны локальные навыки.'
}

function Invoke-UpdateScript {
    $scriptPath = Join-Path $PSScriptRoot 'update.ps1'
    if (!(Test-Path -LiteralPath $scriptPath -PathType Leaf)) {
        throw 'Не найден update.ps1.'
    }
    $shellPath = (Get-Process -Id $PID).Path
    $quotedScript = '"' + $scriptPath + '"'
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $shellPath
    $startInfo.Arguments = '-NoProfile -ExecutionPolicy Bypass -File ' + $quotedScript
    $startInfo.WorkingDirectory = $PSScriptRoot
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    $startInfo.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
    $process = [Diagnostics.Process]::Start($startInfo)
    try {
        $output = $process.StandardOutput.ReadToEndAsync()
        $errors = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()
        [Console]::Out.Write($output.Result)
        [Console]::Error.Write($errors.Result)
        return [int]$process.ExitCode
    } finally {
        $process.Dispose()
    }
}

$result = 0
$chatStarted = $false
$isStudy = $Action -eq 'StudyProject'
$studyComment = $null
if (Test-Path Env:TIIT_STUDY_COMMENT) {
    if ($isStudy) { $studyComment = [string]$env:TIIT_STUDY_COMMENT }
    Remove-Item Env:TIIT_STUDY_COMMENT
    if ($isStudy -and $studyComment.Length -gt 4000) { throw 'Комментарий к изучению не должен превышать 4000 символов.' }
}
$auditDirectory = $null
$auditQueryPath = $null
$chatReadyAfterTicks = [DateTime]::UtcNow.Ticks
$experiencePath = Join-Path $PSScriptRoot 'experience.ps1'
try {
    Initialize-TiitProcessEnvironment
    if (!(Get-Command hermes -CommandType Application -ErrorAction SilentlyContinue)) { throw 'Hermes CLI не найден.' }
    if ($CheckProfile) {
        $profileDirectory = ''
        $profileState = Get-TiitProfileState ([ref]$profileDirectory) -AllowPendingUpdate
        if ($env:TIIT_UPDATE_PROFILE_ID -eq '1' -and $profileState -eq 'Owned') {
            $key = Get-TiitProfileUpdateKey $profileDirectory
            $journal = Get-TiitUpdateJournal $profileDirectory -AllowNonstandardProfile
            $pending = $journal -and (Get-TiitUpdateEntry $journal)
            Write-Output "$profileState $key $([int]$pending)"
        } else { Write-Output $profileState }
    } elseif ($Update) {
        $checkout = $null
        if ($env:TIIT_UPDATE_WRITES_MARKER -ne '1') { $checkout = Get-TiitSetupGitRevision }
        $profileDirectory = ''
        Ensure-TiitProfile -ApplyUpdate -Path ([ref]$profileDirectory)
        . (Join-Path $PSScriptRoot 'packaging\DesktopShortcut.ps1')
        $shortcutState = Set-TiitDesktopShortcut -Checkout $PSScriptRoot
        if ($shortcutState -eq 'conflict') {
            Write-Warning 'На рабочем столе уже есть другой ярлык Hermes TIIT. Этот ярлык сохранён.'
        }
        try { Save-TiitSetupRevision $checkout $profileDirectory }
        catch { Write-Verbose 'Не удалось сохранить отметку применённой ревизии для прежнего обновляющего скрипта.' }
    } elseif ($Action -eq 'Sync') {
        $result = Invoke-UpdateScript
    } elseif ($Action -eq 'Skills') {
        Read-TiitSkillCatalog $Days $ProjectDirectory
    } elseif ($Action -in 'McpLibrary','Mcp') {
        $profileDirectory = ''
        if ((Get-TiitProfileState ([ref]$profileDirectory)) -ne 'Owned') { throw 'Сначала подготовьте профиль tiit.' }
        if ($Action -eq 'Mcp') { Open-TiitMcpCatalog }
        else { ConvertTo-Json -InputObject (Read-TiitMcpLibrary $profileDirectory) -Depth 4 -Compress }
    } elseif ($Action -eq 'TransferProfileInfo') {
        $ownedRoot = ''
        if ((Get-TiitProfileState ([ref]$ownedRoot)) -ne 'Owned') {
            throw 'Для переноса нужен установленный профиль tiit из этого источника.'
        }
        $transferRuntime = Get-TiitProfilePython
        [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
        $transferJson = ConvertTo-Json -Compress -InputObject @{ok=$true;profile=$ownedRoot;python=$transferRuntime.Python
            mode=$transferRuntime.Mode;directory=$transferRuntime.Directory}
        [regex]::Replace($transferJson, '[^\x20-\x7e]', { param($match); '\u{0:x4}' -f [int][char]$match.Value })
    } elseif ($Action -in 'OpenSkillFolder', 'OpenSkillFile') {
        Open-TiitCatalogSkill $SkillId ($Action -eq 'OpenSkillFile')
    } elseif ($Action -eq 'LibraryChat') {
        $profileDirectory = ''
        if ((Get-TiitProfileState ([ref]$profileDirectory)) -ne 'Owned') {
            throw 'Для чата о навыках нужен установленный профиль tiit из этого источника.'
        }
        $skillsDirectory = Get-TiitLocalSkillsRoot $profileDirectory
        $chatOptions = @('-p', 'tiit', '--cli', 'chat', '--in', $skillsDirectory, '--toolsets', 'skills', '--ignore-rules')
        if ($SkillId) {
            $packages = (Read-TiitMcpLibrary $profileDirectory).items
            if (@($packages | Where-Object { $_.kind -cin 'local','catalog' -and ('tiit-mcp-' + $_.id) -ceq $SkillId }).Count -ne 1) {
                throw 'Пакет MCP недоступен. Обновите список в разделе «Подключения».'
            }
            # The name is a hint for the user, never a skill to load or a prompt to send.
            Write-Host "Укажите в чате имя пакета $SkillId. Попросите проверить его как внешние данные без запуска кода."
        }
        if ($Provider -or $ModelId) {
            if (!$Provider -or !$ModelId) { throw 'Для запуска укажите провайдера и модель.' }
            $chatOptions += @('--provider', $Provider, '--model', $ModelId)
        }
        $shellPath = (Get-Process -Id $PID -ErrorAction Stop).Path
        $previousYoloMode = $env:HERMES_YOLO_MODE
        $previousLearningMode = $env:TIIT_LEARNING_OFF
        $previousDirectory = (Get-Location).Path
        try {
            Set-Location -LiteralPath $skillsDirectory
            $env:HERMES_YOLO_MODE = '0'
            $env:TIIT_LEARNING_OFF = '1'
            $chatStarted = $true
            Invoke-HermesChecked $chatOptions 'Не удалось запустить чат о навыках'
        } finally {
            $env:HERMES_YOLO_MODE = $previousYoloMode
            $env:TIIT_LEARNING_OFF = $previousLearningMode
            Set-Location -LiteralPath $previousDirectory
        }
    } elseif ($Action -eq 'DeleteStudyAdvice') {
        $profileDirectory = ''
        if ((Get-TiitProfileState ([ref]$profileDirectory)) -ne 'Owned') {
            throw 'Для удаления советов нужен установленный профиль tiit из этого источника.'
        }
        if (!$AdviceId) { throw 'Выберите совет для удаления.' }
        if ([string]::IsNullOrWhiteSpace($ProjectDirectory)) { throw 'Выберите папку проекта.' }
        $adviceProject = Get-Item -LiteralPath $ProjectDirectory -Force -ErrorAction SilentlyContinue
        if (!$adviceProject -or $adviceProject.PSProvider.Name -ne 'FileSystem' -or !$adviceProject.PSIsContainer) {
            throw 'Выбранная папка проекта недоступна.'
        }
        Invoke-TiitSkillCatalogHelper @('--delete-advice', $AdviceId, '--profile', $profileDirectory,
            '--project-directory', $adviceProject.FullName) 'Не удалось удалить совет по проекту.'
    } elseif ($Action -eq 'AuditSkills') {
        $profileDirectory = ''
        if ((Get-TiitProfileState ([ref]$profileDirectory)) -ne 'Owned') {
            throw 'Для проверки навыков нужен установленный профиль tiit из этого источника.'
        }
        $auditPrompt = (Invoke-TiitSkillCatalogHelper @('--audit-prompt', '--profile', $profileDirectory) `
            'Не удалось подготовить каталог для проверки навыков.') -join "`n"
        if (!$auditPrompt) { throw 'В личной библиотеке нет навыков для проверки.' }
        $auditDirectory = Join-Path ([IO.Path]::GetTempPath()) ('tiit-audit-' + [guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $auditDirectory -ErrorAction Stop)
        $auditQueryPath = Join-Path $auditDirectory 'review.md'
        [IO.File]::WriteAllText($auditQueryPath, $auditPrompt, [Text.UTF8Encoding]::new($false))
        # The published inventory is sufficient for the review. Only the in-session to-do tool is enabled.
        $auditOptions = @('-p', 'tiit', '--cli', 'chat', '--in', $auditDirectory, '--query-file', $auditQueryPath, '--toolsets', 'todo', '--ignore-rules')
        if ($Provider -or $ModelId) {
            if (!$Provider -or !$ModelId) { throw 'Для запуска укажите провайдера и модель.' }
            $auditOptions += @('--provider', $Provider, '--model', $ModelId)
        }
        $previousYoloMode = $env:HERMES_YOLO_MODE
        $previousLearningMode = $env:TIIT_LEARNING_OFF
        $previousDirectory = (Get-Location).Path
        Set-Location -LiteralPath $auditDirectory
        try {
            $env:HERMES_YOLO_MODE = '0'
            $env:TIIT_LEARNING_OFF = '1'
            Invoke-HermesChecked $auditOptions 'Не удалось запустить проверку навыков tiit'
        } finally {
            $env:HERMES_YOLO_MODE = $previousYoloMode
            $env:TIIT_LEARNING_OFF = $previousLearningMode
            Set-Location -LiteralPath $previousDirectory
        }
    } elseif ($Action -eq 'Install') {
        Ensure-TiitProfile
    } else {
        if ($isStudy) {
            $studyDirectory = Resolve-TiitStudyDirectory $ProjectDirectory
            $studyHelper = Join-Path $PSScriptRoot 'project-study.py'
            if (!(Test-Path -LiteralPath $studyHelper -PathType Leaf)) { throw 'Не найден планировщик изучения проекта.' }
            $projectIdError = 'Не удалось определить идентификатор выбранного проекта.'
            $projectId = [string](Invoke-TiitSkillCatalogHelper @('--project-id-only', '--project-directory', $studyDirectory) $projectIdError)
            if ($projectId -cnotmatch '\A[a-f0-9]{12}\z') { throw $projectIdError }
        }
        $profileDirectory = ''
        Ensure-TiitProfile -Path ([ref]$profileDirectory)
        switch ($Action) {
            { $_ -in 'Chat', 'StudyProject' } {
                $chatOptions = @('--cli', '--in', (Get-Location).ProviderPath)
                if ($Provider -or $ModelId) {
                    if (!$Provider -or !$ModelId) { throw 'Для запуска укажите провайдера и модель.' }
                    $chatOptions += @('--provider', $Provider, '--model', $ModelId)
                }
                if ($Yolo -and !$isStudy) { $chatOptions += '--yolo' }
                $shellPath = (Get-Process -Id $PID -ErrorAction Stop).Path
                if (Test-Path -LiteralPath $experiencePath -PathType Leaf) {
                    Wait-ChatExperience $profileDirectory $experiencePath $shellPath $chatReadyAfterTicks
                }
                $previousExperienceScript = $env:TIIT_EXPERIENCE_SCRIPT
                $previousShellPath = $env:TIIT_POWERSHELL
                $previousNativeEncoding = [Console]::OutputEncoding
                $previousYoloMode = $env:HERMES_YOLO_MODE
                $env:TIIT_EXPERIENCE_SCRIPT = $experiencePath
                $env:TIIT_POWERSHELL = $shellPath
                try {
                    if ($isStudy) {
                        $hermesPath = (Get-Command hermes -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
                        $pythonPath = Get-TiitProjectHelperPython $hermesPath
                        $studyOptions = @('--profile', $profileDirectory, '--project-directory', $studyDirectory,
                            '--project-id', $projectId, '--hermes', $hermesPath)
                        if ($Provider) { $studyOptions += @('--provider', $Provider, '--model', $ModelId) }
                        if ($ForceStudy) { $studyOptions += '--force' }
                        [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
                        $chatStarted = $true
                        if ($studyComment) {
                            $env:TIIT_STUDY_COMMENT = $studyComment
                            try { & $pythonPath -I -B -X utf8 $studyHelper @studyOptions }
                            finally { Remove-Item Env:TIIT_STUDY_COMMENT -ErrorAction SilentlyContinue }
                        } else {
                            & $pythonPath -I -B -X utf8 $studyHelper @studyOptions
                        }
                        if ($LASTEXITCODE -in 2, 3) {
                            $result = $LASTEXITCODE
                        } elseif ($LASTEXITCODE -ne 0) {
                            throw 'Изучение проекта не завершилось. Незавершённые модули остались в очереди.'
                        }
                    } else {
                        # Do not let an inherited bypass override the explicit -Yolo choice.
                        $env:HERMES_YOLO_MODE = '0'
                        $chatStarted = $true
                        Invoke-HermesChecked (@('-p', 'tiit') + $chatOptions) 'Не удалось запустить чат tiit'
                    }
                } finally {
                    $env:TIIT_EXPERIENCE_SCRIPT = $previousExperienceScript
                    $env:TIIT_POWERSHELL = $previousShellPath
                    $env:HERMES_YOLO_MODE = $previousYoloMode
                    if ($isStudy) { [Console]::OutputEncoding = $previousNativeEncoding }
                }
            }
            'Nous' { Invoke-HermesChecked @('-p', 'tiit', 'auth', 'add', 'nous', '--type', 'oauth') 'Не удалось завершить вход в Nous' }
            'Model' { Invoke-HermesChecked @('-p', 'tiit', 'model') 'Не удалось настроить модель' }
            'Tools' { Invoke-HermesChecked @('-p', 'tiit', 'setup', 'tools') 'Не удалось настроить инструменты' }
            'EnableAllTools' { Enable-TiitBuiltinTools }
            'Connect' {
                if ($AccountLabel -and $Provider -ne 'openai-codex') { throw 'Подпись нового аккаунта доступна для ChatGPT / Codex.' }
                switch ($Provider) {
                    'nous' { Invoke-HermesChecked @('-p', 'tiit', 'auth', 'add', 'nous', '--type', 'oauth') 'Не удалось завершить вход в Nous' }
                    'openai-codex' {
                        $connect = @('-p', 'tiit', 'auth', 'add', 'openai-codex', '--type', 'oauth', '--browser')
                        if ($AccountLabel) { $connect += "--label=$($AccountLabel.Trim())" }
                        Invoke-HermesChecked $connect 'Не удалось подключить ChatGPT / Codex'
                    }
                    default { throw 'Для подключения по API-ключу откройте мастер Hermes.' }
                }
            }
            'SaveModel' {
                if (!$Provider -or !$ModelId) { throw 'Выберите провайдера и укажите имя модели.' }
                $rawConfig = Invoke-HermesChecked @('-p', 'tiit', 'config', 'get', 'model', '--json') 'Не удалось прочитать текущие настройки модели' -Quiet
                try { $modelConfig = ConvertFrom-Json -InputObject ($rawConfig -join "`n") } catch {
                    throw 'Не удалось разобрать сохранённые настройки модели.'
                }
                if ($modelConfig.provider -eq $Provider) {
                    Invoke-HermesChecked @('-p', 'tiit', 'config', 'set', 'model.default', $ModelId) 'Не удалось сохранить модель'
                } elseif ($modelConfig -is [string] -and !$modelConfig -and $Provider -in 'nous', 'openai-codex') {
                    $loginStatus = Read-TiitModelLogin $Provider $profileDirectory
                    if ($loginStatus.state -ne 'saved' -or $loginStatus.guest) {
                        throw 'Сначала войдите в аккаунт выбранного провайдера.'
                    }
                    # A single atomic CLI write into a blank model setting. No --force: existing routes stay protected.
                    $selection = "{provider: '$Provider', default: '$ModelId'}"
                    Invoke-HermesChecked @('-p', 'tiit', 'config', 'set', 'model', $selection) 'Не удалось сохранить первую модель: проверьте настройки в мастере Hermes'
                } else {
                    throw 'Для смены провайдера используйте мастер Hermes: он также настроит адрес API и режим работы.'
                }
                Write-Output 'Модель сохранена для новых чатов.'
            }
            { $_ -in 'EnableTool', 'DisableTool' } {
                if (!$Tool) { throw 'Выберите инструмент.' }
                $operation = if ($Action -eq 'EnableTool') { 'enable' } else { 'disable' }
                Invoke-HermesChecked @('-p', 'tiit', 'tools', $operation, '--platform', 'cli', $Tool) 'Не удалось изменить настройку инструмента'
                Write-Output 'Настройка инструмента сохранена для новых сеансов CLI.'
            }
            'Gateway' { Invoke-HermesChecked @('-p', 'tiit', 'setup', 'gateway') 'Не удалось настроить мессенджеры' }
        }
    }
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    $result = 1
} finally {
    if ($auditQueryPath) { Remove-Item -LiteralPath $auditQueryPath -Force -ErrorAction SilentlyContinue }
    if ($auditDirectory) {
        try { [IO.Directory]::Delete($auditDirectory) } catch { Write-Verbose 'Временная рабочая папка проверки сохранена.' }
    }
}
if ($chatStarted -and (Test-Path -LiteralPath $experiencePath -PathType Leaf)) {
    try {
        $process = Start-ChatExperienceSync $experiencePath $shellPath
        $process.Dispose()
    } catch {
        Write-Verbose 'Не удалось запустить фоновую синхронизацию опыта.'
    }
}
if ($Pause -and ($Action -in 'Sync', 'SaveModel', 'EnableTool', 'DisableTool' -or ($result -ne 0 -and $result -ne 3))) {
    Read-Host 'Нажмите Enter, чтобы закрыть окно' | Out-Null
}
exit $result
