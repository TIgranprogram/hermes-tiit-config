#requires -Version 5.1
[CmdletBinding()]
param(
    [switch]$Update,
    [switch]$CheckProfile,
    [ValidateSet('Install', 'Chat', 'Nous', 'Model', 'Tools', 'Mcp', 'Gateway', 'Sync', 'Connect', 'SaveModel', 'EnableTool', 'DisableTool')]
    [string]$Action = 'Install',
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

function Get-TiitProfileState {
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
        return 'Owned'
    }
    return 'Foreign'
}

function Ensure-TiitProfile([switch]$ApplyUpdate) {
    $state = Get-TiitProfileState
    switch ($state) {
        'Missing' {
            Invoke-HermesChecked @('profile', 'install', $PSScriptRoot, '--yes') 'Не удалось установить профиль tiit'
        }
        'Owned' {
            if ($ApplyUpdate) {
                Invoke-HermesChecked @('profile', 'update', 'tiit', '--yes') 'Не удалось обновить профиль tiit'
            }
        }
        default { throw 'Профиль tiit уже существует, но принадлежит другому источнику или не является дистрибутивом. Он не изменён.' }
    }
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
try {
    Get-Command hermes -ErrorAction Stop | Out-Null
    if ($CheckProfile) {
        Write-Output (Get-TiitProfileState)
    } elseif ($Update) {
        Ensure-TiitProfile -ApplyUpdate
    } elseif ($Action -eq 'Sync') {
        $result = Invoke-UpdateScript
    } elseif ($Action -eq 'Install') {
        Ensure-TiitProfile
    } else {
        Ensure-TiitProfile
        switch ($Action) {
            'Chat' {
                $chatOptions = @('--cli', '--in', (Get-Location).ProviderPath)
                if ($Provider -or $ModelId) {
                    if (!$Provider -or !$ModelId) { throw 'Для запуска укажите провайдера и модель.' }
                    $chatOptions += @('--provider', $Provider, '--model', $ModelId)
                }
                if ($Yolo) { $chatOptions += '--yolo' }
                Invoke-HermesChecked (@('-p', 'tiit') + $chatOptions) 'Не удалось запустить чат tiit'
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
if ($Action -eq 'Chat') {
    # Keep the CLI result intact; synchronization is detached and never delays offline chat work.
    $experiencePath = Join-Path $PSScriptRoot 'experience.ps1'
    if (Test-Path -LiteralPath $experiencePath -PathType Leaf) {
        try {
            $shellPath = (Get-Process -Id $PID -ErrorAction Stop).Path
            $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $experiencePath
            Start-Process -FilePath $shellPath -ArgumentList $arguments -WorkingDirectory $PSScriptRoot -WindowStyle Hidden -ErrorAction Stop | Out-Null
        } catch {
            Write-Verbose 'Не удалось запустить фоновую синхронизацию опыта.'
        }
    }
}
if ($Pause -and ($Action -in 'Sync', 'SaveModel', 'EnableTool', 'DisableTool' -or $result -ne 0)) {
    Read-Host 'Нажмите Enter, чтобы закрыть окно' | Out-Null
}
exit $result
