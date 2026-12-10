#requires -Version 5.1
[CmdletBinding()]
param(
    [switch]$Update,
    [switch]$CheckProfile,
    [ValidateSet('Install', 'Chat', 'Nous', 'Model', 'Tools', 'Mcp', 'Gateway', 'Sync', 'Connect', 'SaveModel', 'EnableTool', 'DisableTool', 'Skills')]
    [string]$Action = 'Install',
    [ValidateSet(7, 30, 90)]
    [int]$Days = 30,
    [ValidateSet('nous', 'openai-codex', 'openrouter', 'deepseek', 'anthropic')]
    [string]$Provider,
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._:/@+-]{0,159}$')]
    [string]$ModelId,
    [ValidateSet('web', 'terminal', 'file', 'memory', 'browser')]
    [string]$Tool,
    [switch]$Yolo,
    [switch]$Pause
)

$ErrorActionPreference = 'Stop'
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
        $versionOutput = Invoke-HermesChecked @('--version') 'Не удалось определить расположение Hermes' -Quiet
        $installMatch = [regex]::Match(($versionOutput -join "`n"), '(?m)^Install directory:\s*(?<path>.+?)\s*$')
        if ($installMatch.Success) {
            $installDirectory = $installMatch.Groups['path'].Value.Trim().Trim('"')
            $pythonPath = Get-TiitHermesPython $installDirectory
        }
    }
    if (!$pythonPath) { throw 'Не найден Python установленного Hermes для настройки обучения TIIT.' }
    # Add the checkout used by the Windows launcher to isolated Python.
    $invokeInstaller = "import runpy, sys; sys.path.insert(0, sys.argv.pop(1)); runpy.run_path(sys.argv.pop(1), run_name='__main__')"
    $experienceScript = Join-Path $PSScriptRoot 'experience.ps1'
    $stableShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $installerArgs = @('--profile', $ProfileDirectory)
    if ((Test-Path -LiteralPath $experienceScript -PathType Leaf) -and (Test-Path -LiteralPath $stableShell -PathType Leaf)) {
        $installerArgs += @('--experience-script', $experienceScript, '--powershell-path', $stableShell)
    }
    & $pythonPath -I -B -c $invokeInstaller $installDirectory $installer @installerArgs
    if ($LASTEXITCODE -ne 0) { throw 'Не удалось обновить настройки обучения TIIT.' }
}

