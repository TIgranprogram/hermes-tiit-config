#requires -Version 5.1
$errors = $null
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path "$PSScriptRoot\..\..").Path
$original = $env:LOCALAPPDATA
$testRoot = Join-Path $env:TEMP ('tiit-offer-' + [guid]::NewGuid().ToString('N'))
try {
    Add-Type -AssemblyName System.Windows.Forms
    $env:LOCALAPPDATA = $testRoot
    $fixtureSource = Join-Path $testRoot 'source'
    $profileDir = Join-Path $testRoot 'profile'
    $setup = [Management.Automation.Language.Parser]::ParseFile("$root\setup.ps1",[ref]$null,[ref]$errors)
    if ($errors) { throw $errors[0] }
    foreach ($node in $setup.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in 'Install-TiitOfferAssets','Assert-TiitUpdateAncestors','Get-TiitUpdateEntry','Get-TiitUpdatePaths'},$false)) {
        . ([scriptblock]::Create($node.Extent.Text))
    }
    if (@(Get-TiitUpdatePaths).Count -ne 19) { throw 'Проверить версию журнала обновления' }
    $skill = 'skills\tiit-offer-prep\SKILL.md'
    foreach ($file in $skill,'tools\offer\prepare.py','tools\offer\site.py','tools\offer\README.md') {
        $dest = Join-Path $fixtureSource $file
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dest))
        [IO.File]::Copy((Join-Path $root $file),$dest)
    }
    Install-TiitOfferAssets $profileDir $fixtureSource
    if (![IO.File]::Exists((Join-Path $profileDir $skill))) { throw 'Навык не установлен' }
    [IO.File]::WriteAllText((Join-Path $profileDir $skill), 'personal')
    [IO.File]::WriteAllText("$profileDir\scripts\offer\data-core-root.local.txt", 'local')
    [IO.File]::WriteAllText("$fixtureSource\tools\offer\prepare.py", 'new')
    Install-TiitOfferAssets $profileDir $fixtureSource
    if ([IO.File]::ReadAllText("$profileDir\scripts\offer\prepare.py") -ne 'new' -or
        [IO.File]::ReadAllText("$profileDir\scripts\offer\data-core-root.local.txt") -ne 'local' -or
        [IO.File]::ReadAllText((Join-Path $profileDir $skill)) -ne 'personal') { throw 'Конфликт обновления' }
    $personal = Join-Path $testRoot 'personal'
    [void][IO.Directory]::CreateDirectory("$personal\skills\tiit-offer-prep")
    [IO.File]::WriteAllText((Join-Path $personal $skill), 'custom')
    Install-TiitOfferAssets $personal $fixtureSource
    if ([IO.File]::ReadAllText((Join-Path $personal $skill)) -ne 'custom') { throw 'Заменён локальный навык' }
    $form = New-Object Windows.Forms.Form
    $pageTasks = New-Object Windows.Forms.Panel
    $pageOffer = New-Object Windows.Forms.Panel
    $panelInteraction = @{ UserInteracted = $false }
    $tree = [Management.Automation.Language.Parser]::ParseFile("$root\panel.ps1",[ref]$null,[ref]$errors)
    if ($errors) { throw $errors[0] }
    foreach ($node in $tree.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in 'New-PanelGrid','New-PanelButton','New-PanelLabel'},$false)) {
        . ([scriptblock]::Create($node.Extent.Text))
    }
    . "$root\task-runtime.ps1"
    . "$root\panel-tasks.ps1"
    Update-TiitOfferPage
    if ($offerStart.Enabled) { throw 'Запуск без задачи' }
    $offerState.folder = $testRoot
    Update-TiitOfferPage
    if (!$offerStart.Enabled -or @(Get-TiitTasks).Count) { throw 'Новый профиль не готов' }
    $offerState.folder = $null
    $a = [pscustomobject]@{ id=[guid]::NewGuid().ToString('N'); name='Тест'; folder=$testRoot; prompt='тест'; skill='test' }
    $b = [pscustomobject]@{ id=[guid]::NewGuid().ToString('N'); name='КП'; folder=$testRoot; prompt='КП'; skill='tiit-offer-prep' }
    Save-TiitTasks @($a)
    Save-TiitTasks @($a,$b)
    Update-TiitOfferPage
    if (!$offerStart.Enabled -or $offerResults.Enabled) { throw $offerStatus.Text }
    $other = Join-Path $testRoot 'Другой проект'
    [void][IO.Directory]::CreateDirectory("$other\Для Data Core")
    $offerState.folder = $other
    Update-TiitOfferPage
    if (!$offerResults.Enabled -or $offerFolder.Text -ne $other) { throw 'Выбор проекта' }
    function Get-Command { [pscustomobject]@{ Source='fake.exe' } }
    function Start-TiitTask($Task,$HermesPath) {
        if ($Task.id -ne $b.id -or $Task.folder -ne $other -or $HermesPath -ne 'fake.exe') { throw 'Ошибка запуска' }
        Write-TiitTaskJson (Join-Path (Get-TiitTaskHome) "$($Task.id).run.json") @{ processId=$PID; started=(Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks.ToString() }
    }
    $offerStart.PerformClick()
    if (!$panelInteraction.UserInteracted -or $offerError.Text -or $offerStart.Enabled -or !(Test-TiitTaskRunning $b)) { throw "Запуск или блокировка $($offerError.Text)" }
    $stored = @(Get-TiitTasks)
    if ($stored.Count -ne 2 -or $stored[0].id -ne $a.id -or $stored[1].folder -ne $testRoot) { throw 'Потеря сохранённых настроек' }
    'Offer OK'
} finally {
    $env:LOCALAPPDATA = $original
    foreach ($ctrl in @($offerTimer,$taskTimer,$pageOffer,$pageTasks,$form)) { if ($ctrl) { $ctrl.Dispose() } }
    if ($testRoot.StartsWith($env:TEMP) -and (Test-Path -LiteralPath $testRoot)) { Remove-Item -LiteralPath $testRoot -Recurse -Force }
}