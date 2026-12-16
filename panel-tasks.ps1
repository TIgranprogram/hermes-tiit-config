# Личные сценарии. Навык и промпт передаются только по нажатию «Запустить».
function Edit-TiitTask([object]$Record) {
    $dialog = New-Object Windows.Forms.Form
    $dialog.Text = if ($Record) { 'Изменить задачу' } else { 'Добавить задачу' }
    $dialog.Font = $form.Font
    $dialog.StartPosition = 'CenterParent'
    $dialog.MinimumSize = [Drawing.Size]::new(560,500)
    $dialog.Size = [Drawing.Size]::new(710,600)
    $dialog.ShowInTaskbar = $false
    $layout = New-PanelGrid @(-100,124,124) @(28,36,28,40,28,36,30,-100,46,44)
    $layout.Padding = [Windows.Forms.Padding]::new(16)
    $dialog.Controls.Add($layout)
    $fields = @{}
    $names = [ordered]@{name='Название'; folder='Рабочая папка'; skill='Имя навыка из «Опыта» (необязательно)'; prompt='Промпт для нового чата'}
    $row = 0
    foreach ($key in $names.Keys) {
        $label = New-PanelLabel $names[$key]
        $layout.Controls.Add($label,0,$row)
        $layout.SetColumnSpan($label,3)
        $field = New-Object Windows.Forms.TextBox
        $field.Name = 'taskField_' + $key
        $field.AccessibleName = $names[$key]
        $field.Dock = 'Fill'
        if ($key -eq 'prompt') {
            $field.Multiline = $true
            $field.AcceptsReturn = $true
            $field.ScrollBars = 'Vertical'
        }
        if ($Record) { $field.Text = [string]$Record.$key }
        $layout.Controls.Add($field,0,($row+1))
        $span = if ($key -eq 'folder') { 2 } else { 3 }
        $layout.SetColumnSpan($field,$span)
        $fields[$key] = $field
        $row += 2
    }
    $browse = New-PanelButton 'Обзор…' {
        $chooser = New-Object Windows.Forms.FolderBrowserDialog
        try {
            $chooser.SelectedPath = $fields.folder.Text
            if ($chooser.ShowDialog($dialog) -eq 'OK') { $fields.folder.Text = $chooser.SelectedPath }
        } finally { $chooser.Dispose() }
    }
    $layout.Controls.Add($browse,2,3)
    $notice = New-PanelLabel 'Сохраняется на этом компьютере. Не вставляйте пароли и ключи.'
    $layout.Controls.Add($notice,0,8)
    $layout.SetColumnSpan($notice,3)
    $submit = New-PanelButton 'Сохранить' {
        try {
            $current = @(Get-TiitTasks)
            $id = [guid]::NewGuid().ToString('N')
            if ($Record) {
                $id = $Record.id
                $original = $current | Where-Object { $_.id -eq $id }
                if (!$original -or ($names.Keys | Where-Object { $original.$_ -cne $Record.$_ })) {
                    throw 'Запись изменилась в другом окне. Отмените правку и обновите список.'
                }
            }
            $item = [pscustomobject]@{ id=$id; name=$fields.name.Text.Trim(); folder=$fields.folder.Text.Trim()
                skill=$fields.skill.Text.Trim(); prompt=$fields.prompt.Text.Trim() }
            $items = @(foreach ($old in $current) { if ($old.id -eq $id) { $item } else { $old } })
            if (!$Record) { $items += $item }
            Save-TiitTasks -Tasks $items
            $dialog.DialogResult = 'OK'
        } catch {
            $notice.ForeColor = [Drawing.Color]::Firebrick
            $notice.Text = $_.Exception.Message
        }
    } -Primary
    $cancel = New-PanelButton 'Отмена' { $dialog.DialogResult = 'Cancel' }
    $layout.Controls.Add($cancel,1,9)
    $layout.Controls.Add($submit,2,9)
    $dialog.CancelButton = $cancel
    try { if ($dialog.ShowDialog($form) -eq 'OK') { Update-TiitTaskPage } }
    finally { $dialog.Dispose() }
}

function Update-TiitTaskStatus {
    foreach ($entry in $taskView.Rows) {
        $busy = Test-TiitTaskRunning -Task $entry.Record
        $entry.Start.Enabled = !$busy
        $entry.Start.Text = if ($busy) { 'Чат открыт' } else { 'Запустить' }
    }
}

