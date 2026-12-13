$skillCatalogState = @{
    Process = $null
    Output = $null
    Errors = $null
    Days = 30
    Loaded = $false
    LoadingControls = $false
    Skills = @()
    SkillSnapshot = ''
    ProjectId = ''
    ProjectNames = $null
    CatalogProject = ''
    RequestedProject = ''
    StartedAt = [DateTime]::MinValue
    RefreshAfter = [DateTime]::MinValue
}

$skillLayout = New-PanelGrid @(-100) @(40, 8, 62, 8, 60, 8, -100, 26, 8, 118)
$skillLayout.Dock = 'Top'
$skillLayout.Height = [Math]::Max(538, $pageSkills.ClientSize.Height)
$pageSkills.Controls.Add($skillLayout)
$pageSkills.Add_ClientSizeChanged({ $skillLayout.Height = [Math]::Max(538, $pageSkills.ClientSize.Height) })

$skillFilters = New-PanelGrid @(102, 8, -47, 8, -53) @(-100)
$skillMode = New-Object System.Windows.Forms.ComboBox
$skillMode.Name = 'skillMode'
$skillMode.AccessibleName = 'Раздел опыта'
$skillMode.DropDownStyle = 'DropDownList'
$skillMode.Dock = 'Fill'
$skillMode.Margin = [System.Windows.Forms.Padding]::new(0, 7, 0, 3)
$skillMode.Items.AddRange(@('Навыки', 'Скрипты'))
$skillMode.SelectedIndex = 0
$skillFilters.Controls.Add($skillMode, 0, 0)
$skillCategory = New-Object System.Windows.Forms.ComboBox
$skillCategory.Name = 'skillCategory'
$skillCategory.AccessibleName = 'Категория навыков'
$skillCategory.DropDownStyle = 'DropDownList'
$skillCategory.Dock = 'Fill'
$skillCategory.Margin = [System.Windows.Forms.Padding]::new(0, 7, 0, 3)
[void]$skillCategory.Items.Add('Все категории')
$skillCategory.SelectedIndex = 0
$skillFilters.Controls.Add($skillCategory, 2, 0)
$skillProjectFilter = New-Object System.Windows.Forms.ComboBox
$skillProjectFilter.Name = 'skillProjectFilter'
$skillProjectFilter.AccessibleName = 'Фильтр по папке проекта'
$skillProjectFilter.DropDownStyle = 'DropDownList'
$skillProjectFilter.Dock = 'Fill'
$skillProjectFilter.Margin = [System.Windows.Forms.Padding]::new(0, 7, 0, 3)
$skillProjectFilter.Items.AddRange(@('Вся библиотека', 'Выбранный проект и общие'))
$skillProjectFilter.SelectedIndex = 0
$skillFilters.Controls.Add($skillProjectFilter, 4, 0)
$skillLayout.Controls.Add($skillFilters, 0, 0)

$skillActions = New-PanelGrid @(-33, 8, -38, 8, -29) @(40, 22)
$skillReload = New-PanelButton 'Перечитать с диска' { Start-TiitSkillCatalog -Force }
$skillReload.Name = 'refreshSkillsButton'
$skillActions.Controls.Add($skillReload, 0, 0)
$skillSyncButton = New-PanelButton 'Синхронизировать с GitHub' { Start-ExperienceSync }
$skillSyncButton.Name = 'skillSyncButton'
$skillActions.Controls.Add($skillSyncButton, 2, 0)
$skillAuditButton = New-PanelButton 'Проверить навыки' { Start-PanelAction 'AuditSkills' }
$skillAuditButton.Name = 'skillAuditButton'
$skillActions.Controls.Add($skillAuditButton, 4, 0)
$auditHelp = 'Проверка использует текущую модель и расходует её лимит. Она открывает отдельный отчёт по личной библиотеке. Синхронизация запускается отдельно.'
$skillAuditButton.AccessibleDescription = $auditHelp
$panelHints.SetToolTip($skillAuditButton, $auditHelp)
$skillAuditNote = New-PanelLabel 'Проверка навыков использует текущую модель и расходует её лимит.'
$skillAuditNote.Name = 'skillAuditNote'
$skillActions.Controls.Add($skillAuditNote, 0, 1)
$skillActions.SetColumnSpan($skillAuditNote, 5)
$skillLayout.Controls.Add($skillActions, 0, 2)