function Get-TiitHermesPython([string]$InstallDirectory) {
    if (!(Test-Path -LiteralPath (Join-Path $InstallDirectory 'hermes_cli\config.py') -PathType Leaf)) { return }
    foreach ($relativePath in @('venv\Scripts\python.exe', '.venv\Scripts\python.exe')) {
        $candidate = Join-Path $InstallDirectory $relativePath
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
}

function Read-TiitSkillCatalog([int]$Days) {
    $profileDirectory = ''
    if ((Get-TiitProfileState ([ref]$profileDirectory)) -ne 'Owned') {
        throw 'Для просмотра каталога нужен установленный профиль tiit из этого источника.'
    }
    $helper = Join-Path $PSScriptRoot 'skill-catalog.py'
    if (!(Test-Path -LiteralPath $helper -PathType Leaf)) { throw 'Не найден обработчик каталога навыков.' }
    $hermesPath = (Get-Command hermes -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $installDirectory = Join-Path (Split-Path -Parent (Split-Path -Parent $hermesPath)) 'hermes-agent'
    $pythonPath = Get-TiitHermesPython $installDirectory
    if (!$pythonPath) {
        $pythonPath = (Get-Command python, python3 -CommandType Application -ErrorAction SilentlyContinue |
            Where-Object { $_.Source -notmatch '(?i)\\WindowsApps\\' } | Select-Object -First 1).Source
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
$chatReadyAfterTicks = [DateTime]::UtcNow.Ticks
$experiencePath = Join-Path $PSScriptRoot 'experience.ps1'
try {
    Get-Command hermes -ErrorAction Stop | Out-Null
    if ($CheckProfile) {
        Write-Output (Get-TiitProfileState)
    } elseif ($Update) {
        Ensure-TiitProfile -ApplyUpdate
    } elseif ($Action -eq 'Sync') {
        $result = Invoke-UpdateScript
    } elseif ($Action -eq 'Skills') {
        Read-TiitSkillCatalog $Days
    } elseif ($Action -eq 'Install') {
        Ensure-TiitProfile
    } else {
        $profileDirectory = ''
        Ensure-TiitProfile -Path ([ref]$profileDirectory)
        switch ($Action) {
            'Chat' {
                $chatOptions = @('--cli', '--in', (Get-Location).ProviderPath)
                if ($Provider -or $ModelId) {
                    if (!$Provider -or !$ModelId) { throw 'Для запуска укажите провайдера и модель.' }
                    $chatOptions += @('--provider', $Provider, '--model', $ModelId)
                }
                if ($Yolo) { $chatOptions += '--yolo' }
                $shellPath = (Get-Process -Id $PID -ErrorAction Stop).Path
                if (Test-Path -LiteralPath $experiencePath -PathType Leaf) {
                    Wait-ChatExperience $profileDirectory $experiencePath $shellPath $chatReadyAfterTicks
                }
                $previousExperienceScript = $env:TIIT_EXPERIENCE_SCRIPT
                $previousShellPath = $env:TIIT_POWERSHELL
                $env:TIIT_EXPERIENCE_SCRIPT = $experiencePath
                $env:TIIT_POWERSHELL = $shellPath
                $chatStarted = $true
                try {
                    Invoke-HermesChecked (@('-p', 'tiit') + $chatOptions) 'Не удалось запустить чат tiit'
                } finally {
                    $env:TIIT_EXPERIENCE_SCRIPT = $previousExperienceScript
                    $env:TIIT_POWERSHELL = $previousShellPath
                }
            }
            'Nous' { Invoke-HermesChecked @('-p', 'tiit', 'auth', 'add', 'nous', '--type', 'oauth') 'Не удалось завершить вход в Nous' }
            'Model' { Invoke-HermesChecked @('-p', 'tiit', 'model') 'Не удалось настроить модель' }
            'Tools' { Invoke-HermesChecked @('-p', 'tiit', 'setup', 'tools') 'Не удалось настроить инструменты' }
            'Connect' {
                switch ($Provider) {
                    'nous' { Invoke-HermesChecked @('-p', 'tiit', 'auth', 'add', 'nous', '--type', 'oauth') 'Не удалось завершить вход в Nous' }
                    'openai-codex' { Invoke-HermesChecked @('-p', 'tiit', 'auth', 'add', 'openai-codex', '--type', 'oauth', '--browser') 'Не удалось подключить ChatGPT / Codex' }
                    default { throw 'Для подключения по API-ключу откройте мастер Hermes.' }
                }
            }
            'SaveModel' {
                if (!$Provider -or !$ModelId) { throw 'Выберите провайдера и укажите имя модели.' }
                $rawConfig = Invoke-HermesChecked @('-p', 'tiit', 'config', 'get', 'model', '--json') 'Не удалось прочитать текущие настройки модели' -Quiet
                $modelConfig = ConvertFrom-Json -InputObject ($rawConfig -join "`n")
                if ($modelConfig.provider -eq $Provider) {
                    Invoke-HermesChecked @('-p', 'tiit', 'config', 'set', 'model.default', $ModelId) 'Не удалось сохранить модель'
                } elseif ($modelConfig -is [string] -and !$modelConfig -and $Provider -in 'nous', 'openai-codex') {
                    $loginStatus = Invoke-HermesChecked @('-p', 'tiit', 'auth', 'status', $Provider) 'Не удалось проверить сохранённый вход' -Quiet
                    if (!($loginStatus -match ('^' + [regex]::Escape($Provider) + ': logged in\b'))) {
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
