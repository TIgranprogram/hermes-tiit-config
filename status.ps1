#requires -Version 5.1
$ErrorActionPreference = 'Stop'
Get-Command hermes -ErrorAction Stop | Out-Null

function Read-HermesStatus([string[]]$Command) {
    $ErrorActionPreference = 'Continue'
    try {
        $output = & hermes -p tiit @Command 2>$null
        if ($LASTEXITCODE -eq 0) {
            ($output -join "`n") -replace '\x1b\](?:[^\x07\x1b]|\x1b(?!\\))*(?:\x07|\x1b\\)|\x1b\[[0-?]*[ -/]*[@-~]', ''
        }
    } catch {
        return
    }
}

function Read-StatusField([string]$Text, [string]$Name, [string]$Fallback = 'Недоступно') {
    $field = [regex]::Match($Text, '(?m)^[ \t]*' + [regex]::Escape($Name) + ':[ \t]*(?<value>[^\r\n]+)')
    if ($field.Success) { return $field.Groups['value'].Value.Trim() }
    return $Fallback
}

$summary = Read-HermesStatus @('status')
$memory = Read-HermesStatus @('memory', 'status')
$tools = Read-HermesStatus @('tools', '--summary')
$mcp = Read-HermesStatus @('mcp', 'list')
$model = Read-StatusField $summary 'Model'
if ($model -eq '(not set)') { $model = 'Не выбрана' }
$gateway = switch -Regex (Read-StatusField $summary 'Gateway') {
    '^(?:✓\s*)?running \(via the default-profile multiplexer\)$' { 'Работает через основной профиль'; break }
    '^(?:✓\s*)?running(?:\s|$)' { 'Работает'; break }
    '^(?:[✗✖]\s*)?(?:not running|stopped)(?:\s|$)' { 'Остановлен'; break }
    default { $_ }
}
$platforms = Read-StatusField $summary 'Platforms'
if ($platforms -eq 'none configured') { $platforms = 'Не настроены' }

function Read-MemoryState([string]$Name) {
    switch -Regex (Read-StatusField $memory $Name) {
        '^enabled\b' { 'Включена'; break }
        '^disabled\b' { 'Выключена'; break }
        default { $_ }
    }
}

$toolNames = @{
    'Browser Automation' = 'Управление браузером'
    'Clarifying Questions' = 'Уточняющие вопросы'
    'Code Execution' = 'Выполнение кода'
    'Computer Use (macOS/Windows/Linux)' = 'Управление компьютером (macOS, Windows, Linux)'
    'Connections' = 'Подключения'
    'Cron Jobs' = 'Задания по расписанию'
    'Task Delegation' = 'Делегирование задач'
    'File Operations' = 'Работа с файлами'
    'Image Generation' = 'Создание изображений'
    'Memory' = 'Память'
    'Session Search' = 'Поиск по истории чатов'
    'Skills' = 'Навыки'
    'Terminal & Processes' = 'Терминал и процессы'
    'Task Planning' = 'Планирование задач'
    'Text-to-Speech' = 'Озвучивание текста'
    'Vision / Image Analysis' = 'Анализ изображений'
    'Web Search & Scraping' = 'Поиск и чтение страниц'
}

'МОДЕЛЬ И ПОДКЛЮЧЕНИЯ'
"Модель: $model"
"Провайдер по данным Hermes: $(Read-StatusField $summary 'Provider')"
"Доступные профилю провайдеры: $(Read-StatusField $summary 'Providers')"
'Список провайдеров не проверяет баланс, квоту или ответ модели.'
''
'СЛУЖБЫ'
"Шлюз: $gateway"
"Мессенджеры: $platforms"
"Задания: $(Read-StatusField $summary 'Jobs')"
''
'ПАМЯТЬ И ИНСТРУМЕНТЫ'
"Встроенная память: $(Read-MemoryState 'Memory injection')"
"Память пользователя: $(Read-MemoryState 'User profile')"
$cliTools = [regex]::Match([string]$tools, '(?m)\bCLI[ \t]+\((?<count>\d+/\d+)\)[ \t]*\r?\n(?<rows>(?:[ ]{4}[^\r\n]*(?:\r?\n|$))*)')
if ($cliTools.Success) {
    "Инструменты CLI включены: $($cliTools.Groups['count'].Value)"
    foreach ($tool in [regex]::Matches($cliTools.Groups['rows'].Value, '(?m)^[ \t]*✓[ \t]+(?<name>[^\r\n]+)')) {
        $name = $tool.Groups['name'].Value.Trim() -replace '^[^A-Za-z0-9]+', ''
        if ($toolNames.ContainsKey($name)) { $name = $toolNames[$name] }
        "  $name"
    }
} else {
    'Инструменты CLI: недоступно'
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
    'Недоступно'
}