$skillUsageHeading = New-PanelGrid @(-100, 8, 105) @(-100)
$skillDays = New-Object System.Windows.Forms.ComboBox
$skillDays.Name = 'skillDays'
$skillDays.AccessibleName = 'Период учёта токенов и стоимости'
$skillDays.DropDownStyle = 'DropDownList'
$skillDays.Dock = 'Fill'
$skillDays.Margin = [System.Windows.Forms.Padding]::Empty
$skillDays.DisplayMember = 'Label'
foreach ($period in @(@(7, '7 дней'), @(30, '30 дней'), @(90, '90 дней'))) {
    [void]$skillDays.Items.Add([pscustomobject]@{ Days = $period[0]; Label = $period[1] })
}
$skillDays.SelectedIndex = 1
$skillUsageHeading.Controls.Add($skillDays, 2, 0)

$skillMemoryCard = New-PanelCard 'skillMemoryCard' @(-100, 12, 143) @(-100)
$skillMemoryDescription = New-PanelLabel 'Память профиля хранит устойчивый контекст и предпочтения. Навыки описывают проверенные процедуры.'
$skillMemoryDescription.Name = 'skillMemoryDescription'
$skillMemoryCard.Controls.Add($skillMemoryDescription, 0, 0)
$skillMemoryButton = New-PanelButton 'Открыть память' { Show-PanelMemory }
$skillMemoryButton.Name = 'skillMemoryButton'
$skillMemoryCard.Controls.Add($skillMemoryButton, 2, 0)
$skillLayout.Controls.Add($skillMemoryCard, 0, 4)

$skillUsageCard = New-PanelCard 'skillUsageCard' @(-50, 16, -50) @(26, 22, 22, -100)
$skillUsageTitle = New-PanelLabel 'Расходы профиля tiit' -Heading
$skillUsageHeading.Controls.Add($skillUsageTitle, 0, 0)
$skillUsageCard.Controls.Add($skillUsageHeading, 0, 0)
$skillUsageCard.SetColumnSpan($skillUsageHeading, 3)
$skillUsageTokens = New-PanelLabel 'Вход / выход: —'
$skillUsageTokens.Name = 'skillUsageTokens'
$skillUsageCache = New-PanelLabel 'Кеш чтение / запись: —'
$skillUsageCache.Name = 'skillUsageCache'
$skillUsageCost = New-PanelLabel 'Расчётная стоимость: —'
$skillUsageCost.Name = 'skillUsageCost'
$skillUsageAuxiliary = New-PanelLabel 'В т. ч. доп. разборы: —'
$skillUsageAuxiliary.Name = 'skillUsageAuxiliary'
foreach ($label in @($skillUsageTokens, $skillUsageCache, $skillUsageCost, $skillUsageAuxiliary)) { $label.AutoEllipsis = $true }
$skillUsageCard.Controls.Add($skillUsageTokens, 0, 1)
$skillUsageCard.Controls.Add($skillUsageCache, 2, 1)
$skillUsageCard.Controls.Add($skillUsageCost, 0, 2)
$skillUsageCard.Controls.Add($skillUsageAuxiliary, 2, 2)
$skillUsageCoverage = New-PanelLabel ''
$skillUsageCoverage.Name = 'skillUsageCoverage'
$skillUsageCoverage.AutoEllipsis = $true
$skillUsageCard.Controls.Add($skillUsageCoverage, 0, 3)
$skillUsageCard.SetColumnSpan($skillUsageCoverage, 3)
$skillLayout.Controls.Add($skillUsageCard, 0, 9)

