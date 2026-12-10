#requires -Version 5.1
param(
    [ValidateSet('All', 'Summary', 'Memory', 'Tools', 'Mcp', 'Paths', 'AuthNous', 'AuthCodex', 'ModelSelection')]
    [string]$Section = 'All'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'runtime.ps1')
Initialize-TiitProcessEnvironment
$hermesPath = (Get-Command hermes -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source
if (!$hermesPath -and $Section -notin 'AuthNous', 'AuthCodex') { throw 'Hermes CLI не найден.' }

function Read-HermesStatus([string[]]$Command) {
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $hermesPath
    $startInfo.Arguments = '-p tiit ' + ($Command -join ' ')
    if ([IO.Path]::GetExtension($hermesPath) -in '.cmd', '.bat') {
        $startInfo.FileName = $env:ComSpec
        $startInfo.Arguments = '/d /s /c ""' + $hermesPath + '" ' + $startInfo.Arguments + '"'
    }
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    $process = $null
    try {
        $process = [Diagnostics.Process]::Start($startInfo)
        $output = $process.StandardOutput.ReadToEndAsync()
        $errors = $process.StandardError.ReadToEndAsync()
        if ($process.WaitForExit(15000) -and $process.ExitCode -eq 0 -and
            [Threading.Tasks.Task]::WaitAll(@($output, $errors), 1000)) {
            $output.Result -replace '\x1b\](?:[^\x07\x1b]|\x1b(?!\\))*(?:\x07|\x1b\\)|\x1b\[[0-?]*[ -/]*[@-~]', ''
        }
    } catch {
        return
    } finally {
        if ($process) {
            try {
                if (!$process.HasExited) { $process.Kill() }
            } catch [InvalidOperationException] {
                # The process exited between HasExited and Kill.
            } finally {
                $process.Dispose()
            }
        }
    }
}

function Read-StatusField([string]$Text, [string]$Name, [string]$Fallback = 'Недоступно') {
    $field = [regex]::Match($Text, '(?m)^[ \t]*' + [regex]::Escape($Name) + ':[ \t]*(?<value>[^\r\n]+)')
    if ($field.Success) { return $field.Groups['value'].Value.Trim() }
    return $Fallback
}

function Read-MemoryState([string]$StatusText, [string]$Name) {
    switch -Regex (Read-StatusField $StatusText $Name) {
        '^enabled\b' { 'Включена'; break }
        '^disabled\b' { 'Выключена'; break }
        default { $_ }
    }
}

if ($Section -in 'All', 'Summary') {
    $summary = Read-HermesStatus @('status')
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
}

if ($Section -in 'All', 'Memory') {
    $memory = Read-HermesStatus @('memory', 'status')
    'ПАМЯТЬ'
    "Встроенная память: $(Read-MemoryState $memory 'Memory injection')"
    "Память пользователя: $(Read-MemoryState $memory 'User profile')"
}

if ($Section -in 'All', 'Tools') {
    $tools = Read-HermesStatus @('tools', '--summary')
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
    'ИНСТРУМЕНТЫ'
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
}

if ($Section -in 'All', 'Mcp') {
    $mcp = Read-HermesStatus @('mcp', 'list')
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
}

if ($Section -eq 'Paths') {
    $result = [string](Read-HermesStatus @('config', 'path'))
    foreach ($line in ($result -split '\r?\n')) {
        $path = $line.Trim()
        if (![IO.Path]::IsPathRooted($path) -or [IO.Path]::GetFileName($path) -ne 'config.yaml') { continue }
        $profileDirectory = [IO.Path]::GetDirectoryName($path)
        if (Test-Path -LiteralPath $profileDirectory -PathType Container) {
            $profileDirectory
            break
        }
    }
}

if ($Section -in 'AuthNous', 'AuthCodex') {
    $providerId = if ($Section -eq 'AuthNous') { 'nous' } else { 'openai-codex' }
    $authView = 'Unknown'
    try {
        $accountsScript = Join-Path $PSScriptRoot 'accounts.ps1'
        $shell = (Get-Process -Id $PID).Path
        $probe = Invoke-TiitRuntimeProcess $shell @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
            '-File', $accountsScript, '-Action', 'Status', '-Provider', $providerId) 70
        if ($probe.Started -and !$probe.TimedOut -and $probe.ExitCode -eq 0) {
            $status = ConvertFrom-Json -InputObject $probe.Stdout
            if ($status.provider -ceq $providerId) {
                if ($status.state -ceq 'missing') { $authView = 'SignedOut' }
                elseif ($status.state -ceq 'saved') { $authView = if ($status.guest) { 'Guest' } else { 'Saved' } }
            }
        }
    } catch { }
    $authView
}

if ($Section -eq 'ModelSelection') {
    $raw = Read-HermesStatus @('config', 'get', 'model', '--json')
    if ($raw) {
        $selection = ConvertFrom-Json -InputObject $raw
        if ($selection -is [string]) {
            [pscustomobject]@{ Provider = ''; Model = $selection; CanInitialize = !$selection }
        } else {
            [pscustomobject]@{ Provider = [string]$selection.provider; Model = [string]$selection.default; CanInitialize = $false }
        }
    }
}
