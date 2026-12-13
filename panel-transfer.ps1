# Local profile archive and vault dialogs. Secrets go to the worker's stdin only.

function Test-PanelTransferBusy {
    for ($index = $workState.Chats.Count - 1; $index -ge 0; $index--) {
        $chat = $workState.Chats[$index]
        if ($chat.HasExited) {
            $workState.Chats.RemoveAt($index)
            $chat.Dispose()
        }
    }
    return $workState.Chats.Count -gt 0 -or $workState.Clock -or $studyState.Process -or $auditState.Process -or
        $experienceState.Running -or $updateState.Running -or $prepareState.Process -or $pendingChange.Running -or
        $accountState.Flow -or $accountState.Reading -or [bool]$accountList.Process
}

function Invoke-PanelProfileData([hashtable]$Request) {
    if ($transferState.Busy -or ($Request.action -in 'export', 'preview', 'import' -and (Test-PanelTransferBusy))) {
        return @{ok=$false; message='Закройте терминалы Hermes и дождитесь завершения фоновых операций.'}
    }
    $transferState.Busy = $true
    $process = $null
    $bytes = $null
    try {
        $runtime = Invoke-TiitRuntimeProcess (Get-PanelPowerShellPath) @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
            '-File', $setupScriptPath, '-Action', 'TransferProfileInfo') 25
        if (!$runtime.Started -or $runtime.TimedOut -or $runtime.ExitCode -ne 0) {
            return @{ok=$false; message='Подготовьте профиль tiit на странице «Настройки» и повторите.'}
        }
        $target = ConvertFrom-Json -InputObject $runtime.Stdout -ErrorAction Stop
        if ($target.ok -ne $true -or !$target.profile -or !$target.python -or !$target.directory -or $target.mode -cnotin 'legacy', 'required') {
            return @{ok=$false; message='Не удалось подтвердить установленный профиль tiit.'}
        }
        $helper = Join-Path $panelDirectory 'profile-transfer.py'
        if (!(Test-Path -LiteralPath $helper -PathType Leaf)) {
            return @{ok=$false; message='Обновите пульт, чтобы использовать перенос профиля.'}
        }
        $info = [Diagnostics.ProcessStartInfo]::new()
        $info.FileName = $target.python
        $info.Arguments = ConvertTo-PanelCommandLine @('-I', '-B', '-X', 'utf8', '-c', (Get-TiitHermesBootstrapCode),
            $target.mode, $target.directory, $helper, '--profile', $target.profile)
        $info.WorkingDirectory = $panelDirectory
        $info.UseShellExecute = $false
        $info.CreateNoWindow = $true
        $info.RedirectStandardInput = $true
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardError = $true
        $info.StandardOutputEncoding = $utf8
        $info.StandardErrorEncoding = $utf8
        $process = [Diagnostics.Process]::Start($info)
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $bytes = $utf8.GetBytes((ConvertTo-Json -InputObject $Request -Compress))
        $inputStream = $process.StandardInput.BaseStream
        try { $inputStream.Write($bytes, 0, $bytes.Length) }
        finally {
            [Array]::Clear($bytes, 0, $bytes.Length)
            $inputStream.Dispose()
        }
        $Request.Remove('password')
        $Request.Remove('secret')
        while (!$process.HasExited -or !$stdout.IsCompleted -or !$stderr.IsCompleted) {
            [Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 50
        }
        $reply = ConvertFrom-Json -InputObject $stdout.Result -ErrorAction Stop
        if ($reply.ok -eq $true -and $process.ExitCode -eq 0) {
            if ($Request.action -eq 'vault-reveal') { return @{ok=$true} }
            return $reply
        }
        $message = switch -Regex ([string]$reply.error) {
            '^(password|bad_password|wrong_password|authentication|wrong_password_or_corrupt)$' {
                'Проверьте пароль. Возможно, защищённая часть архива повреждена.'
                break
            }
            '^(busy|active|active_sessions|profile_busy)$' { 'Закройте все сеансы Hermes и повторите.'; break }
            '^(changed|archive_changed|confirmation|confirmation_required)$' { 'Архив изменился. Снова нажмите «Проверить ZIP».'; break }
            '^exists$' { 'ZIP с таким именем уже существует. Выберите другое имя файла.'; break }
            '^conflict$' { 'В профиле уже есть другие данные с совпадающими именами. Операция остановлена.'; break }
            '^auth_route$' { 'Снимите галочку авторизаций или проверьте адрес провайдера в профиле назначения.'; break }
            default {
                if ($Request.action -like 'vault-*') { 'Не удалось выполнить действие с локальной записью. Проверьте поля.' }
                else { 'Не удалось выполнить операцию. Проверьте ZIP, выбранный режим и пароль.' }
            }
        }
        return @{ok=$false; message=$message}
    } catch {
        return @{ok=$false; message='Локальная операция не завершилась. Повторите после проверки профиля.'}
    } finally {
        $Request.Remove('password')
        $Request.Remove('secret')
        if ($bytes) { [Array]::Clear($bytes, 0, $bytes.Length) }
        if ($process) { $process.Dispose() }
        $transferState.Busy = $false
    }
}