$skillResults = New-PanelGrid @(-36, 8, -64) @(-100)
$skillListCard = New-PanelCard 'skillListCard' @(-100) @(29, -100)
$skillListHeading = New-PanelLabel 'Библиотека' -Heading
$skillListCard.Controls.Add($skillListHeading, 0, 0)
$skillList = New-Object System.Windows.Forms.TreeView
$skillList.Name = 'skillList'
$skillList.AccessibleName = 'Навыки выбранной категории'
$skillList.Dock = 'Fill'
$skillList.BorderStyle = 'None'
$skillList.HideSelection = $false
$skillList.ShowLines = $false
$skillList.FullRowSelect = $true
$skillList.ShowNodeToolTips = $true
$skillList.Indent = 16
$skillList.Margin = [System.Windows.Forms.Padding]::Empty
$skillListCard.Controls.Add($skillList, 0, 1)
$skillResults.Controls.Add($skillListCard, 0, 0)
$skillDetail = New-PanelCard 'skillDetailCard' @(-100) @(29, 23, -100, 0)
$skillTitle = New-PanelLabel 'Выберите навык' -Heading
$skillTitle.Name = 'skillTitle'
$skillTitle.AutoEllipsis = $true
$skillDetail.Controls.Add($skillTitle, 0, 0)
$skillScope = New-PanelLabel ''
$skillScope.Name = 'skillScope'
$skillScope.AutoEllipsis = $true
$skillDetail.Controls.Add($skillScope, 0, 1)
$skillSteps = New-Object System.Windows.Forms.TextBox
$skillSteps.Name = 'skillSteps'
$skillSteps.AccessibleName = 'Назначение, условия и шаги навыка'
$skillSteps.Dock = 'Fill'
$skillSteps.BorderStyle = 'None'
$skillSteps.BackColor = [System.Drawing.Color]::White
$skillSteps.ReadOnly = $true
$skillSteps.Multiline = $true
$skillSteps.ScrollBars = 'Vertical'
$skillSteps.Margin = [System.Windows.Forms.Padding]::Empty
$skillDetail.Controls.Add($skillSteps, 0, 2)
$skillCopyTask = New-PanelButton 'Скопировать задание' {
    $scriptItem = $skillList.SelectedNode.Tag
    if (!$scriptItem.path) { return }
    $task = "В активном профиле tiit открой связанный файл личного навыка через skill_view (name='$($scriptItem.skill.id)', file_path='$($scriptItem.path)'). Проверь область применения, параметры и побочные эффекты. Дождись моего отдельного подтверждения перед запуском или изменениями."
    try {
        [System.Windows.Forms.Clipboard]::SetText($task)
        $skillCatalogMessage.Text = 'Задание скопировано.'
    } catch {
        $skillCatalogMessage.Text = 'Не удалось скопировать задание. Повторите попытку.'
    }
}
$skillCopyTask.Name = 'skillCopyTask'
$skillCopyTask.Visible = $false
$skillCopyTask.Enabled = $false
$skillDetail.Controls.Add($skillCopyTask, 0, 3)
$skillResults.Controls.Add($skillDetail, 2, 0)
$skillLayout.Controls.Add($skillResults, 0, 6)
$skillCatalogMessage = New-PanelLabel 'Ожидание данных профиля…'
$skillCatalogMessage.Name = 'skillCatalogMessage'
$skillCatalogMessage.AutoEllipsis = $true
$skillLayout.Controls.Add($skillCatalogMessage, 0, 7)

function Get-TiitSkillGroup($Item) {
    if ($Item.scope -ceq 'portable') { return 'portable' }
    if ($Item.scope -ceq 'project' -and $Item.project_id -cmatch '\A[a-f0-9]{12}\z') { return 'project' }
    return 'other'
}

function Show-TiitSkillDetails {
    $scriptMode = $skillMode.SelectedIndex -eq 1
    $selection = $skillList.SelectedNode
    $tag = $selection.Tag
    $item = if ($scriptMode) { $tag.skill } else { $tag }
    $skillCopyTask.Enabled = $scriptMode -and [bool]$item
    if (!$item) {
        $skillTitle.Text = if ($scriptMode) { 'Выберите скрипт' } else { 'Выберите навык' }
        $skillScope.Text = ''
        $skillSteps.Text = if ($selection -and !$selection.Nodes.Count) { $selection.ToolTipText } else { '' }
        return
    }

    $skillTitle.Text = [string]$item.title
    $scope = switch (Get-TiitSkillGroup $item) {
        'portable' { 'Переносимый' }
        'project' { if ($item.project_id -ceq $skillCatalogState.ProjectId) { 'Выбранный проект' } else { 'Связан с проектом' } }
        'other' { 'Без привязки к проекту' }
    }
    $skillScope.Text = '{0} · {1}' -f $item.category, $scope
    $body = if ($scriptMode) {
        "Файл навыка: $($tag.path)`n`nСкопируйте задание в чат Hermes, чтобы проверить условия и параметры скрипта перед запуском."
    } elseif ($item.steps) { ([string]$item.steps) -replace '(?m)^#{1,6}[ \t]+', '' } else { 'Шаги недоступны.' }
    $details = @([string]$item.description, $body) | Where-Object { $_ }
    $detailText = ($details -join "`r`n`r`n") -replace '\r?\n', [Environment]::NewLine
    if ($skillSteps.Text -ne $detailText) {
        $skillSteps.Text = $detailText
        $skillSteps.SelectionStart = 0
    }
}

