#requires -Version 5.1
[CmdletBinding()]
param(
    [switch]$Update,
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

function Invoke-HermesChecked([string[]]$Command, [string]$Failure, [switch]$Quiet) {
    $ErrorActionPreference = 'Continue'
    if ($Quiet) {
        & hermes @Command 2>$null
    } else {
        & hermes @Command
    }
    if ($LASTEXITCODE -ne 0) { throw "$Failure (код Hermes: $LASTEXITCODE)." }
}

function Install-TiitIfMissing {
    try {
        Invoke-HermesChecked @('profile', 'info', 'tiit') 'Не удалось прочитать профиль tiit' -Quiet | Out-Null
        return
    } catch {
        Invoke-HermesChecked @('profile', 'install', $PSScriptRoot, '--yes') 'Не удалось установить профиль tiit'
    }
}

$result = 0
try {
    Get-Command hermes -ErrorAction Stop | Out-Null
    if ($Update) {
        Invoke-HermesChecked @('profile', 'update', 'tiit') 'Не удалось обновить профиль tiit'
    } elseif ($Action -eq 'Install') {
        Invoke-HermesChecked @('profile', 'install', $PSScriptRoot, '--yes') 'Не удалось установить профиль tiit'
    } else {
        if ($Action -eq 'Sync') {
            & git -C $PSScriptRoot pull --ff-only
            if ($LASTEXITCODE -ne 0) { throw 'Не удалось скачать обновления из Git.' }
        }
        Install-TiitIfMissing
        switch ($Action) {
            'Chat' {
                $chatOptions = @('--cli', '--in', (Get-Location).ProviderPath)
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
                $currentProvider = Invoke-HermesChecked @('-p', 'tiit', 'config', 'get', 'model.provider') 'Сначала настройте провайдера в мастере Hermes' -Quiet
                if ($currentProvider -ne $Provider) {
                    throw 'Для смены провайдера используйте мастер Hermes: он также настроит адрес API и режим работы.'
                }
                Invoke-HermesChecked @('-p', 'tiit', 'config', 'set', 'model.default', $ModelId) 'Не удалось сохранить модель'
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
            'Sync' { Invoke-HermesChecked @('profile', 'update', 'tiit', '--yes') 'Не удалось обновить профиль tiit' }
        }
    }
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    $result = 1
}
if ($Pause -and ($Action -in 'Sync', 'Connect', 'SaveModel', 'EnableTool', 'DisableTool' -or $result -ne 0)) {
    Read-Host 'Нажмите Enter, чтобы закрыть окно' | Out-Null
}
exit $result
