#requires -Version 5.1
# Личные данные хранятся за пределами обновляемой папки пульта.
function Get-TiitTaskHome {
    if (!$env:LOCALAPPDATA) { throw 'Не удалось определить папку локальных данных Windows.' }
    return (Join-Path $env:LOCALAPPDATA 'HermesTIIT')
}

function Assert-TiitTaskId($Task) {
    if ([string]$Task.id -notmatch '\A[0-9a-f]{32}\z') { throw 'Неверный идентификатор задачи.' }
}

function Assert-TiitTasks([object[]]$Tasks) {
    $ids = @{}
    foreach ($entry in $Tasks) {
        Assert-TiitTaskId $entry
        if ($ids.ContainsKey($entry.id)) { throw 'Идентификаторы задач повторяются.' }
        $ids[$entry.id] = $true
        foreach ($field in 'name','folder','prompt') {
            if ($entry.$field -isnot [string] -or [string]::IsNullOrWhiteSpace($entry.$field)) {
                throw 'Укажите название, папку и задание.'
            }
        }
        if ($entry.skill -and [string]$entry.skill -notmatch '\A[a-z0-9][a-z0-9_.-]*\z') {
            throw 'Укажите имя одного навыка без пробелов и пути, например project-study.'
        }
    }
}

function Get-TiitTasks {
    $file = Join-Path (Get-TiitTaskHome) 'tasks.json'
    if (![IO.File]::Exists($file)) { return }
    try {
        $raw = [IO.File]::ReadAllText($file)
        if (!$raw.TrimStart().StartsWith('[')) { throw 'Ожидается список.' }
        $entries = ConvertFrom-Json -InputObject $raw -ErrorAction Stop
        Assert-TiitTasks -Tasks $entries
        foreach ($entry in $entries) { $entry }
    } catch { throw "Не удалось прочитать список задач. Проверьте $file. $($_.Exception.Message)" }
}

function Write-TiitTaskJson([string]$Path, $Value) {
    $tmp = "$Path.$([Guid]::NewGuid().ToString('N')).tmp"
    try {
        $json = ConvertTo-Json -InputObject $Value -Depth 6 -ErrorAction Stop
        [IO.File]::WriteAllText($tmp, $json, [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($Path)) {
            [IO.File]::Replace($tmp, $Path, "$Path.bak")
        } else {
            [IO.File]::Move($tmp, $Path)
        }
    } finally { [IO.File]::Delete($tmp) }
}

function Save-TiitTasks([object[]]$Tasks) {
    Assert-TiitTasks -Tasks $Tasks
    $homeDir = Get-TiitTaskHome
    try {
        [void][IO.Directory]::CreateDirectory($homeDir)
        $items = @($Tasks | Select-Object id,name,folder,prompt,skill)
        Write-TiitTaskJson (Join-Path $homeDir 'tasks.json') $items
    } catch { throw "Не удалось сохранить задачи. $($_.Exception.Message)" }
}

function Test-TiitTaskRunning($Task) {
    Assert-TiitTaskId $Task
    $file = Join-Path (Get-TiitTaskHome) "$($Task.id).run.json"
    if (![IO.File]::Exists($file)) { return $false }
    try {
        $record = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($file)) -ErrorAction Stop
        $proc = Get-Process -Id $record.processId -ErrorAction SilentlyContinue
        if (!$proc) { return $false }
        # Исключить повторное использование PID после перезагрузки.
        return ($proc.StartTime.ToUniversalTime().Ticks.ToString() -eq $record.started)
    } catch { throw 'Не удалось проверить предыдущий запуск задачи.' }
}

function Start-TiitTask($Task, [string]$HermesPath) {
    Assert-TiitTasks -Tasks @($Task)
    if (![IO.File]::Exists($HermesPath) -or [IO.Path]::GetExtension($HermesPath) -ne '.exe') {
        throw 'Исполняемый файл Hermes не найден. Проверьте настройки.'
    }
    if ($Task.folder -notmatch '^(?:[a-z]:[\\/]|\\\\)' -or ![IO.Directory]::Exists($Task.folder)) {
        throw 'Рабочая папка недоступна. Укажите полный путь к существующей папке.'
    }
    $homeDir = Get-TiitTaskHome
    [void][IO.Directory]::CreateDirectory($homeDir)
    $prefix = Join-Path $homeDir $Task.id
    try {
        $lock = [IO.File]::Open("$prefix.lock", 'OpenOrCreate', 'ReadWrite', 'None')
    } catch { throw 'Задача запускается в другом окне или папка недоступна.' }
    try {
        if (Test-TiitTaskRunning -Task $Task) { throw 'Задача уже запущена. Перейдите в открытый чат.' }
        # Пользовательский текст не проходит через командную строку или оболочку.
        $query = "$prefix.prompt.txt"
        [IO.File]::WriteAllText($query, $Task.prompt, [Text.UTF8Encoding]::new($false))
        $arguments = '-p tiit chat --cli --query-file "' + $query + '"'
        if ($Task.skill) { $arguments += ' --skills ' + $Task.skill }
        $proc = Start-Process -FilePath $HermesPath -ArgumentList $arguments -WorkingDirectory $Task.folder -PassThru -WindowStyle Normal -ErrorAction Stop
        if ($proc.HasExited) { throw 'Hermes завершился сразу после запуска.' }
        Write-TiitTaskJson "$prefix.run.json" @{ processId=$proc.Id; started=$proc.StartTime.ToUniversalTime().Ticks.ToString() }
        return $proc
    } catch { throw "Запуск задачи. $($_.Exception.Message)" }
    finally { $lock.Dispose() }
}