function Show-TiitSkillList {
    if ($skillCatalogState.LoadingControls) { return }
    $selectedName = $skillList.SelectedNode.Name
    $selectedPath = $skillList.SelectedNode.FullPath
    $expandedBefore = @{}
    $pendingNodes = [Collections.Generic.Queue[System.Windows.Forms.TreeNode]]::new()
    foreach ($branch in $skillList.Nodes) { $pendingNodes.Enqueue($branch) }
    while ($pendingNodes.Count) {
        $node = $pendingNodes.Dequeue()
        $expandedBefore[$node.FullPath] = $node.IsExpanded
        foreach ($child in $node.Nodes) { $pendingNodes.Enqueue($child) }
    }
    $scriptMode = $skillMode.SelectedIndex -eq 1
    $skillListHeading.Text = if ($scriptMode) { 'Скрипты' } else { 'Библиотека' }
    $skillList.AccessibleName = if ($scriptMode) { 'Скрипты выбранной категории' } else { 'Навыки выбранной категории' }
    $skillCopyTask.Visible = $scriptMode
    $skillDetail.RowStyles[3].Height = if ($scriptMode) { 36 } else { 0 }
    $category = if ($skillCategory.SelectedIndex -gt 0) { [string]$skillCategory.SelectedItem } else { '' }
    $selectedOnly = $skillProjectFilter.SelectedIndex -eq 1
    $filtered = @($skillCatalogState.Skills | Where-Object {
        (!$category -or $_.category -eq $category) -and (!$scriptMode -or $_.scripts) -and
        (!$selectedOnly -or $_.scope -ceq 'portable' -or
            ($skillCatalogState.ProjectId -and $_.project_id -ceq $skillCatalogState.ProjectId))
    })
    $groups = [ordered]@{ project = 'Проекты'; portable = 'Общие'; other = 'Без привязки' }
    $entryCount = 0
    $skillCatalogState.LoadingControls = $true
    $skillList.BeginUpdate()
    try {
        $skillList.Nodes.Clear()
        $nextSelection = $null
        $firstEntry = $null
        $selectedProjectEntry = $null
        foreach ($key in $groups.Keys) {
            if ($selectedOnly -and $key -eq 'other') { continue }
            $branch = $skillList.Nodes.Add($key, $groups[$key])
            if ($branch.FullPath -eq $selectedPath) { $nextSelection = $branch }
            $groupSkills = @($filtered | Where-Object { (Get-TiitSkillGroup $_) -eq $key })
            $containers = if ($key -eq 'project') {
                foreach ($project in @($groupSkills | Group-Object project_id)) {
                    $id = $project.Name
                    $name = if ($skillCatalogState.ProjectNames) { $skillCatalogState.ProjectNames.$id }
                    if (!$name) { $name = 'Проект {0}' -f $id.Substring(0, 8) }
                    [pscustomobject]@{ Id = $id; Name = $name; Skills = $project.Group }
                }
            } else { [pscustomobject]@{ Id = ''; Name = ''; Skills = $groupSkills } }
            foreach ($container in @($containers | Sort-Object Name)) {
                $parent = $branch
                if ($container.Id) {
                    $parent = $branch.Nodes.Add($container.Id, $container.Name)
                    if ($parent.FullPath -eq $selectedPath) { $nextSelection = $parent }
                }
                foreach ($group in @($container.Skills | Group-Object category | Sort-Object Name)) {
                    $node = $parent.Nodes.Add($group.Name, $group.Name)
                    if ($node.FullPath -eq $selectedPath) { $nextSelection = $node }
                    foreach ($item in $group.Group) {
                        $entries = if ($scriptMode) { $item.scripts } else { @([string]$item.title) }
                        foreach ($entry in $entries) {
                            $entryName = if ($scriptMode) { '{0}:{1}' -f $item.id, $entry } else { [string]$item.id }
                            $leaf = $node.Nodes.Add($entryName, $entry)
                            $leaf.Tag = if ($scriptMode) { [pscustomobject]@{ skill = $item; path = $entry } } else { $item }
                            $leaf.ToolTipText = if ($scriptMode) { '{0} · {1}' -f $item.title, $entry } else { [string]$item.title }
                            if (!$firstEntry) { $firstEntry = $leaf }
                            if (!$selectedProjectEntry -and $container.Id -and $container.Id -ceq $skillCatalogState.ProjectId) {
                                $selectedProjectEntry = $leaf
                            }
                            if ($entryName -ceq $selectedName) { $nextSelection = $leaf }
                            $entryCount++
                        }
                    }
                    if ($expandedBefore[$node.FullPath]) { $node.Expand() }
                }
                if ($container.Id -and $expandedBefore[$parent.FullPath]) { $parent.Expand() }
            }
            $branch.ToolTipText = if ($key -eq 'project' -and $selectedOnly -and !$skillCatalogState.ProjectId) {
                'Выберите доступную папку проекта на странице «Работа».'
            } elseif ($scriptMode) { 'В этой группе пока нет скриптов.' } else { 'В этой группе пока нет навыков.' }
            if ($expandedBefore[$branch.FullPath]) { $branch.Expand() }
        }
        $skillList.SelectedNode = if ($nextSelection) { $nextSelection } elseif ($selectedProjectEntry) { $selectedProjectEntry } else { $firstEntry }
    } finally {
        $skillList.EndUpdate()
        $skillCatalogState.LoadingControls = $false
    }
    Show-TiitSkillDetails
    $skillCatalogMessage.Text = if ($scriptMode -and !$entryCount) { 'В выбранном разделе пока нет скриптов.' }
        elseif ($scriptMode) { 'Скриптов в списке: {0}' -f $entryCount }
        elseif (!$entryCount) { 'В выбранном разделе пока нет навыков.' }
        else { 'Навыков в списке: {0}' -f $entryCount }
}

