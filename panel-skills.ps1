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
    History = $null
    Progress = $null
    Advice = $null
    AdviceChangedAt = [DateTime]::MinValue
    OpenProcess = $null
    OpenStartedAt = [DateTime]::MinValue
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

$skillFilters = New-PanelGrid @(145, 8, -47, 8, -53) @(-100)
$skillMode = New-Object System.Windows.Forms.ComboBox
$skillMode.Name = 'skillMode'
$skillMode.AccessibleName = 'Раздел опыта'
$skillMode.DropDownStyle = 'DropDownList'
$skillMode.Dock = 'Fill'
$skillMode.Margin = [System.Windows.Forms.Padding]::new(0, 7, 0, 3)
$skillMode.Items.AddRange(@('Навыки', 'Скрипты', 'История проекта'))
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

$skillActions = New-PanelGrid @(-26, 8, -25, 8, -26, 8, -23) @(40, 22)
$skillReload = New-PanelButton 'Читать с диска' { Start-TiitSkillCatalog -Force }
$skillReload.Name = 'refreshSkillsButton'
$skillActions.Controls.Add($skillReload, 0, 0)
$skillSyncButton = New-PanelButton 'Обмен с GitHub' { Start-ExperienceSync }
$skillSyncButton.Name = 'skillSyncButton'
$skillSyncButton.AccessibleDescription = 'Сохранённые инструкции и скрипты профиля tiit синхронизируются между компьютерами через приватный репозиторий GitHub.'
$panelHints.SetToolTip($skillSyncButton, $skillSyncButton.AccessibleDescription)
$skillActions.Controls.Add($skillSyncButton, 2, 0)
$skillAuditButton = New-PanelButton 'Проверить навыки' { Start-PanelAction 'AuditSkills' }
$skillAuditButton.Name = 'skillAuditButton'
$skillActions.Controls.Add($skillAuditButton, 4, 0)
$skillLibraryChat = New-PanelButton 'Чат о навыках' { Start-PanelAction 'LibraryChat' }
$skillLibraryChat.Name = 'skillLibraryChat'
$skillLibraryChat.AccessibleDescription = 'Обсудить библиотеку профиля tiit и по запросу изменить навыки. Чат расходует лимит текущей модели.'
$panelHints.SetToolTip($skillLibraryChat, $skillLibraryChat.AccessibleDescription)
$skillActions.Controls.Add($skillLibraryChat, 6, 0)
$auditHelp = 'Проверка использует текущую модель и расходует её лимит. Она открывает отдельный отчёт по личной библиотеке. Синхронизация запускается отдельно.'
$skillAuditButton.AccessibleDescription = $auditHelp
$panelHints.SetToolTip($skillAuditButton, $auditHelp)
$skillAuditNote = New-PanelLabel 'Проверка навыков и чат используют текущую модель и расходуют её лимит.'
$skillAuditNote.Name = 'skillAuditNote'
$skillActions.Controls.Add($skillAuditNote, 0, 1)
$skillActions.SetColumnSpan($skillAuditNote, 7)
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
$skillListHeading = New-PanelLabel 'Библиотека профиля' -Heading
$skillListHeading.Font = [Drawing.Font]::new('Segoe UI Semibold', 10)
$skillListHeading.AutoEllipsis = $true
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
$skillDetail = New-PanelCard 'skillDetailCard' @(-100) @(29, 23, 29, -100, 0)
$skillTitle = New-PanelLabel 'Выберите навык' -Heading
$skillTitle.Name = 'skillTitle'
$skillTitle.AutoEllipsis = $true
$skillDetail.Controls.Add($skillTitle, 0, 0)
$skillScope = New-PanelLabel ''
$skillScope.Name = 'skillScope'
$skillScope.AutoEllipsis = $true
$skillDetail.Controls.Add($skillScope, 0, 1)
$skillFileLinks = New-PanelGrid @(-47, 8, -53) @(-100)
$skillOpenFolder = New-PanelLink 'skillOpenFolder' 'Открыть папку'
$skillOpenFolder.Enabled = $false
$skillOpenFolder.Add_LinkClicked({ Open-TiitSelectedSkill 'OpenSkillFolder' })
$skillFileLinks.Controls.Add($skillOpenFolder, 0, 0)
$skillOpenFile = New-PanelLink 'skillOpenFile' 'Открыть SKILL.md'
$skillOpenFile.Enabled = $false
$skillOpenFile.Add_LinkClicked({ Open-TiitSelectedSkill 'OpenSkillFile' })
$skillFileLinks.Controls.Add($skillOpenFile, 2, 0)
$skillDetail.Controls.Add($skillFileLinks, 0, 2)
$skillSteps = New-Object System.Windows.Forms.TextBox
$skillSteps.Name = 'skillSteps'
$skillSteps.AccessibleName = 'Описание, назначение и результат навыка'
$skillSteps.Dock = 'Fill'
$skillSteps.BorderStyle = 'None'
$skillSteps.BackColor = [System.Drawing.Color]::White
$skillSteps.ReadOnly = $true
$skillSteps.Multiline = $true
$skillSteps.ScrollBars = 'Vertical'
$skillSteps.Margin = [System.Windows.Forms.Padding]::Empty
$skillDetail.Controls.Add($skillSteps, 0, 3)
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
$skillDetail.Controls.Add($skillCopyTask, 0, 4)
$skillResults.Controls.Add($skillDetail, 2, 0)
$skillLayout.Controls.Add($skillResults, 0, 6)
$studyHistoryCard = New-PanelCard 'studyHistoryCard' @(-44, 14, -56) @(42, 27, -100)
$studyHistoryActions = New-PanelGrid @(-100, 8, 96, 8, 130) @(-100)
$studyHistoryTitle = New-PanelLabel 'Изучение проекта' -Heading
$studyHistoryActions.Controls.Add($studyHistoryTitle, 0, 0)
$studyAdviceButton = New-PanelButton 'Советы' { Show-TiitStudyAdvice }
$studyAdviceButton.Name = 'studyAdviceButton'
$studyAdviceButton.Enabled = $false
$studyHistoryActions.Controls.Add($studyAdviceButton, 2, 0)
$studyAgainButton = New-PanelButton 'Изучить заново' {
    if (Confirm-PanelChat 'Изучить проект заново' 'Hermes повторно проверит все модули выбранного проекта. Это использует лимит текущей модели. Продолжить?') {
        Start-PanelAction 'StudyProject' @('-ForceStudy')
    }
}
$studyAgainButton.Name = 'studyAgainButton'
$studyAgainButton.Enabled = $false
$studyHistoryActions.Controls.Add($studyAgainButton, 4, 0)
$studyHistoryCard.Controls.Add($studyHistoryActions, 0, 0)
$studyHistoryCard.SetColumnSpan($studyHistoryActions, 3)
$studyModulesHeading = New-PanelLabel 'Модули'
$studyHistoryCard.Controls.Add($studyModulesHeading, 0, 1)
$studySessionsHeading = New-PanelLabel 'Последние сеансы Hermes'
$studyHistoryCard.Controls.Add($studySessionsHeading, 2, 1)