function Update-TiitTaskPage {
    try {
        $items = @(Get-TiitTasks)
        $taskNotice.Text = if ($items.Count) { 'Каждый запуск открывает отдельный чат TIIT в папке задачи.' }
            else { 'Добавьте задачу и сохраните промпт для повторного запуска.' }
        $taskView.Rows = @()
        while ($taskList.Controls.Count) { $taskList.Controls[0].Dispose() }
        foreach ($record in $items) {
            $block = New-PanelCard ('task_' + $record.id) @(-100,12,138) @(37,35,34)
            $block.Dock = 'Top'
            $block.Height = 126
            $title = New-PanelLabel $record.name -Heading
            $path = New-PanelLabel $record.folder
            $summary = if ($record.skill) { 'Навык · ' + $record.skill } else { $record.prompt -replace '\s+', ' ' }
            $detail = New-PanelLabel $summary
            foreach ($label in @($title,$path,$detail)) { $label.AutoEllipsis = $true; $label.UseMnemonic = $false }
            $block.Controls.Add($title,0,0)
            $block.Controls.Add($path,0,1)
            $block.Controls.Add($detail,0,2)
            $start = New-PanelButton 'Запустить' {} -Primary
            $start.Tag = $record
            $start.Add_Click({
                param($sender)
                try {
                    $exe = Get-Command hermes.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
                    if (!$exe) { throw 'Hermes CLI не найден. Откройте настройки и подготовьте профиль TIIT.' }
                    $sender.Enabled = $false
                    [void](Start-TiitTask -Task $sender.Tag -HermesPath $exe.Source)
                    $taskNotice.Text = 'Открыт чат · ' + $sender.Tag.name
                    Update-TiitTaskStatus
                } catch { $sender.Enabled = $true; $taskNotice.Text = $_.Exception.Message }
            })
            $edit = New-PanelButton 'Изменить' {}
            $edit.Tag = $record
            $edit.Add_Click({ param($sender) Edit-TiitTask $sender.Tag })
            $block.Controls.Add($start,2,0)
            $block.Controls.Add($edit,2,1)
            $taskView.Rows += @{ Record=$record; Start=$start }
            $taskList.Controls.Add($block)
            $block.BringToFront()
        }
        Update-TiitTaskStatus
    } catch { $taskNotice.Text = $_.Exception.Message }
}

$taskView = @{ Rows=@() }
$taskLayout = New-PanelGrid @(180,12,130,-100) @(44,48,-100)
$taskAddButton = New-PanelButton 'Добавить задачу' { Edit-TiitTask $null } -Primary
$taskRefreshButton = New-PanelButton 'Обновить' { Update-TiitTaskPage }
$taskLayout.Controls.Add($taskAddButton,0,0)
$taskLayout.Controls.Add($taskRefreshButton,2,0)
$taskNotice = New-PanelLabel ''
$taskLayout.Controls.Add($taskNotice,0,1)
$taskLayout.SetColumnSpan($taskNotice,4)
$taskList = New-Object Windows.Forms.Panel
$taskList.AutoScroll = $true
$taskList.Dock = 'Fill'
$taskLayout.Controls.Add($taskList,0,2)
$taskLayout.SetColumnSpan($taskList,4)
$pageTasks.Controls.Add($taskLayout)
$taskTimer = New-Object Windows.Forms.Timer
$taskTimer.Interval = 3000
$taskTimer.Add_Tick({
    try { Update-TiitTaskStatus } catch { $taskNotice.Text = $_.Exception.Message }
})
$pageTasks.Add_VisibleChanged({ $taskTimer.Enabled = $pageTasks.Visible })
$form.Add_FormClosed({ $taskTimer.Dispose() })


# КП использует личное задание и его блокировку. Выбор папки действует до закрытия панели.
function Get-TiitOfferTask {
    $items = @(Get-TiitTasks | Where-Object { $_.skill -eq 'tiit-offer-prep' })
    if (!$items.Count) {
        # Fresh profile: use a stable lock ID, never seed or overwrite personal tasks.
        return [pscustomobject]@{
            id = '1ca86fc5c2c14c23b140ab5cc73bb168'
            name = 'Подготовка КП'
            folder = $offerState.folder
            skill = 'tiit-offer-prep'
            prompt = 'Подготовь один локальный черновик КП по выбранной папке и навыку tiit-offer-prep. Проверь результат. Без записи на сайт и отправки клиенту.'
        }
    }
    if ($items.Count -ne 1) { throw 'В «Задачах» нужна одна задача с навыком tiit-offer-prep.' }
    $task = $items[0] | Select-Object id,name,folder,prompt,skill
    if ($offerState.folder) { $task.folder = $offerState.folder }
    return $task
}