function Format-TiitUsageMetric($Value, [string]$Format = 'N0') {
    if ($null -eq $Value) { return 'нет данных' }
    return ([decimal]$Value).ToString($Format, [Globalization.CultureInfo]::CurrentCulture)
}

function Format-TiitUsageCost($Metrics) {
    if ($Metrics.cost_status -eq 'included') { return 'включено в подписку' }
    if ($null -eq $Metrics.cost_usd) { return 'нет данных' }
    return '{0} USD' -f (Format-TiitUsageMetric $Metrics.cost_usd '0.00######')
}

function Show-TiitSkillUsage($Usage) {
    $measurement = $Usage
    $coverage = 'Сессии этого ПК, начатые за выбранный период.'
    $skillUsageTitle.Text = 'Расходы профиля tiit за {0} дней' -f $Usage.days
    if ($Usage.totals_complete -eq $false -and $Usage.main) {
        $measurement = $Usage.main
        $skillUsageTitle.Text = 'Основные чаты tiit за {0} дней' -f $Usage.days
        $coverage += ' По дополнительным вызовам данные неполные.'
    }
    $skillUsageTokens.Text = 'Вход / выход: {0} / {1}' -f (Format-TiitUsageMetric $measurement.input_tokens), (Format-TiitUsageMetric $measurement.output_tokens)
    $skillUsageCache.Text = 'Кеш чтение / запись: {0} / {1}' -f (Format-TiitUsageMetric $measurement.cache_read_tokens), (Format-TiitUsageMetric $measurement.cache_write_tokens)
    $costLabel = switch ($measurement.cost_status) {
        'actual' { 'Фактическая стоимость' }
        'estimated' { 'Расчётная стоимость' }
        default { 'Стоимость' }
    }
    $skillUsageCost.Text = '{0}: {1}' -f $costLabel, (Format-TiitUsageCost $measurement)
    $aux = if ($Usage.learning) { $Usage.learning } else { $Usage.auxiliary }
    $auxLabel = if ($Usage.learning) { 'Обучение' } else { 'Доп. разборы' }
    if ($measurement -eq $Usage) { $auxLabel = 'В т. ч. ' + $auxLabel.ToLowerInvariant() }
    $skillUsageAuxiliary.Text = '{0}: {1}' -f $auxLabel, (Format-TiitUsageCost $aux)
    $panelHints.SetToolTip($skillUsageAuxiliary, ('Вход / выход: {0} / {1}. Кеш чтение / запись: {2} / {3}. Все доп. вызовы: {4}.' -f
        (Format-TiitUsageMetric $aux.input_tokens), (Format-TiitUsageMetric $aux.output_tokens),
        (Format-TiitUsageMetric $aux.cache_read_tokens), (Format-TiitUsageMetric $aux.cache_write_tokens),
        (Format-TiitUsageCost $Usage.auxiliary)))
    if ($measurement.cost_status -eq 'no-activity') { $coverage = 'Новых сессий этого ПК за выбранный период нет.' }
    $skillUsageCoverage.Text = if ($Usage.coverage) { [string]$Usage.coverage } else { $coverage }
    $coverageTooltip = $skillUsageCoverage.Text
    if ($Usage.since_utc) {
        try {
            $since = [DateTimeOffset]$Usage.since_utc
            $coverageTooltip += ' Начало периода: {0:g}.' -f $since.ToLocalTime()
        } catch { Write-Verbose 'Не удалось прочитать время начала периода.' }
    }
    $panelHints.SetToolTip($skillUsageCoverage, $coverageTooltip)
    foreach ($label in @($skillUsageTokens, $skillUsageCache, $skillUsageCost)) { $panelHints.SetToolTip($label, $label.Text) }
}