function New-TiitHistoryText([string]$Name, [string]$AccessibleName) {
    $text = New-Object Windows.Forms.TextBox
    $text.Name = $Name
    $text.AccessibleName = $AccessibleName
    $text.Dock = 'Fill'
    $text.Margin = [Windows.Forms.Padding]::Empty
    $text.BackColor = [Drawing.Color]::White
    $text.ReadOnly = $true
    $text.Multiline = $true
    $text.ScrollBars = 'Vertical'
    return $text
}
$studyModuleText = New-TiitHistoryText 'studyModuleText' 'Прогресс модулей выбранного проекта'
$studyHistoryCard.Controls.Add($studyModuleText, 0, 2)
$studySessionText = New-TiitHistoryText 'studySessionText' 'Действия из локальных сеансов выбранного проекта'
$studyHistoryCard.Controls.Add($studySessionText, 2, 2)
$studyHistoryCard.Visible = $false
$skillLayout.Controls.Add($studyHistoryCard, 0, 6)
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
    $skillOpenFolder.Enabled = [bool]$item.id -and !$skillCatalogState.OpenProcess
    $skillOpenFile.Enabled = $skillOpenFolder.Enabled
    if (!$item) {
        $skillTitle.Text = if ($scriptMode) { 'Выберите скрипт' } else { 'Выберите навык' }
        $skillScope.Text = ''
        $skillSteps.Text = if ($selection -and !$selection.Nodes.Count) { $selection.ToolTipText } else { '' }
        return
    }

    $title = if ($item.card.title) { $item.card.title } else { $item.title }
    $skillTitle.Text = [string]$title
    $scope = switch (Get-TiitSkillGroup $item) {
        'portable' { 'Переносимый' }
        'project' { if ($item.project_id -ceq $skillCatalogState.ProjectId) { 'Выбранный проект' } else { 'Связан с проектом' } }
        'other' { 'Без привязки к проекту' }
    }
    $categoryLabel = if ($item.display_category) { $item.display_category } else { $item.category }
    $skillScope.Text = '{0} · {1}' -f $categoryLabel, $scope
    $card = $item.card
    $details = @()
    if ($scriptMode) { $details += "Скрипт: $($tag.path)" }
    foreach ($field in @(@('when', 'Когда пригодится'), @('action', 'Что делает'), @('result', 'Результат'))) {
        if ($card.($field[0])) { $details += $field[1] + "`r`n" + $card.($field[0]) }
    }
    if (!$card.when -and !$card.action -and !$card.result) {
        $details += 'Русское описание пока не подготовлено. Полная инструкция доступна в SKILL.md.'
    }
    if ($card.idea) { $details += "Идея для улучшения · предложение`r`n$($card.idea)" }
    if ($null -ne $item.instruction_chars) {
        $details += 'SKILL.md · {0} симв. · скриптов: {1}' -f $item.instruction_chars, @($item.scripts | Where-Object { $_ }).Count
    }
    $detailText = ($details -join "`r`n`r`n")
    if ($skillSteps.Text -ne $detailText) {
        $skillSteps.Text = $detailText
        $skillSteps.SelectionStart = 0
    }
}

