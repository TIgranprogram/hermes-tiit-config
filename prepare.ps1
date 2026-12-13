#requires -Version 5.1
[CmdletBinding()]
param()

function New-TiitPreparationCheck([string]$Id, [string]$Status, [string]$Message) {
    [pscustomobject]@{ id = $Id; status = $Status; message = $Message }
}

function New-TiitPreparationResult(
    [string]$State, [string]$Message, [string]$NextAction, [object[]]$Checks,
    [string]$Provider = '', [string]$LaunchPath = ''
) {
    $result = [ordered]@{
        ok = $State -ne 'failed'
        ready = $State -eq 'ready'
        state = $State
        message = $Message
        nextAction = $NextAction
        provider = $Provider
        checks = $Checks
    }
    if ($LaunchPath) { $result.launchPath = $LaunchPath }
    [pscustomobject]$result
}

function Get-TiitPreparationFileHash([string]$Path, [switch]$AllowMissing) {
    if ($AllowMissing -and !(Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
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

function Invoke-TiitPrepareProcess(
    [string]$Executable, [string[]]$Arguments, [int]$TimeoutSeconds, [string]$Directory,
    [hashtable]$Environment = @{}
) {
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $Executable
    # Windows argv requires doubling backslashes immediately before a quote or a closing quote.
    $start.Arguments = (($Arguments | ForEach-Object {
        '"' + (($_ -replace '(\\*)"','$1$1\"') -replace '(\\+)$','$1$1') + '"'
    }) -join ' ')
    if ([IO.Path]::GetExtension($Executable) -in '.bat', '.cmd') {
        if (($Executable + $start.Arguments).Contains('%')) { throw 'Invalid batch path.' }
        $start.FileName = Join-Path $env:SystemRoot 'System32\cmd.exe'
        $start.Arguments = '/d /v:off /s /c ""' + $Executable + '" ' + $start.Arguments + '"'
    }
    $start.WorkingDirectory = $Directory
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    $start.StandardErrorEncoding = $start.StandardOutputEncoding
    foreach ($key in $Environment.Keys) { $start.EnvironmentVariables[$key] = $Environment[$key] }

    $child = [Diagnostics.Process]::Start($start)
    try {
        $child.StandardInput.Close()
        $output = $child.StandardOutput.ReadToEndAsync()
        $errors = $child.StandardError.ReadToEndAsync()
        if (!$child.WaitForExit($TimeoutSeconds * 1000)) {
            $killerStart = [Diagnostics.ProcessStartInfo]::new(
                (Join-Path $env:SystemRoot 'System32\taskkill.exe'), "/PID $($child.Id) /T /F")
            $killerStart.UseShellExecute = $false
            $killerStart.CreateNoWindow = $true
            $killerStart.RedirectStandardOutput = $true
            $killerStart.RedirectStandardError = $true
            try {
                $killer = [Diagnostics.Process]::Start($killerStart)
                try { [void]$killer.WaitForExit(5000) } finally { $killer.Dispose() }
            } finally {
                if (!$child.HasExited) { try { $child.Kill() } catch [InvalidOperationException] {} }
            }
            return @{ Code = 124; Text = ''; ErrorText = '' }
        }
        if (![Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($output, $errors), 5000)) {
            return @{ Code = 124; Text = ''; ErrorText = '' }
        }
        return @{ Code = $child.ExitCode; Text = $output.Result.Trim(); ErrorText = $errors.Result.Trim() }
    } finally { $child.Dispose() }
}

function Invoke-TiitPrepareScript(
    [string]$Shell, [string]$ScriptPath, [int]$TimeoutSeconds, [hashtable]$Environment = @{}, [string[]]$ScriptArguments = @()
) {
    $arguments = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $ScriptPath) + $ScriptArguments
    Invoke-TiitPrepareProcess $Shell $arguments $TimeoutSeconds (Split-Path -Parent $ScriptPath) $Environment
}

function Get-TiitPrepareEntry([string]$Path, [switch]$Directory) {
    if ($Path -notmatch '^(?:[a-zA-Z]:[\\/]|\\\\[^\\])') { throw 'Invalid local path.' }
    $entry = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($entry.PSIsContainer -ne $Directory.IsPresent -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Invalid local entry.'
    }
    return $entry.FullName
}

function Read-TiitPreparedCheckout([string]$LocalData) {
    $installRoot = Get-TiitPrepareEntry (Join-Path $LocalData 'Programs\Hermes-TIIT') -Directory
    $statePath = Get-TiitPrepareEntry (Join-Path $installRoot 'launch.json')
    $state = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
    $checkout = Get-TiitPrepareEntry $state.checkout -Directory
    $launchPath = Get-TiitPrepareEntry (Join-Path $checkout 'Hermes-TIIT.cmd')
    $bin = Get-TiitPrepareEntry $state.hermesBin -Directory
    $hermes = foreach ($name in 'hermes.exe', 'hermes.cmd', 'hermes.bat') {
        $candidate = Join-Path $bin $name
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            Get-TiitPrepareEntry $candidate
            break
        }
    }
    if (!$hermes) { throw 'Hermes is missing.' }

    $paths = @(Get-TiitLaunchPaths $state | ForEach-Object { Get-TiitPrepareEntry $_ -Directory })
    $environment = @{
        Path = (@($paths) + @($env:Path)) -join ';'
        LOCALAPPDATA = $LocalData
        PYTHONIOENCODING = 'utf-8'
    }
    $hermesHome = Get-TiitLaunchDirectory $state.hermesHome 'hermesHome' -Optional
    if ($hermesHome) { $environment.HERMES_HOME = $hermesHome }
    [pscustomobject]@{
        Directory = $checkout
        Launcher = $launchPath
        Hermes = $hermes
        Environment = $environment
    }
}

function Read-TiitPrepareHermes($Checkout, [string[]]$Arguments) {
    $response = Invoke-TiitPrepareProcess $Checkout.Hermes $Arguments 20 $Checkout.Directory $Checkout.Environment
    if ($response.Code -eq 0) {
        return ($response.Text -replace '\x1b\](?:[^\x07\x1b]|\x1b(?!\\))*(?:\x07|\x1b\\)|\x1b\[[0-?]*[ -/]*[@-~]', '')
    }
}

function Read-TiitLocalAuth([string]$Shell, $Checkout, [string]$Provider) {
    if ($Provider) {
        try {
            $accounts = Get-TiitPrepareEntry (Join-Path $Checkout.Directory 'accounts.ps1')
            $response = Invoke-TiitPrepareScript $Shell $accounts 70 $Checkout.Environment @('-Action', 'Status', '-Provider', $Provider)
            if ($response.Code -eq 0) {
                $status = ConvertFrom-Json -InputObject $response.Text
                if ($status.provider -ceq $Provider -and $status.state -cin 'saved', 'missing') { return $status.state }
            }
        } catch { }
    }
    return 'unknown'
}

function Invoke-TiitPreparationTools([string]$Shell, $Checkout) {
    $message = 'Не удалось проверить встроенные подключения. Откройте «Подключения» через «Настройки → Подготовить Hermes TIIT».'
    try {
        $setup = Get-TiitPrepareEntry (Join-Path $Checkout.Directory 'setup.ps1')
        $result = Invoke-TiitPrepareScript $Shell $setup 90 $Checkout.Environment @('-Action', 'EnableAllTools')
        if ($result.Code -eq 0) {
            return New-TiitPreparationCheck 'tools' 'ok' 'Встроенные подключения подготовлены для новых сеансов CLI.'
        }
        if ($result.ErrorText -match 'Профиль tiit явно блокирует MCP|Общие ограничения сохранены') {
            $message = 'Общие ограничения сохранены. Проверьте подключения через «Настройки → Подготовить Hermes TIIT».'
        }
    } catch { }
    return New-TiitPreparationCheck 'tools' 'pending' $message
}

function Get-TiitPreparationInstallFailure([string]$Text) {
    switch -Regex ($Text) {
        '(?m)^TIIT-INSTALL Переключите существующий клон Hermes TIIT на ветку main' {
            return 'Переключите штатный клон Hermes TIIT на ветку main и повторите подготовку.'
        }
        '(?m)^TIIT-INSTALL В существующем клоне Hermes TIIT есть локальные изменения' {
            return 'Сохраните локальные изменения в клоне Hermes TIIT и повторите подготовку.'
        }
        '(?m)^TIIT-INSTALL (?:Профиль tiit уже существует и принадлежит другому источнику|Папка приложения или источник профиля принадлежат другому репозиторию)' {
            return 'Источник профиля tiit не совпадает со штатным клоном Hermes TIIT. Проверьте принадлежность профиля.'
        }
        '(?m)^TIIT-INSTALL (?:Установка Hermes TIIT уже выполняется|Пульт уже обновляет Hermes TIIT)' {
            return 'Hermes TIIT уже устанавливается или обновляется. Повторите подготовку после завершения.'
        }
        '(?m)^TIIT-INSTALL (?:Нужен рабочий Hermes Agent CLI|Не удалось запустить управляемый Python Hermes|Найдены файлы Hermes без рабочего CLI|Текущий Hermes CLI не поддерживает)' {
            return 'Восстановите установленный Hermes Agent или его управляемый Python и повторите подготовку.'
        }
        '(?m)^TIIT-INSTALL (?:Не удалось подготовить Git|Не удалось получить публичный репозиторий)' {
            return 'Проверьте подключение к GitHub и повторите подготовку Git для Hermes TIIT.'
        }
        '(?m)^TIIT-INSTALL Профиль подготовлен, но Windows не удалось зарегистрировать ярлык' {
            return 'Профиль подготовлен. Повторите подготовку для регистрации ярлыка Windows.'
        }
        default { return 'Установщик не сообщил причину сбоя. Повторно запустите Hermes-TIIT-Setup.exe из меню «Пуск» или папки загрузок; пользовательские данные сохраняются.' }
    }
}

function Get-TiitPreparationStartFailure([object]$ErrorRecord) {
    $exception = $ErrorRecord.Exception
    if ($exception -is [UnauthorizedAccessException] -or
        ($exception -is [ComponentModel.Win32Exception] -and $exception.NativeErrorCode -eq 5)) {
        return 'Windows запретила запуск установщика. Проверьте доступ к папке LocalAppData текущего пользователя и повторите подготовку.'
    }
    if ($exception -is [ComponentModel.Win32Exception] -and $exception.NativeErrorCode -in 2, 3) {
        return 'Не найдены Windows PowerShell или файлы установщика. Запустите Hermes-TIIT-Setup.exe ещё раз, чтобы восстановить установку.'
    }
    return 'Не удалось запустить файл установщика. Запустите Hermes-TIIT-Setup.exe ещё раз; пользовательские данные сохраняются.'
}

function Read-TiitPreparationSync([string]$Shell, $Checkout) {
    try {
        $syncScript = Get-TiitPrepareEntry (Join-Path $Checkout.Directory 'experience.ps1')
        $response = Invoke-TiitPrepareScript $Shell $syncScript 600 $Checkout.Environment
        if ($response.Code -eq 0) {
            $syncResult = ConvertFrom-Json -InputObject $response.Text
            if ($syncResult.ok -is [bool] -and $syncResult.ok) {
                return New-TiitPreparationCheck 'sync' 'ok' 'Приватный опыт синхронизирован.'
            }
        }
        if ($response.ErrorText -match '(?m)^experience\.ps1: remote-auth\s*$') {
            return New-TiitPreparationCheck 'github_auth' 'pending' `
                'Откройте в меню «Пуск» ярлык «Вход в GitHub — Hermes TIIT», затем нажмите «Синхронизировать с GitHub».'
        }
        $message = switch -Regex ($response.ErrorText) {
            '(?m)^experience\.ps1: (remote-repo|remote-permission|remote-identity)\s*$' {
                'Проверьте доступ аккаунта GitHub к приватному хранилищу, затем нажмите «Синхронизировать с GitHub».'; break
            }
            '(?m)^experience\.ps1: (lock-busy|lock-pending)\s*$' {
                'Синхронизация ещё выполняется. Проверьте её результат в разделе «Состояние и архив».'; break
            }
            default { 'Приватная синхронизация не завершилась. Нажмите «Синхронизировать с GitHub».' }
        }
        return New-TiitPreparationCheck 'sync' 'pending' $message
    } catch {
        return New-TiitPreparationCheck 'sync' 'pending' 'Не удалось проверить результат. Нажмите «Синхронизировать с GitHub».'
    }
}

function Invoke-TiitPreparation([string]$RepoRoot, [string]$LocalData, [string]$Shell) {
    $checks = [Collections.Generic.List[object]]::new()
    $stage = 'install'
    $panel = Join-Path $RepoRoot 'panel.ps1'
    try {
        $previousPanel = Get-TiitPreparationFileHash $panel
        $installer = Get-TiitPrepareEntry (Join-Path $RepoRoot 'install.ps1')
        $installed = Invoke-TiitPrepareScript $Shell $installer 3000
        if ($installed.Code -ne 0) {
            $message = if ($installed.Code -eq 124) { 'Подготовка зависимостей не уложилась во время. Повторите подготовку.' }
                else { Get-TiitPreparationInstallFailure ($installed.Text + "`n" + $installed.ErrorText) }
            $checks.Add((New-TiitPreparationCheck $stage 'failed' $message))
            return New-TiitPreparationResult 'failed' $message 'None' $checks.ToArray()
        }
        $checks.Add((New-TiitPreparationCheck $stage 'ok' 'Зависимости проверены и ярлык Windows зарегистрирован.'))

        $stage = 'profile'
        $checkout = Read-TiitPreparedCheckout $LocalData
        $info = Read-TiitPrepareHermes $checkout @('profile', 'info', 'tiit')
        $source = [regex]::Match([string]$info, '(?m)^[ \t]*Source:[ \t]*(?<path>[^\r\n]+)').Groups['path'].Value.Trim().Trim('"')
        if ((Get-TiitPrepareEntry $source -Directory) -ine $checkout.Directory) { throw 'Unexpected profile source.' }
        $checks.Add((New-TiitPreparationCheck $stage 'ok' 'Дистрибутив tiit применён в его штатном клоне.'))
    } catch {
        $message = if ($stage -eq 'profile') { 'Не удалось подтвердить источник подготовленного профиля tiit. Повторите подготовку.' }
            else { Get-TiitPreparationStartFailure $_ }
        $checks.Add((New-TiitPreparationCheck $stage 'failed' $message))
        return New-TiitPreparationResult 'failed' $message 'None' $checks.ToArray()
    }

    $tools = Invoke-TiitPreparationTools $Shell $checkout
    $checks.Add($tools)

    $selection = $null
    $selectionRead = $false
    try {
        $settings = Read-TiitPrepareHermes $checkout @('-p', 'tiit', 'config', 'get', 'model', '--json')
        if ($settings) {
            $selection = ConvertFrom-Json -InputObject $settings
            $selectionRead = $true
        }
    } catch { }
    $provider = [string]$selection.provider
    if ($provider -cnotmatch '\A[a-z0-9][a-z0-9_-]{0,63}\z') { $provider = '' }
    $model = if ($selection -is [string]) { $selection } else { [string]$selection.default }
    $authState = 'needs_model'
    $action = 'Model'
    $authStatus = 'pending'
    if (![string]::IsNullOrWhiteSpace($model)) {
        $checks.Add((New-TiitPreparationCheck 'model' 'ok' 'Модель сохранена в настройках tiit.'))
        $authState = 'connection_unknown'
        $authMessage = 'Модель сохранена. Локальный статус подключения не подтверждён. Можно открыть чат. Кнопка «Настроить модель…» нужна для изменения настроек.'
        $login = Read-TiitLocalAuth $Shell $checkout $provider
        if ($login -eq 'saved') {
            $authState = 'ready'
            $action = 'None'
            $authStatus = 'ok'
            $authMessage = 'Локальная настройка входа для выбранного провайдера найдена.'
        } elseif ($login -eq 'missing') {
            $authState = 'needs_auth'
            if ($provider -cin 'openai-codex', 'nous') {
                $action = 'Connect'
                $authMessage = 'Для выбранного провайдера нужен вход. Нажмите «Войти в браузере».'
            } else {
                $authMessage = 'Модель сохранена. Настройте подключение провайдера через «Настроить модель…».'
            }
        }
    } else {
        $provider = ''
        $authMessage = if ($selectionRead) { 'Выберите провайдера и модель через «Настроить модель…».' }
            else { 'Не удалось прочитать выбор модели. Проверьте настройки через «Настроить модель…».' }
        $checks.Add((New-TiitPreparationCheck 'model' 'pending' $authMessage))
    }
    $checks.Add((New-TiitPreparationCheck 'auth' $authStatus $authMessage))
    $sync = Read-TiitPreparationSync $Shell $checkout
    $checks.Add($sync)

    if ($checkout.Directory -ine [IO.Path]::GetFullPath($RepoRoot).TrimEnd('\', '/') -or
        $previousPanel -ne (Get-TiitPreparationFileHash $panel -AllowMissing)) {
        return New-TiitPreparationResult 'restart_required' 'Откройте Hermes TIIT из меню «Пуск», чтобы продолжить из штатного клона.' `
            'Restart' $checks.ToArray() $provider $checkout.Launcher
    }
    if ($authState -ne 'ready') { return New-TiitPreparationResult $authState $authMessage $action $checks.ToArray() $provider }
    if ($tools.status -ne 'ok') { return New-TiitPreparationResult 'tools_pending' $tools.message 'Tools' $checks.ToArray() $provider }
    if ($sync.status -ne 'ok') { return New-TiitPreparationResult 'sync_pending' $sync.message 'Sync' $checks.ToArray() $provider }
    return New-TiitPreparationResult 'ready' 'Профиль подготовлен. Подключения, модель и вход настроены локально, приватный опыт синхронизирован.' `
        'None' $checks.ToArray() $provider
}

if ($MyInvocation.InvocationName -ne '.') {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    if ([Console]::IsOutputRedirected) { [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false) }
    try {
        . (Join-Path $PSScriptRoot 'packaging\Launch.ps1')
        $localData = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { [Environment]::GetFolderPath('LocalApplicationData') }
        $shell = (Get-Process -Id $PID).Path
        $result = Invoke-TiitPreparation $PSScriptRoot $localData $shell
    } catch {
        $message = 'Не удалось запустить подготовку Hermes TIIT.'
        $result = New-TiitPreparationResult 'failed' $message 'None' @((New-TiitPreparationCheck 'install' 'failed' $message))
    }
    [Console]::Out.WriteLine(($result | ConvertTo-Json -Compress -Depth 5))
    if (!$result.ok) { exit 1 }
    exit 0
}