function New-PanelTransferDialog([string]$Name, [string]$Title, [int]$Height) {
    $dialog = New-Object Windows.Forms.Form
    $dialog.Name = $Name
    $dialog.Text = $Title
    $dialog.Font = $form.Font
    $dialog.StartPosition = 'CenterParent'
    $dialog.ClientSize = [Drawing.Size]::new(680, $Height)
    $dialog.MinimumSize = [Drawing.Size]::new(620, $Height)
    $dialog.ShowInTaskbar = $false
    $busy = $transferState
    $dialog.Add_FormClosing({
        param($sender, $eventArgs)
        if ($busy.Busy) { $sender.DialogResult = 'None'; $eventArgs.Cancel = $true }
    }.GetNewClosure())
    return $dialog
}

function New-PanelTransferInput([string]$Name, [string]$Label, [switch]$Mask) {
    $box = New-Object Windows.Forms.TextBox
    $box.Name = $Name
    $box.AccessibleName = $Label
    $box.Dock = 'Fill'
    $box.Margin = [Windows.Forms.Padding]::new(0, 7, 0, 0)
    $box.UseSystemPasswordChar = [bool]$Mask
    return $box
}

function Show-PanelProfileTransfer {
    $dialog = New-PanelTransferDialog 'profileTransferDialog' 'Импорт и экспорт профиля tiit' 464
    $grid = New-PanelGrid @(-100) @(38, 38, 38, 42, 42, 37, -100, 32, 40)
    $grid.Padding = [Windows.Forms.Padding]::new(14, 10, 14, 10)
    $dialog.Controls.Add($grid)
    $modeRow = New-PanelGrid @(100, 8, -100) @(-100)
    $modeRow.Controls.Add((New-PanelLabel 'Состав ZIP'), 0, 0)
    $mode = New-Object Windows.Forms.ComboBox
    $mode.Name = 'transferMode'
    $mode.AccessibleName = 'Состав архива ZIP'
    $mode.DropDownStyle = 'DropDownList'
    $mode.Dock = 'Fill'
    $mode.Margin = [Windows.Forms.Padding]::new(0, 6, 0, 0)
    $mode.Items.AddRange(@('Только навыки · без пароля', 'Полный профиль · защищённая часть'))
    $mode.SelectedIndex = 0
    $modeRow.Controls.Add($mode, 2, 0)
    $grid.Controls.Add($modeRow, 0, 0)
    $operationRow = New-PanelGrid @(100, 8, -100) @(-100)
    $operationRow.Controls.Add((New-PanelLabel 'Действие'), 0, 0)
    $operation = New-Object Windows.Forms.ComboBox
    $operation.Name = 'transferOperation'
    $operation.AccessibleName = 'Импорт или экспорт'
    $operation.Dock = 'Fill'
    $operation.DropDownStyle = 'DropDownList'
    $operation.Margin = [Windows.Forms.Padding]::new(0, 6, 0, 0)
    $operation.Items.AddRange(@('Экспорт', 'Импорт'))
    $operation.SelectedIndex = 0
    $operationRow.Controls.Add($operation, 2, 0)
    $grid.Controls.Add($operationRow, 0, 1)
    $pathRow = New-PanelGrid @(-100, 8, 126) @(-100)
    $pathBox = New-PanelTransferInput 'transferPath' 'Локальный ZIP'
    $pathBox.ReadOnly = $true
    $pathRow.Controls.Add($pathBox, 0, 0)
    $browse = New-PanelButton 'Выбрать ZIP…' {}
    $browse.Name = 'transferBrowse'
    $pathRow.Controls.Add($browse, 2, 0)
    $grid.Controls.Add($pathRow, 0, 2)
    $secretRow = New-PanelGrid @(100, 8, -50, 12, 100, 8, -50) @(-100)
    $secretLabel = New-PanelLabel 'Пароль'
    $repeatLabel = New-PanelLabel 'Повтор пароля'
    $secretRow.Controls.Add($secretLabel, 0, 0)
    $secretRow.Controls.Add($repeatLabel, 4, 0)
    $archivePassword = New-PanelTransferInput 'transferPassword' 'Пароль архива' -Mask
    $repeatPassword = New-PanelTransferInput 'transferRepeatPassword' 'Повтор пароля архива' -Mask
    $secretRow.Controls.Add($archivePassword, 2, 0)
    $secretRow.Controls.Add($repeatPassword, 6, 0)
    $grid.Controls.Add($secretRow, 0, 3)
    $optionRow = New-PanelGrid @(-50, 8, -50) @(-100)
    $includeAuth = New-Object Windows.Forms.CheckBox
    $includeAuth.Name = 'transferAuth'
    $includeAuth.AccessibleDescription = 'Сохранённые авторизации и ключи поддерживаемых провайдеров. При восстановлении они могут изменить подключение Hermes.'
    $includeAuth.Dock = 'Fill'
    $includeVault = New-Object Windows.Forms.CheckBox
    $includeVault.Name = 'transferVault'
    $includeVault.Text = 'Включить записи из «Паролей»'
    $includeVault.Dock = 'Fill'
    $optionRow.Controls.Add($includeAuth, 0, 0)
    $optionRow.Controls.Add($includeVault, 2, 0)
    $grid.Controls.Add($optionRow, 0, 4)
    $explanation = New-PanelLabel ''
    $grid.Controls.Add($explanation, 0, 5)
    $summary = New-Object Windows.Forms.TextBox
    $summary.Name = 'transferSummary'
    $summary.AccessibleName = 'Состав архива перед восстановлением'
    $summary.Dock = 'Fill'
    $summary.Multiline = $true
    $summary.ReadOnly = $true
    $summary.BackColor = [Drawing.Color]::White
    $summary.ScrollBars = 'Vertical'
    $grid.Controls.Add($summary, 0, 6)
    $status = New-PanelLabel ''
    $status.Name = 'transferStatus'
    $grid.Controls.Add($status, 0, 7)
    $actions = New-PanelGrid @(152, 8, 154, -100, 100) @(-100)
    $review = New-PanelButton 'Экспортировать' {}
    $review.Name = 'transferReview'
    $restore = New-PanelButton 'Восстановить' {}
    $restore.Name = 'transferRestore'
    $close = New-PanelButton 'Закрыть' {}
    $close.DialogResult = 'Cancel'
    $dialog.CancelButton = $close
    $actions.Controls.Add($review, 0, 0)
    $actions.Controls.Add($restore, 2, 0)
    $actions.Controls.Add($close, 4, 0)
    $grid.Controls.Add($actions, 0, 8)

    $state = @{Preview=$null; Busy=$false}
    $catalogState = $skillCatalogState
    $invoke = ${function:Invoke-PanelProfileData}
    $confirm = ${function:Confirm-PanelChat}
    $update = {
        $full = $mode.SelectedIndex -eq 1
        $importing = $operation.SelectedIndex -eq 1
        $archivePassword.Enabled = $full
        $repeatPassword.Enabled = $full -and !$importing
        $includeAuth.Enabled = $full -and (!$importing -or [bool]$state.Preview.includes_auth)
        $includeVault.Enabled = $full -and (!$importing -or [bool]$state.Preview.includes_vault)
        $includeAuth.Text = 'Авторизации и ключи провайдеров'
        $includeVault.Text = if ($importing) { 'Восстановить записи из «Паролей»' } else { 'Включить записи из «Паролей»' }
        $review.Text = if ($importing) { 'Проверить ZIP' } else { 'Экспортировать' }
        $review.Enabled = [bool]$pathBox.Text -and !$state.Busy
        $restore.Visible = $importing
        $restore.Enabled = $importing -and [bool]$state.Preview.archive_id -and !$state.Busy
        $explanation.Text = if ($importing) {
            if ($full) { 'Выбирайте только собственный доверенный ZIP. Полное восстановление заменит выбранные данные.' }
            else { 'Выбирайте только собственный доверенный ZIP. Изменённые навыки с теми же именами остановят импорт.' }
        } elseif ($full) {
            'Навыки открыты без пароля. Настройки, чаты и память хранятся в защищённой части.'
        } else { 'Любой, у кого есть ZIP, может прочитать навыки, карточки и скрипты.' }
    }.GetNewClosure()
    $invalidate = {
        $state.Preview = $null
        $includeAuth.Checked = $false
        $includeVault.Checked = $false
        $summary.Clear()
        $status.Text = ''
        & $update
    }.GetNewClosure()
    $mode.Add_SelectedIndexChanged({
        if ($mode.SelectedIndex -eq 0) { $archivePassword.Clear(); $repeatPassword.Clear() }
        & $invalidate
    }.GetNewClosure())
    $operation.Add_SelectedIndexChanged({
        $pathBox.Clear()
        $archivePassword.Clear()
        $repeatPassword.Clear()
        & $invalidate
    }.GetNewClosure())
    $pathBox.Add_TextChanged({ & $invalidate }.GetNewClosure())
    $archivePassword.Add_TextChanged({
        if ($operation.SelectedIndex -eq 1) { & $invalidate }
    }.GetNewClosure())
    $browse.Add_Click({
        $chooser = if ($operation.SelectedIndex -eq 0) { New-Object Windows.Forms.SaveFileDialog }
            else { New-Object Windows.Forms.OpenFileDialog }
        try {
            $chooser.Filter = 'Архив ZIP (*.zip)|*.zip'
            $chooser.DefaultExt = 'zip'
            $chooser.AddExtension = $true
            if ($chooser.ShowDialog($dialog) -eq 'OK') { $pathBox.Text = $chooser.FileName }
        } finally { $chooser.Dispose() }
    }.GetNewClosure())
    $run = {
        param([string]$Action)
        if ($state.Busy -or !$pathBox.Text) { return }
        if (![IO.Path]::IsPathRooted($pathBox.Text) -or $pathBox.Text.StartsWith('\\')) {
            $status.Text = 'Выберите ZIP на локальном диске.'
            return
        }
        $full = $mode.SelectedIndex -eq 1
        if ($full -and !$archivePassword.Text) { $status.Text = 'Введите пароль защищённой части.'; return }
        if ($Action -eq 'export' -and $full -and $archivePassword.Text -cne $repeatPassword.Text) {
            $status.Text = 'Пароли не совпадают.'
            return
        }
        if ($Action -eq 'import' -and !$state.Preview.archive_id) { return }
        if ($Action -eq 'import') {
            $warning = if ($full) {
                'Восстанавливайте только собственный доверенный ZIP. Перечисленные данные будут заменены, а предыдущие сохранены в локальной резервной копии.'
            } else { 'Импортируйте только собственный доверенный ZIP. Навыки будут добавлены при отсутствии конфликтов.' }
            if ($includeAuth.Checked) { $warning += ' Авторизации и ключи провайдеров могут изменить подключения Hermes.' }
            if (!(& $confirm 'Восстановить профиль tiit' ($warning + ' Продолжить?'))) { return }
        }
        $payload = @{action=$Action;mode=$(if ($full) { 'full' } else { 'skills' });path=$pathBox.Text
            password=$(if ($full) { $archivePassword.Text } else { '' })
            include_auth=$full -and $includeAuth.Checked;include_vault=$full -and $includeVault.Checked}
        if ($Action -eq 'import') { $payload.confirm = $true; $payload.archive_id = $state.Preview.archive_id }
        $state.Busy = $true
        $grid.Enabled = $false
        $status.Text = 'Выполняю локальную операцию…'
        $status.Refresh()
        try { $reply = & $invoke $payload }
        finally { $state.Busy = $false; $grid.Enabled = $true }
        if (!$reply.ok) {
            if ($Action -eq 'preview') { $state.Preview = $null; $summary.Clear() }
            $status.Text = $reply.message
            & $update
            return
        }
        if ($Action -eq 'preview') {
            $state.Preview = $reply
            $groupTitles = @{skills='Навыки, карточки и скрипты';settings='Настройки профиля';history='История чатов'
                memory='Память';advice='Советы по изучению';auth='Авторизации доступны по выбору, включая ключи провайдеров'
                vault='Записи «Паролей» доступны по отдельному выбору'}
            $groups = foreach ($group in @($reply.groups)) {
                if ($group -and $groupTitles.ContainsKey([string]$group)) { $groupTitles[[string]$group] }
            }
            $summary.Text = (@(('Файлов: {0}. Размер: {1:N0} байт.' -f $reply.files, [long]$reply.bytes), '') + $groups) -join "`r`n"
            $status.Text = 'Проверьте состав перед восстановлением.'
        } else {
            $archivePassword.Clear()
            $repeatPassword.Clear()
            if ($Action -eq 'import') {
                $state.Preview = $null
                $summary.Text = if ($reply.backup) { 'Готово. До восстановления сохранена локальная резервная копия.' }
                    elseif (!$full) { 'Навыки перенесены.' } else { 'Профиль восстановлен.' }
                if ($catalogState) { $catalogState.RefreshAfter = [DateTime]::MinValue }
                $status.Text = 'Профиль восстановлен.'
            } else { $status.Text = 'ZIP сохранён на выбранном диске.' }
        }
        & $update
    }.GetNewClosure()
    $review.Add_Click({ & $run $(if ($operation.SelectedIndex -eq 1) { 'preview' } else { 'export' }) }.GetNewClosure())
    $restore.Add_Click({ & $run 'import' }.GetNewClosure())
    try {
        & $update
        [void]$dialog.ShowDialog($form)
    } finally {
        $archivePassword.Clear()
        $repeatPassword.Clear()
        $dialog.Dispose()
    }
}

