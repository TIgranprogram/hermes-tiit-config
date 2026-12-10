$skillCatalogState = @{
    Process = $null
    Output = $null
    Errors = $null
    Days = 30
    Loaded = $false
    LoadingControls = $false
    Skills = @()
    SkillSnapshot = ''
    StartedAt = [DateTime]::MinValue
    RefreshAfter = [DateTime]::MinValue
}

$skillLayout = New-PanelGrid @(-100) @(40, 8, 118, 8, -100, 26)
$skillLayout.Dock = 'Top'
$skillLayout.Height = [Math]::Max(410, $pageSkills.ClientSize.Height)
$pageSkills.Controls.Add($skillLayout)
$pageSkills.Add_ClientSizeChanged({ $skillLayout.Height = [Math]::Max(410, $pageSkills.ClientSize.Height) })

$skillFilters = New-PanelGrid @(-100, 8, 102, 8, 118) @(-100)
$skillCategory = New-Object System.Windows.Forms.ComboBox
$skillCategory.Name = 'skillCategory'
$skillCategory.AccessibleName = 'Категория навыков'
$skillCategory.DropDownStyle = 'DropDownList'
$skillCategory.Dock = 'Fill'
$skillCategory.Margin = [System.Windows.Forms.Padding]::new(0, 7, 0, 3)
[void]$skillCategory.Items.Add('Все категории')
$skillCategory.SelectedIndex = 0
$skillFilters.Controls.Add($skillCategory, 0, 0)
$skillDays = New-Object System.Windows.Forms.ComboBox
$skillDays.Name = 'skillDays'
$skillDays.AccessibleName = 'Период учёта токенов и стоимости'
$skillDays.DropDownStyle = 'DropDownList'
$skillDays.Dock = 'Fill'
$skillDays.Margin = [System.Windows.Forms.Padding]::new(0, 7, 0, 3)
$skillDays.DisplayMember = 'Label'
foreach ($period in @(@(7, '7 дней'), @(30, '30 дней'), @(90, '90 дней'))) {
    [void]$skillDays.Items.Add([pscustomobject]@{ Days = $period[0]; Label = $period[1] })
}
$skillDays.SelectedIndex = 1
$skillFilters.Controls.Add($skillDays, 2, 0)
$skillReload = New-PanelButton 'Обновить' { Start-TiitSkillCatalog -Force }
$skillReload.Name = 'refreshSkillsButton'
$skillFilters.Controls.Add($skillReload, 4, 0)
$skillLayout.Controls.Add($skillFilters, 0, 0)

$skillUsageCard = New-PanelCard 'skillUsageCard' @(-50, 16, -50) @(26, 22, 22, -100)
$skillUsageTitle = New-PanelLabel 'Расходы профиля tiit' -Heading
$skillUsageCard.Controls.Add($skillUsageTitle, 0, 0)
$skillUsageCard.SetColumnSpan($skillUsageTitle, 3)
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
$skillLayout.Controls.Add($skillUsageCard, 0, 2)

$skillResults = New-PanelGrid @(-36, 8, -64) @(-100)
$skillListCard = New-PanelCard 'skillListCard' @(-100) @(29, -100)
$skillListCard.Controls.Add((New-PanelLabel 'Библиотека навыков' -Heading), 0, 0)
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
$skillDetail = New-PanelCard 'skillDetailCard' @(-100) @(29, 23, -100)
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
$skillResults.Controls.Add($skillDetail, 2, 0)
$skillLayout.Controls.Add($skillResults, 0, 4)
$skillCatalogMessage = New-PanelLabel 'Ожидание данных профиля…'
$skillCatalogMessage.Name = 'skillCatalogMessage'
$skillCatalogMessage.AutoEllipsis = $true
$skillLayout.Controls.Add($skillCatalogMessage, 0, 5)

function Show-TiitSkillDetails {
    $item = $skillList.SelectedNode.Tag
    if (!$item) {
        $skillTitle.Text = 'Выберите навык'
        $skillScope.Text = ''
        if ($skillSteps.Text) { $skillSteps.Clear() }
        return
    }

    $skillTitle.Text = [string]$item.title
    $scope = if ($item.scope -eq 'portable') { 'Переносимый' } else { 'Проектный' }
    $skillScope.Text = '{0} · {1}' -f $item.category, $scope
    $body = if ($item.steps) { ([string]$item.steps) -replace '(?m)^#{1,6}[ \t]+', '' } else { 'Шаги недоступны.' }
    $details = @([string]$item.description, $body) | Where-Object { $_ }
    $detailText = ($details -join "`r`n`r`n") -replace '\r?\n', [Environment]::NewLine
    if ($skillSteps.Text -ne $detailText) {
        $skillSteps.Text = $detailText
        $skillSteps.SelectionStart = 0
    }
}