function Update-TiitOfferPage {
    $offerStart.Enabled = $false
    $offerResults.Enabled = $false
    try {
        $task = Get-TiitOfferTask
        $offerFolder.Text = $task.folder
        $offerResults.Enabled = $task.folder -and [IO.Directory]::Exists((Join-Path $task.folder 'Для Data Core'))
        $busy = Test-TiitTaskRunning -Task $task
        $offerChoose.Enabled = !$busy
        $offerDefault.Enabled = !$busy
        $offerStart.Enabled = !$busy -and [IO.Directory]::Exists($task.folder)
        $offerStatus.Text = if ($busy) { 'Подготовка КП уже запущена. Перейдите в чат Hermes.' }
            elseif (!$offerStart.Enabled) { 'Выберите доступную папку проекта.' }
            else { 'Результаты сохраняются в подпапку «Для Data Core». Сохранение на сайте только по явному поручению.' }
    } catch { $offerStatus.Text = $_.Exception.Message }
}

$offerState = @{ folder = $null }
$offerGrid = New-PanelGrid @(190,12,200,-100) @(40,64,46,16,46,64,70,-100)
$offerGrid.Padding = [Windows.Forms.Padding]::new(16)
$offerHeading = New-PanelLabel 'Коммерческое предложение' -Heading
$offerFolder = New-PanelLabel ''
$offerFolder.UseMnemonic = $false
$offerFolder.AutoEllipsis = $true
$offerStatus = New-PanelLabel ''
$offerError = New-PanelLabel ''
$offerError.ForeColor = [Drawing.Color]::DarkRed
$offerChoose = New-PanelButton 'Выбрать проект' {
    try {
        $folder = [TiitProjectFolderDialog]::Pick($form.Handle, $offerFolder.Text, 'Папка проекта КП', 'Выбрать папку')
        if ($folder) { $offerState.folder = $folder; $offerError.Text = ''; Update-TiitOfferPage }
    } catch { $offerError.Text = $_.Exception.Message }
}
$offerDefault = New-PanelButton 'Папка из задачи' {
    $offerState.folder = $null
    $offerError.Text = ''
    Update-TiitOfferPage
}
$offerStart = New-PanelButton 'Подготовить КП' {
    try {
        $offerError.Text = ''
        $task = Get-TiitOfferTask
        if ($task.folder -ne $offerFolder.Text) { throw 'Папка задачи изменилась. Проверьте путь и повторите запуск.' }
        $exe = Get-Command hermes.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1
        $offerStart.Enabled = $false
        [void](Start-TiitTask -Task $task -HermesPath $exe.Source)
    } catch { $offerError.Text = $_.Exception.Message }
    finally { Update-TiitOfferPage }
} -Primary
$offerResults = New-PanelButton 'Открыть результаты' {
    try {
        $offerError.Text = ''
        $path = Join-Path $offerFolder.Text 'Для Data Core'
        if (![IO.Directory]::Exists($path)) { throw 'Папка результатов ещё не создана.' }
        Invoke-Item -LiteralPath $path -ErrorAction Stop
    } catch { $offerError.Text = $_.Exception.Message }
}
$offerGrid.Controls.Add($offerHeading,0,0)
$offerGrid.Controls.Add($offerFolder,0,1)
$offerGrid.Controls.Add($offerChoose,0,2)
$offerGrid.Controls.Add($offerDefault,2,2)
$offerGrid.Controls.Add($offerStart,0,4)
$offerGrid.Controls.Add($offerResults,2,4)
$offerGrid.Controls.Add($offerStatus,0,5)
$offerGrid.Controls.Add($offerError,0,6)
foreach ($label in @($offerHeading,$offerFolder,$offerStatus,$offerError)) { $offerGrid.SetColumnSpan($label,4) }
$pageOffer.Controls.Add($offerGrid)
$offerTimer = New-Object Windows.Forms.Timer
$offerTimer.Interval = 3000
$offerTimer.Add_Tick({ Update-TiitOfferPage })
$pageOffer.Add_VisibleChanged({ $offerTimer.Enabled = $pageOffer.Visible })
$form.Add_FormClosed({ $offerTimer.Dispose() })