function Start-TiitSkillCatalog([switch]$Force) {
    if ($skillCatalogState.Process -or $updateState.Running -or !$pageSkills.Visible) {
        if ($Force) { $skillCatalogState.RefreshAfter = [DateTime]::MinValue }
        return
    }
    if (!$Force -and [DateTime]::UtcNow -lt $skillCatalogState.RefreshAfter) { return }
    $skillCatalogState.RefreshAfter = [DateTime]::UtcNow.AddSeconds(30)
    $days = [int]$skillDays.SelectedItem.Days
    $selectedProject = $projectPicker.Text.Trim()
    try {
        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = Get-PanelPowerShellPath
        $startInfo.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Action Skills -Days {1}' -f $setupScriptPath, $days
        if ($selectedProject) { $startInfo.Arguments += ' -ProjectDirectory ' + (Quote-TiitRuntimeArgument $selectedProject) }
        $startInfo.WorkingDirectory = $panelDirectory
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $startInfo.StandardOutputEncoding = $utf8
        $startInfo.StandardErrorEncoding = $utf8
        $process = [Diagnostics.Process]::Start($startInfo)
        $skillCatalogState.Process = $process
        $skillCatalogState.Output = $process.StandardOutput.ReadToEndAsync()
        $skillCatalogState.Errors = $process.StandardError.ReadToEndAsync()
        $skillCatalogState.StartedAt = [DateTime]::UtcNow
        $skillCatalogState.Days = $days
        $skillCatalogState.RequestedProject = $selectedProject
        $skillReload.Enabled = $false
        if (!$skillCatalogState.Loaded) { $skillCatalogMessage.Text = 'Читаю каталог профиля tiit…' }
    } catch {
        if ($skillCatalogState.Process) { $skillCatalogState.Process.Dispose(); $skillCatalogState.Process = $null }
        $skillCatalogMessage.Text = 'Не удалось открыть каталог навыков.'
    }
}