function Show-TiitSkillList {
    if ($skillCatalogState.LoadingControls) { return }
    $selectedId = $skillList.SelectedNode.Tag.id
    $selectedCategory = if (!$selectedId -and $skillList.SelectedNode) { $skillList.SelectedNode.Text }
    $expandedBefore = @($skillList.Nodes | Where-Object { $_.IsExpanded } | ForEach-Object { $_.Text })
    $seenBefore = @($skillList.Nodes | ForEach-Object { $_.Text })
    $category = if ($skillCategory.SelectedIndex -gt 0) { [string]$skillCategory.SelectedItem } else { '' }
    $filtered = @($skillCatalogState.Skills | Where-Object { !$category -or $_.category -eq $category })
    $skillCatalogState.LoadingControls = $true
    $skillList.BeginUpdate()
    try {
        $skillList.Nodes.Clear()
        $nextSelection = $null
        $firstSkill = $null
        foreach ($group in @($filtered | Group-Object category | Sort-Object Name)) {
            $branch = $skillList.Nodes.Add($group.Name)
            $branch.ToolTipText = $group.Name
            if ($group.Name -eq $selectedCategory) { $nextSelection = $branch }
            foreach ($item in $group.Group) {
                $leaf = $branch.Nodes.Add([string]$item.title)
                $leaf.Tag = $item
                $leaf.ToolTipText = [string]$item.title
                if (!$firstSkill) { $firstSkill = $leaf }
                if ($item.id -eq $selectedId) { $nextSelection = $leaf }
            }
            if ($group.Name -in $expandedBefore -or $group.Name -notin $seenBefore) { $branch.Expand() }
        }
        $skillList.SelectedNode = if ($nextSelection) { $nextSelection } else { $firstSkill }
    } finally {
        $skillList.EndUpdate()
        $skillCatalogState.LoadingControls = $false
    }
    Show-TiitSkillDetails
    $skillCatalogMessage.Text = if (!$skillCatalogState.Skills.Count) { 'Личных навыков пока нет.' } else { 'Навыков в списке: {0}' -f $filtered.Count }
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
    if ($skillCatalogState.Process -or $updateState.Running -or !$pageSkills.Visible) { return }
    if (!$Force -and [DateTime]::UtcNow -lt $skillCatalogState.RefreshAfter) { return }
    $skillCatalogState.RefreshAfter = [DateTime]::UtcNow.AddSeconds(30)
    $days = [int]$skillDays.SelectedItem.Days
    try {
        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = Get-PanelPowerShellPath
        $startInfo.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Action Skills -Days {1}' -f $setupScriptPath, $days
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
        $skillReload.Enabled = $false
        if (!$skillCatalogState.Loaded) { $skillCatalogMessage.Text = 'Читаю каталог профиля tiit…' }
    } catch {
        if ($skillCatalogState.Process) { $skillCatalogState.Process.Dispose(); $skillCatalogState.Process = $null }
        $skillCatalogMessage.Text = 'Не удалось открыть каталог навыков.'
    }
}

$skillCategory.Add_SelectedIndexChanged({ Show-TiitSkillList })
$skillList.Add_AfterSelect({ if (!$skillCatalogState.LoadingControls) { Show-TiitSkillDetails } })
$skillDays.Add_SelectedIndexChanged({ Start-TiitSkillCatalog -Force })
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
        if ($skillCatalogState.Days -ne $skillDays.SelectedItem.Days) { return }
        $catalog = ConvertFrom-Json -InputObject $skillCatalogState.Output.Result
        $snapshot = ConvertTo-Json -InputObject @($catalog.skills) -Depth 4 -Compress
        if ($snapshot -cne $skillCatalogState.SkillSnapshot) {
            $category = [string]$skillCategory.SelectedItem
            $skillCatalogState.LoadingControls = $true
            try {
                $skillCategory.Items.Clear()
                [void]$skillCategory.Items.Add('Все категории')
                $skillCatalogState.Skills = @($catalog.skills | Sort-Object title, id)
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
$form.Add_FormClosing({
    $skillCatalogWatch.Stop()
    $skillCatalogWatch.Dispose()
    if ($skillCatalogState.Process) { $skillCatalogState.Process.Dispose() }
})
