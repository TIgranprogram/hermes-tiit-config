#requires -Version 5.1
[CmdletBinding()]
param(
    [switch]$Update,
    [switch]$CheckProfile,
    [ValidateSet('Install', 'Chat', 'StudyProject', 'Nous', 'Model', 'Tools', 'Mcp', 'Gateway', 'Sync', 'Connect', 'SaveModel', 'EnableTool', 'DisableTool', 'EnableAllTools', 'Skills')]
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

function Get-TiitProfileState([ref]$Path) {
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

function Install-TiitLearning([string]$ProfileDirectory) {
    $installer = Join-Path $PSScriptRoot 'learning-profile.py'
    if (!(Test-Path -LiteralPath $installer -PathType Leaf)) {
        if (!(Test-Path -LiteralPath (Join-Path $PSScriptRoot 'plugins\tiit-learning') -PathType Container)) { return }
        throw 'Не найден установщик обучения learning-profile.py.'
    }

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
    if (!$pythonPath) { throw 'Не найден Python установленного Hermes для настройки обучения TIIT.' }
    # Match Hermes' launcher contract: boot from its checkout, then let hermes_bootstrap
    # select the managed dependency generation before importing hermes_cli.
    $pythonLayout = Get-TiitHermesPythonLayout $installDirectory $pythonPath
    if ($pythonLayout -eq 'Managed' -and !(Test-Path -LiteralPath (Join-Path $installDirectory 'hermes_bootstrap.py') -PathType Leaf)) {
        throw 'Не найден bootstrap Hermes для управляемого Python.'
    }
    $bootstrapMode = if ($pythonLayout -eq 'Managed') { 'required' } else { 'legacy' }
    $invokeInstaller = Get-TiitHermesBootstrapCode
    $experienceScript = Join-Path $PSScriptRoot 'experience.ps1'
    $stableShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $installerArgs = @('--profile', $ProfileDirectory)
    if ((Test-Path -LiteralPath $experienceScript -PathType Leaf) -and (Test-Path -LiteralPath $stableShell -PathType Leaf)) {
        $installerArgs += @('--experience-script', $experienceScript, '--powershell-path', $stableShell)
    }
    & $pythonPath -I -B -c $invokeInstaller $bootstrapMode $installDirectory $installer @installerArgs
    if ($LASTEXITCODE -ne 0) { throw 'Не удалось обновить настройки обучения TIIT.' }
}

function Read-TiitSkillCatalog([int]$Days) {
    $profileDirectory = ''
    if ((Get-TiitProfileState ([ref]$profileDirectory)) -ne 'Owned') {
        throw 'Для просмотра каталога нужен установленный профиль tiit из этого источника.'
    }
    $helper = Join-Path $PSScriptRoot 'skill-catalog.py'
    if (!(Test-Path -LiteralPath $helper -PathType Leaf)) { throw 'Не найден обработчик каталога навыков.' }
    $hermesPath = (Get-Command hermes -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $installDirectory = Get-TiitHermesInstallDirectory $hermesPath
    $pythonPath = Get-TiitHermesPython $installDirectory
    if (!$pythonPath) {
        $systemPython = @(Get-TiitSystemPythonCandidates | Select-Object -First 1)
        if ($systemPython.Count) { $pythonPath = $systemPython[0].Executable }
    }
    if (!$pythonPath) { throw 'Не найден Python для чтения каталога навыков.' }

    $previousNativeEncoding = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
        & $pythonPath -I -B -X utf8 $helper --profile $profileDirectory --days $Days
        if ($LASTEXITCODE -ne 0) { throw 'Не удалось прочитать каталог навыков.' }
    } finally { [Console]::OutputEncoding = $previousNativeEncoding }
}

function Ensure-TiitProfile([switch]$ApplyUpdate, [ref]$Path) {
    $profileDirectory = ''
    $state = Get-TiitProfileState ([ref]$profileDirectory)
    switch ($state) {
        'Missing' {
            Invoke-HermesChecked @('profile', 'install', $PSScriptRoot, '--yes') 'Не удалось установить профиль tiit'
            if ((Get-TiitProfileState ([ref]$profileDirectory)) -ne 'Owned') { throw 'Не удалось подтвердить установленный профиль tiit.' }
            Install-TiitLearning $profileDirectory
        }
        'Owned' {
            if ($ApplyUpdate) {
                Invoke-HermesChecked @('profile', 'update', 'tiit', '--yes') 'Не удалось обновить профиль tiit'
            }
            if ($ApplyUpdate -or $Action -eq 'Install') { Install-TiitLearning $profileDirectory }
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
$chatReadyAfterTicks = [DateTime]::UtcNow.Ticks
$experiencePath = Join-Path $PSScriptRoot 'experience.ps1'
try {
    Initialize-TiitProcessEnvironment
    if (!(Get-Command hermes -CommandType Application -ErrorAction SilentlyContinue)) { throw 'Hermes CLI не найден.' }
    if ($CheckProfile) {
        Write-Output (Get-TiitProfileState)
    } elseif ($Update) {
        Ensure-TiitProfile -ApplyUpdate
        . (Join-Path $PSScriptRoot 'packaging\DesktopShortcut.ps1')
        $shortcutState = Set-TiitDesktopShortcut -Checkout $PSScriptRoot
        if ($shortcutState -eq 'conflict') {
            Write-Warning 'На рабочем столе уже есть другой ярлык Hermes TIIT. Этот ярлык сохранён.'
        }
    } elseif ($Action -eq 'Sync') {
        $result = Invoke-UpdateScript
    } elseif ($Action -eq 'Skills') {
        Read-TiitSkillCatalog $Days
    } elseif ($Action -eq 'Install') {
        Ensure-TiitProfile
    } else {
        if ($isStudy) {
            $studyDirectory = Resolve-TiitStudyDirectory $ProjectDirectory
            $studyPrompt = Join-Path (Join-Path $PSScriptRoot 'prompts') 'study-project.md'
            if (!(Test-Path -LiteralPath $studyPrompt -PathType Leaf) -or
                [string]::IsNullOrWhiteSpace([IO.File]::ReadAllText($studyPrompt, [Text.Encoding]::UTF8))) {
                throw 'Не найдено начальное задание для изучения проекта.'
            }
        }
        $profileDirectory = ''
        Ensure-TiitProfile -Path ([ref]$profileDirectory)
        switch ($Action) {
            { $_ -in 'Chat', 'StudyProject' } {
                # The native query-file transport seeds the first turn and keeps the
                # REPL attached to this console without putting its contents in argv.
                $chatOptions = if ($isStudy) {
                    @('--cli', 'chat', '--in', $studyDirectory, '--query-file', $studyPrompt)
                } else {
                    @('--cli', '--in', (Get-Location).ProviderPath)
                }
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
                $previousYoloMode = $env:HERMES_YOLO_MODE
                $env:TIIT_EXPERIENCE_SCRIPT = $experiencePath
                $env:TIIT_POWERSHELL = $shellPath
                if ($isStudy) { $env:HERMES_YOLO_MODE = '0' }
                $chatStarted = $true
                try {
                    Invoke-HermesChecked (@('-p', 'tiit') + $chatOptions) 'Не удалось запустить чат tiit'
                } finally {
                    $env:TIIT_EXPERIENCE_SCRIPT = $previousExperienceScript
                    $env:TIIT_POWERSHELL = $previousShellPath
                    if ($isStudy) { $env:HERMES_YOLO_MODE = $previousYoloMode }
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
            'Mcp' { Invoke-HermesChecked @('-p', 'tiit', 'mcp', 'picker') 'Не удалось открыть список MCP' }
            'Gateway' { Invoke-HermesChecked @('-p', 'tiit', 'setup', 'gateway') 'Не удалось настроить мессенджеры' }
        }
    }
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    $result = 1
}
if ($chatStarted -and (Test-Path -LiteralPath $experiencePath -PathType Leaf)) {
    try {
        $process = Start-ChatExperienceSync $experiencePath $shellPath
        $process.Dispose()
    } catch {
        Write-Verbose 'Не удалось запустить фоновую синхронизацию опыта.'
    }
}
if ($Pause -and ($Action -in 'Sync', 'SaveModel', 'EnableTool', 'DisableTool' -or $result -ne 0)) {
    Read-Host 'Нажмите Enter, чтобы закрыть окно' | Out-Null
}
exit $result