$skillCategory.Add_SelectedIndexChanged({ Show-TiitSkillList })
$skillMode.Add_SelectedIndexChanged({ Show-TiitSkillList })
$skillProjectFilter.Add_SelectedIndexChanged({ Show-TiitSkillList })
$skillList.Add_AfterSelect({ if (!$skillCatalogState.LoadingControls) { Show-TiitSkillDetails } })
$skillDays.Add_SelectedIndexChanged({ Start-TiitSkillCatalog -Force })
$projectPicker.Add_TextChanged({
    if ($projectPicker.Text.Trim() -ieq $skillCatalogState.CatalogProject) { return }
    $skillCatalogState.ProjectId = ''
    $skillCatalogState.SkillSnapshot = ''
    $skillCatalogState.RefreshAfter = [DateTime]::UtcNow.AddMilliseconds(350)
    if ($pageSkills.Visible -and $skillCatalogState.Loaded) { Show-TiitSkillList }
})
$skillCatalogWatch = New-Object System.Windows.Forms.Timer
$skillCatalogWatch.Interval = 250
$skillCatalogWatch.Add_Tick({
    $process = $skillCatalogState.Process
    if (!$process) { Start-TiitSkillCatalog; return }
    $timedOut = ([DateTime]::UtcNow - $skillCatalogState.StartedAt).TotalSeconds -ge 35
    if (!$timedOut -and (!$process.HasExited -or !$skillCatalogState.Output.IsCompleted -or !$skillCatalogState.Errors.IsCompleted)) { return }
    try {
        if ($timedOut) {
            if (!$process.HasExited) { $process.Kill() }
            throw 'Чтение каталога навыков заняло слишком много времени.'
        }
        if ($process.ExitCode -ne 0) {
            $errorText = $skillCatalogState.Errors.Result.Trim()
            $skillCatalogMessage.Text = if ($errorText) { ($errorText -split '\r?\n')[0] } else { 'Не удалось прочитать каталог навыков.' }
            return
        }
        if ($skillCatalogState.Days -ne $skillDays.SelectedItem.Days -or $skillCatalogState.RequestedProject -ine $projectPicker.Text.Trim()) { return }
        $catalog = ConvertFrom-Json -InputObject $skillCatalogState.Output.Result
        $snapshot = ConvertTo-Json -InputObject @($catalog.project_id, $catalog.project_names, @($catalog.skills)) -Depth 5 -Compress
        if ($snapshot -cne $skillCatalogState.SkillSnapshot) {
            $category = [string]$skillCategory.SelectedItem
            $skillCatalogState.LoadingControls = $true
            try {
                $skillCategory.Items.Clear()
                [void]$skillCategory.Items.Add('Все категории')
                $skillCatalogState.Skills = @($catalog.skills | Sort-Object title, id)
                $skillCatalogState.ProjectId = if ($catalog.project_id -cmatch '\A[a-f0-9]{12}\z') { [string]$catalog.project_id } else { '' }
                $skillCatalogState.ProjectNames = $catalog.project_names
                $skillCatalogState.CatalogProject = $skillCatalogState.RequestedProject
                foreach ($value in @($skillCatalogState.Skills.category | Where-Object { $_ } | Sort-Object -Unique)) {
                    [void]$skillCategory.Items.Add($value)
                }
                $skillCategory.SelectedIndex = [Math]::Max(0, $skillCategory.Items.IndexOf($category))
            } finally { $skillCatalogState.LoadingControls = $false }
            $skillCatalogState.SkillSnapshot = $snapshot
            Show-TiitSkillList
        }
        Show-TiitSkillUsage $catalog.usage
        $skillCatalogState.Loaded = $true
    } catch {
        $skillCatalogMessage.Text = 'Не удалось прочитать каталог навыков.'
    } finally {
        $process.Dispose()
        $skillCatalogState.Process = $null
        $skillCatalogState.Output = $null
        $skillCatalogState.Errors = $null
        $skillReload.Enabled = $true
        if ($skillCatalogState.Days -ne $skillDays.SelectedItem.Days) { Start-TiitSkillCatalog -Force }
    }
})
$skillCatalogWatch.Start()
$form.Add_FormClosed({
    $skillCatalogWatch.Stop()
    $skillCatalogWatch.Dispose()
    if ($skillCatalogState.Process) { $skillCatalogState.Process.Dispose() }
})
