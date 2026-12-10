$ErrorActionPreference = 'Stop'
Get-Command hermes -ErrorAction Stop | Out-Null

function Read-HermesStatus([string[]]$Command) {
    $ErrorActionPreference = 'Continue'
    $output = & hermes -p tiit @Command 2>$null
    if ($LASTEXITCODE -eq 0) {
        ($output -join "`n") -replace '\x1b\[[0-?]*[ -/]*[@-~]', ''
    }
}

function Read-StatusField([string]$Text, [string]$Name, [string]$Fallback = 'Нет данных') {
    $field = [regex]::Match($Text, '(?m)^[ \t]*' + [regex]::Escape($Name) + ':[ \t]*(?<value>[^\r\n]+)')
    if ($field.Success) { return $field.Groups['value'].Value.Trim() }
    return $Fallback
}

$summary = Read-HermesStatus @('status')
if (!$summary) {
    'Профиль tiit недоступен. Откройте чат или мастер подключения, чтобы установить профиль, затем обновите статусы.'
    return
}

$memory = Read-HermesStatus @('memory', 'status')
$tools = Read-HermesStatus @('tools', '--summary')
$mcp = Read-HermesStatus @('mcp', 'list')
$model = Read-StatusField $summary 'Model'
if ($model -eq '(not set)') { $model = 'Не выбрана' }

'МОДЕЛЬ И ПОДКЛЮЧЕНИЯ'
"Модель: $model"
"Провайдер по данным Hermes: $(Read-StatusField $summary 'Provider')"
"Доступные профилю провайдеры: $(Read-StatusField $summary 'Providers')"
'Список провайдеров не проверяет баланс, квоту или ответ модели.'
''
'СЛУЖБЫ'
"Gateway: $(Read-StatusField $summary 'Gateway')"
"Мессенджеры: $(Read-StatusField $summary 'Platforms' 'Не определены')"
"Задания: $(Read-StatusField $summary 'Jobs')"
''
'ПАМЯТЬ И ИНСТРУМЕНТЫ'
"Встроенная память: $(Read-StatusField $memory 'Memory injection')"
"Память пользователя: $(Read-StatusField $memory 'User profile')"
$cliTools = [regex]::Match([string]$tools, '(?m)\bCLI[ \t]+\((?<count>\d+/\d+)\)[ \t]*\r?\n(?<rows>(?:[ ]{4}[^\r\n]*(?:\r?\n|$))*)')
if ($cliTools.Success) {
    "Инструменты CLI включены: $($cliTools.Groups['count'].Value)"
    foreach ($tool in [regex]::Matches($cliTools.Groups['rows'].Value, '(?m)^[ \t]*✓[ \t]+(?<name>[^\r\n]+)')) {
        "  $($tool.Groups['name'].Value.Trim())"
    }
} else {
    'Инструменты CLI: нет данных'
}
''
'MCP-СЕРВЕРЫ'
# Keep the server name and toggle state; transports can contain secrets in URLs or arguments.
$servers = [regex]::Matches([string]$mcp, '(?m)^[ \t]+(?<name>\S+)[ \t]+[^\r\n]*[✓✗][ \t]+(?<state>enabled|disabled)\b')
if ($servers.Count) {
    foreach ($server in $servers) {
        $state = if ($server.Groups['state'].Value -eq 'enabled') { 'включён' } else { 'выключен' }
        "$($server.Groups['name'].Value): $state"
    }
    'Это состояние в настройках, без пробного подключения.'
} elseif ($mcp -match 'No MCP servers configured') {
    'Не настроены'
} else {
    'Нет данных'
}