function Open-TiitSelectedSkill([string]$Action) {
    if ($skillCatalogState.OpenProcess) { return }
    $tag = $skillList.SelectedNode.Tag
    $item = if ($skillMode.SelectedIndex -eq 1) { $tag.skill } else { $tag }
    if (!$item.id) { return }
    try {
        $skillCatalogState.OpenProcess = Start-PanelSkillOpen $Action $item.id
        $skillCatalogState.OpenStartedAt = [DateTime]::UtcNow
        $skillOpenFolder.Enabled = $false
        $skillOpenFile.Enabled = $false
    } catch {
        $skillCatalogMessage.Text = 'Не удалось открыть навык. Перечитайте каталог с диска.'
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
    $skillListHeading.Text = if ($scriptMode) { 'Скрипты' } else { 'Библиотека профиля' }
    $skillList.AccessibleName = if ($scriptMode) { 'Скрипты выбранной категории' } else { 'Навыки выбранной категории' }
    $skillCopyTask.Visible = $scriptMode
    $skillDetail.RowStyles[4].Height = if ($scriptMode) { 36 } else { 0 }
    $category = if ($skillCategory.SelectedIndex -gt 0) { [string]$skillCategory.SelectedItem } else { '' }
    $selectedOnly = $skillProjectFilter.SelectedIndex -eq 1
    $filtered = @($skillCatalogState.Skills | Where-Object {
        (!$category -or $_.display_category -eq $category -or (!$_.display_category -and $_.category -eq $category)) -and (!$scriptMode -or $_.scripts) -and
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
                foreach ($group in @($container.Skills | Group-Object {
                    if ($_.display_category) { $_.display_category } else { $_.category }
                } | Sort-Object Name)) {
                    $node = $parent.Nodes.Add($group.Name, $group.Name)
                    if ($node.FullPath -eq $selectedPath) { $nextSelection = $node }
                    foreach ($item in $group.Group) {
                        $title = if ($item.card.title) { $item.card.title } else { $item.title }
                        $entries = if ($scriptMode) { $item.scripts } else { @([string]$title) }
                        foreach ($entry in $entries) {
                            $entryName = if ($scriptMode) { '{0}:{1}' -f $item.id, $entry } else { [string]$item.id }
                            $leaf = $node.Nodes.Add($entryName, $entry)
                            $leaf.Tag = if ($scriptMode) { [pscustomobject]@{ skill = $item; path = $entry } } else { $item }
                            $leaf.ToolTipText = if ($scriptMode) { '{0} · {1}' -f $title, $entry } else { [string]$title }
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

function Get-TiitLocalDate($Value) {
    try { return '{0:g}' -f ([DateTimeOffset]$Value).ToLocalTime() }
    catch { return 'Время неизвестно' }
}

function Update-TiitStudyActions {
    $selected = [bool]$skillCatalogState.ProjectId
    $studyAdviceButton.Enabled = $selected
    $studyAgainButton.Enabled = $selected -and $studyButton.Enabled -and !$accountState.Flow
}

function Set-TiitHistoryText($Control, [string]$Text) {
    if ($Control.Text -ceq $Text) { return }
    $Control.Text = $Text
    $Control.SelectionStart = 0
    $Control.ScrollToCaret()
}

function Get-TiitSessionGuidance($Session) {
    if ($Session.failed_checks) {
        return 'Были сбои. Разберите ошибки и повторите затронутые проверки.'
    }
    if ($Session.unconfirmed_checks) {
        return 'Не все результаты подтверждены. Повторите проверку и убедитесь, что тесты запустились.'
    }
    if ($Session.files_changed -and !$Session.checks_since_edit) {
        return 'После правок нет подтверждённых проверок. Проверьте изменённые файлы.'
    }
    if (!$Session.checks) {
        return 'Проверки не зафиксированы. Перед выводами проверьте рабочий сценарий.'
    }
    $current = if ($Session.files_changed) { $Session.checks_since_edit } else { $Session.checks.kind }
    if ($current -contains 'test') {
        return 'Есть успешный запуск тестов. Уточните, покрывают ли они вашу задачу.'
    }
    if ($current -contains 'verification') {
        return 'Проверочная команда выполнена. Для проверки поведения запустите тесты.'
    }
    if ($Session.files_changed) { return 'После правок проверен только синтаксис. Запустите тесты.' }
    return 'Проверен только синтаксис. Проверьте поведение в работе или тестами.'
}

function Show-TiitStudyHistory {
    Update-TiitStudyActions
    $projectId = $skillCatalogState.ProjectId
    if (!$projectId) {
        $selection = $projectPicker.Text.Trim()
        $message = if (!$selection) { 'Выберите папку проекта на странице «Работа».' }
            elseif ($selection -ieq $skillCatalogState.CatalogProject) { 'Выбранная папка проекта недоступна.' }
            else { 'Читаю данные выбранного проекта…' }
        Set-TiitHistoryText $studyModuleText $message
        Set-TiitHistoryText $studySessionText $message
        return
    }
    $progress = $skillCatalogState.Progress
    $history = $skillCatalogState.History
    $moduleText = if ($progress.status -ceq 'available') {
        $states = @{confirmed='Подтверждён'; reviewed='Изучено по коду'; pending='В очереди'
            blocked='Заблокирован'; incomplete='Не завершён'}
        $confirmed = @($progress.modules | Where-Object status -CEQ 'confirmed').Count
        $summary = 'Подтверждено {0} из {1}' -f $confirmed, @($progress.modules).Count
        if ($progress.source -ceq 'fallback') { $summary += '. План по доступным файлам.' }
        $reviewed = @($progress.modules | Where-Object status -CEQ 'reviewed').Count
        if ($reviewed) { $summary += "`r`nИзучено по коду — $reviewed. Рабочие проверки ещё предстоит провести." }
        $lines = foreach ($module in @($progress.modules | Where-Object { $_ })) {
            '{0} — {1}' -f $module.title, $states[[string]$module.status]
        }
        (@($summary, '') + $lines) -join "`r`n"
    } else { 'Прогресс по модулям пока недоступен.' }
    Set-TiitHistoryText $studyModuleText $moduleText
    $sessionText = switch -CaseSensitive ($history.status) {
        'available' {
            $checks = @{'javascript-syntax'='Синтаксис JavaScript'; 'python-syntax'='Синтаксис Python'
                test='Запуски тестов'; verification='Проверочная команда'; chain='Цепочка команд'}
            $latest = $true
            $rows = foreach ($session in @($history.sessions)) {
                $lines = @((Get-TiitLocalDate $session.started_utc))
                if ($latest) {
                    $lines += Get-TiitSessionGuidance $session
                    $latest = $false
                }
                foreach ($group in 'failed_checks','unconfirmed_checks','checks') {
                    $outcome = switch ($group) {
                        'failed_checks' { 'Сбой' }
                        'unconfirmed_checks' { 'Без подтверждения' }
                        'checks' { 'Успешно' }
                    }
                    foreach ($check in @($session.$group | Where-Object { $_ -and $checks.ContainsKey([string]$_.kind) })) {
                        $lines += '{0} · {1} — {2}' -f $outcome, $checks[$check.kind], [int]$check.count
                    }
                }
                if ($session.files_changed) { $lines += 'Изменено файлов — {0}' -f [int]$session.files_changed }
                if ($session.file_reads) { $lines += 'Чтений файлов — {0}' -f [int]$session.file_reads }
                foreach ($item in @($session.skill_reads | Where-Object { $_ -and !$_.after_write })) {
                    $noun = if ($item.supporting_file) { 'Прочитан файл навыка' } else { 'Прочитан навык' }
                    $name = if ($item.title) { $item.title } else { 'название недоступно' }
                    $lines += '{0} — {1}' -f $noun, $name
                }
                foreach ($item in @($session.writes | Where-Object { $_ })) {
                    $verb = if ($item.action -ceq 'created') { 'Создан навык' } else { 'Обновлён навык' }
                    $name = if ($item.title) { $item.title } else { 'название недоступно' }
                    $lines += '{0} — {1}' -f $verb, $name
                }
                foreach ($item in @($session.skill_reads | Where-Object { $_.after_write })) {
                    $noun = if ($item.supporting_file) { 'Файл навыка прочитан после записи' } else { 'Навык прочитан после записи' }
                    $name = if ($item.title) { $item.title } else { 'название недоступно' }
                    $lines += '{0} — {1}' -f $noun, $name
                }
                if ($session.git_status_reads) { $lines += 'Прочитано состояние Git — {0}' -f [int]$session.git_status_reads }
                $lines -join "`r`n"
            }
            $rows -join "`r`n`r`n"
        }
        'empty' { 'В последних локальных сеансах нет подтверждённых действий для проекта.' }
        default { 'Локальная история Hermes недоступна.' }
    }
    Set-TiitHistoryText $studySessionText $sessionText
}

function Show-TiitSkillMode {
    $historyMode = $skillMode.SelectedIndex -eq 2
    $skillResults.Visible = !$historyMode
    $studyHistoryCard.Visible = $historyMode
    $skillCategory.Visible = !$historyMode
    $skillProjectFilter.Visible = !$historyMode
    $skillSyncButton.Visible = !$historyMode
    $skillAuditButton.Visible = !$historyMode
    $skillLibraryChat.Visible = !$historyMode
    $skillAuditNote.Visible = !$historyMode
    $skillLayout.RowStyles[2].Height = if ($historyMode) { 40 } else { 62 }
    $skillMemoryCard.Visible = !$historyMode
    $skillLayout.RowStyles[4].Height = if ($historyMode) { 0 } else { 60 }
    $skillLayout.RowStyles[5].Height = if ($historyMode) { 0 } else { 8 }
    $pageSkills.AutoScrollPosition = [Drawing.Point]::Empty
    if ($historyMode) { Show-TiitStudyHistory } else { Show-TiitSkillList }
}

function Show-TiitStudyAdvice {
    if (!$skillCatalogState.ProjectId) { return }
    $projectPath = $skillCatalogState.CatalogProject
    $engine = Get-PanelPowerShellPath
    $catalogState = $skillCatalogState
    $localDate = ${function:Get-TiitLocalDate}
    $confirm = ${function:Confirm-PanelChat}
    $setupPath = $setupScriptPath
    $checkout = $panelDirectory
    $outputEncoding = $utf8
    $projectArgument = ConvertTo-PanelCommandLine @('-ProjectDirectory', $projectPath)
    $dialog = New-Object Windows.Forms.Form
    $dialog.Name = 'studyAdviceDialog'
    $dialog.Text = 'Советы по итогам изучения'
    $dialog.StartPosition = 'CenterParent'
    $dialog.ShowInTaskbar = $false
    $dialog.ClientSize = [Drawing.Size]::new(710, 415)
    $dialog.MinimumSize = [Drawing.Size]::new(640, 380)
    $dialog.Font = $form.Font
    $grid = New-PanelGrid @(-36, 10, -64) @(46, -100, 28, 42)
    $grid.Padding = [Windows.Forms.Padding]::new(12)
    $dialog.Controls.Add($grid)
    $note = New-PanelLabel 'Советы выбранного проекта хранятся на этом ПК. Навыки и чаты хранятся отдельно и по-прежнему доступны после удаления совета.'
    $grid.Controls.Add($note, 0, 0)
    $grid.SetColumnSpan($note, 3)
    $list = New-Object Windows.Forms.ListBox
    $list.Name = 'studyAdviceList'
    $list.AccessibleName = 'Советы по дате и цели'
    $list.Dock = 'Fill'
    $list.DisplayMember = 'Label'
    $list.DrawMode = 'OwnerDrawFixed'
    $list.ItemHeight = 24
    $list.IntegralHeight = $false
    $list.Add_DrawItem({
        param($sender, $eventArgs)
        $eventArgs.DrawBackground()
        if ($eventArgs.Index -lt 0) { return }
        $rect = [Drawing.Rectangle]::Inflate($eventArgs.Bounds, -5, 0)
        $flags = [Windows.Forms.TextFormatFlags]'SingleLine, VerticalCenter, EndEllipsis, NoPrefix'
        [Windows.Forms.TextRenderer]::DrawText($eventArgs.Graphics, $sender.Items[$eventArgs.Index].Label,
            $eventArgs.Font, $rect, $eventArgs.ForeColor, $flags)
        $eventArgs.DrawFocusRectangle()
    })
    $grid.Controls.Add($list, 0, 1)
    $body = New-Object Windows.Forms.FlowLayoutPanel
    $body.Name = 'studyAdviceBody'
    $body.AccessibleName = 'Содержание выбранного совета'
    $body.Dock = 'Fill'
    $body.BackColor = [Drawing.Color]::White
    $body.BorderStyle = 'FixedSingle'
    $body.AutoScroll = $true
    $body.FlowDirection = 'TopDown'
    $body.WrapContents = $false
    $body.Padding = [Windows.Forms.Padding]::new(12, 10, 10, 10)
    $body.TabStop = $true
    $grid.Controls.Add($body, 2, 1)
    $fields = [ordered]@{goal='Цель'; value='Ценность'; alternative='Более простой вариант и компромисс'; next='Ближайшая проверка'}
    $headingFont = [Drawing.Font]::new('Segoe UI', 10, [Drawing.FontStyle]::Bold)
    $headings = @{}
    $values = @{}
    foreach ($key in $fields.Keys) {
        $heading = New-Object Windows.Forms.Label
        $heading.Name = 'studyAdviceHeading' + $key
        $heading.Text = $fields[$key]
        $heading.AutoSize = $true
        $heading.Font = $headingFont
        $heading.ForeColor = [Drawing.Color]::FromArgb(38, 65, 111)
        $heading.Visible = $false
        $heading.Margin = [Windows.Forms.Padding]::new(0, 0, 0, 3)
        $body.Controls.Add($heading)
        $headings[$key] = $heading
        $value = New-Object Windows.Forms.Label
        $value.Name = 'studyAdviceValue' + $key
        $value.AutoSize = $true
        $value.ForeColor = [Drawing.Color]::FromArgb(30, 41, 59)
        $value.Visible = $false
        $value.Margin = [Windows.Forms.Padding]::new(0, 0, 0, 12)
        $body.Controls.Add($value)
        $values[$key] = $value
    }
    $body.Add_ClientSizeChanged({
        $width = [Math]::Max(1, $body.ClientSize.Width - $body.Padding.Horizontal - [Windows.Forms.SystemInformation]::VerticalScrollBarWidth)
        foreach ($label in $body.Controls) { $label.MaximumSize = [Drawing.Size]::new($width, 0) }
    }.GetNewClosure())
    $status = New-PanelLabel ''
    $status.Name = 'studyAdviceStatus'
    $grid.Controls.Add($status, 0, 2)
    $grid.SetColumnSpan($status, 3)
    $actions = New-PanelGrid @(112, 8, 124, 8, 117, -100, 99) @(-100)
    $refresh = New-PanelButton 'Обновить' {}
    $refresh.Name = 'studyAdviceRefresh'
    $actions.Controls.Add($refresh, 0, 0)
    $remove = New-PanelButton 'Удалить совет' {}
    $remove.Name = 'studyAdviceRemove'
    $actions.Controls.Add($remove, 2, 0)
    $removeAll = New-PanelButton 'Удалить все' {}
    $removeAll.Name = 'studyAdviceRemoveAll'
    $actions.Controls.Add($removeAll, 4, 0)
    $close = New-PanelButton 'Закрыть' {}
    $close.DialogResult = 'Cancel'
    $actions.Controls.Add($close, 6, 0)
    $dialog.CancelButton = $close
    $grid.Controls.Add($actions, 0, 3)
    $grid.SetColumnSpan($actions, 3)

    $state = @{Process=$null; Output=$null; Errors=$null; Since=[DateTime]::MinValue; DeleteId=''}
    $render = {
        param($Data)
        $previous = $list.SelectedItem.Card.id
        $list.BeginUpdate()
        try {
            $list.Items.Clear()
            foreach ($card in @($Data.cards | Where-Object { $_.id -cmatch '\A[a-f0-9]{32}\z' })) {
                $date = & $localDate $card.created
                $heading = ([string]$card.goal -split '\r?\n', 2)[0]
                [void]$list.Items.Add([pscustomobject]@{ Label = "$date · $heading"; Card = $card })
                if ($card.id -ceq $previous) { $list.SelectedIndex = $list.Items.Count - 1 }
            }
            if ($list.SelectedIndex -lt 0 -and $list.Items.Count) { $list.SelectedIndex = 0 }
        } finally { $list.EndUpdate() }
        $removeAll.Enabled = $list.Items.Count -gt 0 -and !$state.Process
        $status.Text = if ($Data.ok -ne $true) { 'Не удалось прочитать советы. Попробуйте обновить список.' }
            elseif (!$list.Items.Count) { 'У выбранного проекта пока нет советов.' }
            else { 'Советов в этом проекте — {0}' -f $list.Items.Count }
    }.GetNewClosure()
    $list.Add_SelectedIndexChanged({
        $card = $list.SelectedItem.Card
        $remove.Enabled = [bool]$card -and !$state.Process
        foreach ($key in $fields.Keys) {
            $headings[$key].Visible = [bool]$card
            $values[$key].Visible = [bool]$card
            $values[$key].Text = [string]$card.$key
        }
        $body.AutoScrollPosition = [Drawing.Point]::Empty
    }.GetNewClosure())
    $begin = {
        param([string]$DeleteId)
        if ($state.Process) { return }
        $command = if ($DeleteId) { '-Action DeleteStudyAdvice -AdviceId ' + $DeleteId }
            else { '-Action Skills -Days 30' }
        $info = New-Object Diagnostics.ProcessStartInfo
        $info.FileName = $engine
        $info.Arguments = ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" {1} {2}' -f $setupPath, $command, $projectArgument)
        $info.WorkingDirectory = $checkout
        $info.UseShellExecute = $false
        $info.CreateNoWindow = $true
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardError = $true
        $info.StandardOutputEncoding = $outputEncoding
        $info.StandardErrorEncoding = $outputEncoding
        try {
            $state.Process = [Diagnostics.Process]::Start($info)
            $state.Output = $state.Process.StandardOutput.ReadToEndAsync()
            $state.Errors = $state.Process.StandardError.ReadToEndAsync()
            $state.Since = [DateTime]::UtcNow
            $state.DeleteId = $DeleteId
            $refresh.Enabled = $false
            $remove.Enabled = $false
            $removeAll.Enabled = $false
            $status.Text = if ($DeleteId) { 'Удаляю советы…' } else { 'Читаю локальные советы…' }
        } catch { $status.Text = 'Не удалось запустить работу с советами.' }
    }.GetNewClosure()
    $watch = New-Object Windows.Forms.Timer
    $watch.Interval = 200
    $watch.Add_Tick({
        $process = $state.Process
        if (!$process) { return }
        $timeout = ([DateTime]::UtcNow - $state.Since).TotalSeconds -ge 35
        if (!$timeout -and (!$process.HasExited -or !$state.Output.IsCompleted -or !$state.Errors.IsCompleted)) { return }
        $deleteId = $state.DeleteId
        $data = $null
        try {
            if ($timeout) {
                if (!$process.HasExited) { $process.Kill() }
                throw 'Timeout'
            }
            if ($process.ExitCode -eq 0) {
                $payload = ConvertFrom-Json -InputObject $state.Output.Result
                $data = if ($deleteId) { $payload } else { $payload.advice }
            }
        } catch { $data = $null }
        finally {
            $process.Dispose()
            $state.Process = $null
            $refresh.Enabled = $true
        }
        if ($data.ok -eq $true) {
            $catalogState.Advice = $data
            $catalogState.AdviceChangedAt = [DateTime]::UtcNow
            & $render $data
        } else {
            $status.Text = if ($deleteId) { 'Не удалось удалить советы. Обновите список и повторите.' }
                else { 'Не удалось обновить советы.' }
        }
        $remove.Enabled = [bool]$list.SelectedItem
        $removeAll.Enabled = $list.Items.Count -gt 0
    }.GetNewClosure())
    $refresh.Add_Click({ & $begin '' }.GetNewClosure())
    $remove.Add_Click({
        $id = $list.SelectedItem.Card.id
        if ($id -cmatch '\A[a-f0-9]{32}\z' -and
            (& $confirm 'Удалить совет' 'Удалить выбранный совет из локальной ленты проекта?')) {
            & $begin $id
        }
    }.GetNewClosure())
    $removeAll.Add_Click({
        if (& $confirm 'Удалить все советы' 'Удалить все советы выбранного проекта с этого ПК?') {
            & $begin 'all'
        }
    }.GetNewClosure())
    $dialog.Add_FormClosing({
        param($sender, $eventArgs)
        if ($state.Process -and $state.DeleteId) {
            $sender.DialogResult = 'None'
            $eventArgs.Cancel = $true
        }
    }.GetNewClosure())
    try {
        & $render $skillCatalogState.Advice
        $watch.Start()
        [void]$dialog.ShowDialog($form)
    } finally {
        $watch.Stop()
        $watch.Dispose()
        if ($state.Process) { $state.Process.Dispose() }
        $dialog.Dispose()
        $headingFont.Dispose()
        $skillCatalogState.RefreshAfter = [DateTime]::MinValue
    }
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
$skillMode.Add_SelectedIndexChanged({ Show-TiitSkillMode })
$skillProjectFilter.Add_SelectedIndexChanged({ Show-TiitSkillList })
$skillList.Add_AfterSelect({ if (!$skillCatalogState.LoadingControls) { Show-TiitSkillDetails } })
$skillDays.Add_SelectedIndexChanged({ Start-TiitSkillCatalog -Force })
$projectPicker.Add_TextChanged({
    if ($projectPicker.Text.Trim() -ieq $skillCatalogState.CatalogProject) { return }
    $skillCatalogState.ProjectId = ''
    $skillCatalogState.History = $null
    $skillCatalogState.Progress = $null
    $skillCatalogState.Advice = $null
    $skillCatalogState.SkillSnapshot = ''
    $skillCatalogState.RefreshAfter = [DateTime]::UtcNow.AddMilliseconds(350)
    if ($pageSkills.Visible -and $skillCatalogState.Loaded) {
        if ($skillMode.SelectedIndex -eq 2) { Show-TiitStudyHistory } else { Show-TiitSkillList }
    }
})
$skillCatalogWatch = New-Object System.Windows.Forms.Timer
$skillCatalogWatch.Interval = 250
$skillCatalogWatch.Add_Tick({
    $openProcess = $skillCatalogState.OpenProcess
    if ($openProcess) {
        $openTimedOut = ([DateTime]::UtcNow - $skillCatalogState.OpenStartedAt).TotalSeconds -ge 15
        if ($openTimedOut -or $openProcess.HasExited) {
            try {
                if ($openTimedOut -and !$openProcess.HasExited) { $openProcess.Kill() }
                if ($openTimedOut -or $openProcess.ExitCode -ne 0) {
                    $skillCatalogMessage.Text = 'Не удалось открыть навык. Перечитайте каталог с диска.'
                }
            } catch {
                $skillCatalogMessage.Text = 'Не удалось открыть навык. Перечитайте каталог с диска.'
            } finally {
                $openProcess.Dispose()
                $skillCatalogState.OpenProcess = $null
                Show-TiitSkillDetails
            }
        }
    }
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
        $skillCatalogState.History = $catalog.history
        $skillCatalogState.Progress = $catalog.study_progress
        if ($skillCatalogState.StartedAt -ge $skillCatalogState.AdviceChangedAt) {
            $skillCatalogState.Advice = $catalog.advice
        }
        $snapshot = ConvertTo-Json -InputObject @($catalog.project_id, $catalog.project_names, @($catalog.skills)) -Depth 5 -Compress
        if ($snapshot -cne $skillCatalogState.SkillSnapshot) {
            $category = [string]$skillCategory.SelectedItem
            $skillCatalogState.LoadingControls = $true
            try {
                $skillCategory.Items.Clear()
                [void]$skillCategory.Items.Add('Все категории')
                $skillCatalogState.Skills = @($catalog.skills | Sort-Object { if ($_.card.title) { $_.card.title } else { $_.title } }, id)
                $skillCatalogState.ProjectId = if ($catalog.project_id -cmatch '\A[a-f0-9]{12}\z') { [string]$catalog.project_id } else { '' }
                $skillCatalogState.ProjectNames = $catalog.project_names
                $skillCatalogState.CatalogProject = $skillCatalogState.RequestedProject
                $categories = foreach ($item in $skillCatalogState.Skills) {
                    if ($item.display_category) { $item.display_category } else { $item.category }
                }
                foreach ($value in @($categories | Where-Object { $_ } | Sort-Object -Unique)) {
                    [void]$skillCategory.Items.Add($value)
                }
                $skillCategory.SelectedIndex = [Math]::Max(0, $skillCategory.Items.IndexOf($category))
            } finally { $skillCatalogState.LoadingControls = $false }
            $skillCatalogState.SkillSnapshot = $snapshot
            Show-TiitSkillList
        }
        Show-TiitStudyHistory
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
    if ($skillCatalogState.OpenProcess) { $skillCatalogState.OpenProcess.Dispose() }
})