function Show-PanelVault {
    $dialog = New-PanelTransferDialog 'profileVaultDialog' 'Пароли профиля tiit' 410
    $grid = New-PanelGrid @(-34, 10, -66) @(50, -100, 28, 42)
    $grid.Padding = [Windows.Forms.Padding]::new(14, 10, 14, 10)
    $dialog.Controls.Add($grid)
    $note = New-PanelLabel 'Здесь хранятся записи, которые вы добавили вручную. Пароли и ключи защищены учётной записью Windows.'
    $grid.Controls.Add($note, 0, 0)
    $grid.SetColumnSpan($note, 3)
    $list = New-Object Windows.Forms.ListBox
    $list.Name = 'vaultList'
    $list.AccessibleName = 'Сохранённые записи'
    $list.Dock = 'Fill'
    $list.DisplayMember = 'label'
    $list.IntegralHeight = $false
    $grid.Controls.Add($list, 0, 1)
    $fields = New-PanelGrid @(118, 8, -100) @(44, 44, 44, 44, -100)
    $label = New-PanelTransferInput 'vaultLabel' 'Название записи'
    $username = New-PanelTransferInput 'vaultUsername' 'Логин'
    $vaultSecret = New-PanelTransferInput 'vaultSecret' 'Пароль или ключ' -Mask
    $notes = New-PanelTransferInput 'vaultNotes' 'Заметка'
    $fields.Controls.Add((New-PanelLabel 'Название'), 0, 0)
    $fields.Controls.Add($label, 2, 0)
    $fields.Controls.Add((New-PanelLabel 'Логин'), 0, 1)
    $fields.Controls.Add($username, 2, 1)
    $fields.Controls.Add((New-PanelLabel 'Пароль или ключ'), 0, 2)
    $fields.Controls.Add($vaultSecret, 2, 2)
    $fields.Controls.Add((New-PanelLabel 'Заметка'), 0, 3)
    $fields.Controls.Add($notes, 2, 3)
    $hint = New-PanelLabel 'Оставьте пароль пустым, чтобы сохранить прежнее значение записи.'
    $fields.Controls.Add($hint, 2, 4)
    $grid.Controls.Add($fields, 2, 1)
    $status = New-PanelLabel ''
    $status.Name = 'vaultStatus'
    $grid.Controls.Add($status, 0, 2)
    $grid.SetColumnSpan($status, 3)
    $actions = New-PanelGrid @(-16, 7, -18, 7, -18, 7, -15, 7, -17, 7, -16) @(-100)
    $new = New-PanelButton 'Новая' {}
    $new.Name = 'vaultNew'
    $save = New-PanelButton 'Сохранить' {}
    $save.Name = 'vaultSave'
    $remove = New-PanelButton 'Удалить' {}
    $remove.Name = 'vaultRemove'
    $reveal = New-PanelButton 'Показать' {}
    $reveal.Name = 'vaultReveal'
    $reveal.AccessibleDescription = 'Показать выбранный пароль или ключ в отдельном окне на 15 секунд.'
    $refresh = New-PanelButton 'Обновить' {}
    $refresh.Name = 'vaultRefresh'
    $close = New-PanelButton 'Закрыть' {}
    $close.DialogResult = 'Cancel'
    $dialog.CancelButton = $close
    $actions.Controls.Add($new, 0, 0)
    $actions.Controls.Add($save, 2, 0)
    $actions.Controls.Add($reveal, 4, 0)
    $actions.Controls.Add($remove, 6, 0)
    $actions.Controls.Add($refresh, 8, 0)
    $actions.Controls.Add($close, 10, 0)
    $grid.Controls.Add($actions, 0, 3)
    $grid.SetColumnSpan($actions, 3)

    $invoke = ${function:Invoke-PanelProfileData}
    $confirm = ${function:Confirm-PanelChat}
    $setSelection = {
        $entry = $list.SelectedItem
        $label.Text = [string]$entry.label
        $username.Text = [string]$entry.username
        $notes.Text = [string]$entry.notes
        $vaultSecret.Clear()
        $hint.Visible = [bool]$entry.id
        $remove.Enabled = [bool]$entry.id
        $reveal.Enabled = [bool]$entry.id
    }.GetNewClosure()
    $list.Add_SelectedIndexChanged($setSelection)
    $run = {
        param([hashtable]$Payload)
        $grid.Enabled = $false
        $status.Text = 'Работаю с локальным хранилищем…'
        $status.Refresh()
        try { & $invoke $Payload }
        finally { $grid.Enabled = $true }
    }.GetNewClosure()
    $reload = {
        param([string]$SelectId)
        $data = & $run @{action='vault-list'}
        if (!$data.ok) { $status.Text = $data.message; return }
        $list.BeginUpdate()
        try {
            $list.Items.Clear()
            foreach ($entry in @($data.entries | Where-Object { $_.id -cmatch '\A[a-f0-9]{32}\z' })) {
                $index = $list.Items.Add($entry)
                if ($entry.id -ceq $SelectId) { $list.SelectedIndex = $index }
            }
        } finally { $list.EndUpdate() }
        & $setSelection
        $status.Text = if ($list.Items.Count) { 'Локальных записей — {0}' -f $list.Items.Count } else { 'Локальных записей пока нет.' }
    }.GetNewClosure()
    $new.Add_Click({ $list.ClearSelected(); & $setSelection; [void]$label.Focus() }.GetNewClosure())
    $refresh.Add_Click({ & $reload $list.SelectedItem.id }.GetNewClosure())
    $save.Add_Click({
        $id = $list.SelectedItem.id
        if (!$label.Text.Trim() -or (!$id -and !$vaultSecret.Text)) {
            $status.Text = 'Укажите название и пароль или ключ для новой записи.'
            return
        }
        $payload = @{action=$(if ($id) { 'vault-update' } else { 'vault-create' })
            label=$label.Text.Trim();username=$username.Text.Trim();notes=$notes.Text}
        if ($id) { $payload.id = $id }
        if ($vaultSecret.Text) { $payload.secret = $vaultSecret.Text }
        $data = & $run $payload
        $vaultSecret.Clear()
        if ($data.ok) { & $reload $data.entry.id } else { $status.Text = $data.message }
    }.GetNewClosure())
    $remove.Add_Click({
        $id = $list.SelectedItem.id
        if ($id -and (& $confirm 'Удалить запись' 'Удалить выбранный пароль или ключ из этого хранилища?')) {
            $data = & $run @{action='vault-delete';id=$id}
            if ($data.ok) { & $reload '' } else { $status.Text = $data.message }
        }
    }.GetNewClosure())
    $reveal.Add_Click({
        $id = $list.SelectedItem.id
        if ($id -and (& $confirm 'Показать пароль или ключ' 'Значение появится в отдельном окне на 15 секунд. Продолжить?')) {
            $data = & $run @{action='vault-reveal';id=$id}
            $status.Text = if ($data.ok) { 'Окно с паролем или ключом закрыто.' } else { $data.message }
        }
    }.GetNewClosure())
    $dialog.Add_Shown({ & $reload '' }.GetNewClosure())
    try { [void]$dialog.ShowDialog($form) }
    finally { $vaultSecret.Clear(); $dialog.Dispose() }
}

$profileTransferCard = New-PanelCard 'profileTransferCard' @(-50, 8, -50) @(-100)
$profileTransferButton = New-PanelButton 'Импорт и экспорт' { Show-PanelProfileTransfer }
$profileTransferButton.Name = 'profileTransferButton'
$profileVaultButton = New-PanelButton 'Пароли' { Show-PanelVault }
$profileVaultButton.Name = 'profileVaultButton'
$profileTransferCard.Controls.Add($profileTransferButton, 0, 0)
$profileTransferCard.Controls.Add($profileVaultButton, 2, 0)
