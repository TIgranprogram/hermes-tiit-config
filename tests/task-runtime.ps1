#requires -Version 5.1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\task-runtime.ps1')
$originalLocal = $env:LOCALAPPDATA
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('TIIT тест ' + [guid]::NewGuid().ToString('N'))
$script:children = @()
function Start-Process {
    param($FilePath,$ArgumentList,$WorkingDirectory,[switch]$PassThru,$WindowStyle,$ErrorAction)
    if ($ErrorAction -ne 'Stop' -or $WorkingDirectory -ne $testRoot -or $WindowStyle -ne 'Normal' -or !$PassThru) { throw 'Неверный запуск' }
    $script:command = $ArgumentList
    $child = Microsoft.PowerShell.Management\Start-Process -FilePath $FilePath -ArgumentList '-NoProfile -Command "Start-Sleep -Seconds 30"' -PassThru -WindowStyle Hidden
    $script:children += $child
    return $child
}
function Assert-Blocked([scriptblock]$Action, [string]$Expected) {
    try { & $Action } catch { if ($_.Exception.Message -like "*$Expected*") { return }; throw }
    throw "Не сработала проверка $Expected"
}
try {
    $env:LOCALAPPDATA = $testRoot
    $exe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (@(Get-TiitTasks).Count) { throw 'Ожидался пустой список' }
    $a = [pscustomobject]@{ id=[guid]::NewGuid().ToString('N');name='Тест';folder=$testRoot;prompt="Задание`n" + '& $() "--yolo"';skill='test-skill' }
    $b = [pscustomobject]@{ id=[guid]::NewGuid().ToString('N');name='Другая';folder=$testRoot;prompt='Другой текст';skill='' }
    Save-TiitTasks -Tasks @($a)
    $one = @(Get-TiitTasks)
    if ($one.Count -ne 1 -or $one[0].prompt -cne $a.prompt) { throw 'Ошибка восстановления' }
    Save-TiitTasks -Tasks @($a,$b)
    $a.name = 'Изменена'
    Save-TiitTasks -Tasks @($a,$b)
    if (@(Get-TiitTasks).Count -ne 2 -or @(Get-TiitTasks)[0].name -ne $a.name) { throw 'Ошибка обновления' }
    Assert-Blocked { Save-TiitTasks @($a,$a) } 'повторяются'
    $p = Start-TiitTask $a $exe
    $path = Join-Path (Get-TiitTaskHome) "$($a.id).prompt.txt"
    if ($script:command -cne ('-p tiit chat --cli --query-file "'+$path+'" --skills test-skill') -or [IO.File]::ReadAllText($path) -cne $a.prompt) { throw 'Неверная передача промпта' }
    Assert-Blocked { Start-TiitTask $a $exe } 'уже запущена'
    $q = Start-TiitTask $b $exe
    if (!(Test-TiitTaskRunning $a) -or !(Test-TiitTaskRunning $b) -or $script:command.Contains('--skills')) { throw 'Ошибка параллельной работы' }
    $p.Kill()
    $p.WaitForExit()
    if (Test-TiitTaskRunning $a) { throw 'Ложная блокировка' }
    $a.skill = '--yolo'
    Assert-Blocked { Start-TiitTask $a $exe } 'без пробелов'
    $a.skill = ''
    $a.folder = Join-Path $testRoot 'нет'
    Assert-Blocked { Start-TiitTask $a $exe } 'недоступна'
    Save-TiitTasks @()
    if (@(Get-TiitTasks).Count) { throw 'Ожидалось удаление из списка' }
    'PASS task-runtime'
} finally {
    $env:LOCALAPPDATA = $originalLocal
    foreach ($child in $script:children) { if (!$child.HasExited) { $child.Kill(); $child.WaitForExit() } }
    $full = [IO.Path]::GetFullPath($testRoot)
    if ($full.StartsWith([IO.Path]::GetFullPath([IO.Path]::GetTempPath())) -and [IO.Path]::GetFileName($full) -match '^TIIT тест [a-f0-9]{32}$' -and [IO.Directory]::Exists($full)) {
        Remove-Item -LiteralPath $full -Recurse -Force
    }
}
