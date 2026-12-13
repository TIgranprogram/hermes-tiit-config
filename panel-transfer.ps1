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
            '^Укажите HTTPS-адрес' { 'Укажите сайт без пути, например https://example.com.'; break }
            '^Укажите логин' { 'Укажите логин для входа на сайт.'; break }
            '^Не удалось подключить сайт' { 'Не удалось подключить сайт. Проверьте хранилище Hermes и повторите сохранение.'; break }
            '^Не удалось отозвать доступ' { 'Доступ в Hermes ещё действует. Повторите отключение.'; break }
            '^Проверьте доступ к сайту' { 'Изменение не завершено. Проверьте доступ к сайту в Hermes.'; break }
            '^vault_conflict$' { 'Отключите вход для конфликтующей записи или импортируйте без паролей.'; break }
            '^vault_unavailable$' { 'Проверьте доступ в «Паролях». Для переноса без паролей снимите флажок «Пароли пульта и Hermes».'; break }
            '^Не удалось удалить запись Hermes' { 'Не удалось удалить логин из Hermes. Обновите список и проверьте доступ.'; break }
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
    $dialog = New-PanelTransferDialog 'profileTransferDialog' 'Импорт и экспорт профиля tiit' 496
    $grid = New-PanelGrid @(-100) @(38, 38, 38, 42, 42, 32, 37, -100, 32, 40)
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
    $pathRow = New-PanelGrid @(100, 8, -100, 8, 152) @(-100)
    $pathLabel = New-PanelLabel 'Новый ZIP'
    $pathRow.Controls.Add($pathLabel, 0, 0)
    $pathBox = New-PanelTransferInput 'transferPath' 'Локальный ZIP'
    $pathBox.ReadOnly = $true
    $pathRow.Controls.Add($pathBox, 2, 0)
    $browse = New-PanelButton 'Куда сохранить…' {}
    $browse.Name = 'transferBrowse'
    $pathRow.Controls.Add($browse, 4, 0)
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
    $includeVault.Text = 'Пароли пульта и Hermes'
    $includeVault.Dock = 'Fill'
    $optionRow.Controls.Add($includeAuth, 0, 0)
    $optionRow.Controls.Add($includeVault, 2, 0)
    $grid.Controls.Add($optionRow, 0, 4)
    $restoreGrants = New-Object Windows.Forms.CheckBox
    $restoreGrants.Name = 'transferRestoreGrants'
    $restoreGrants.AccessibleDescription = 'Только сохранённые в этом ZIP разрешения на вход через браузер Hermes. Требуется перенос паролей.'
    $restoreGrants.Dock = 'Fill'
    $grid.Controls.Add($restoreGrants, 0, 5)
    $explanation = New-PanelLabel ''
    $explanation.Name = 'transferExplanation'
    $grid.Controls.Add($explanation, 0, 6)
    $summary = New-Object Windows.Forms.TextBox
    $summary.Name = 'transferSummary'
    $summary.AccessibleName = 'Подсказки и состав архива'
    $summary.Dock = 'Fill'
    $summary.Multiline = $true
    $summary.ReadOnly = $true
    $summary.BackColor = [Drawing.Color]::White
    $summary.ScrollBars = 'Vertical'
    $grid.Controls.Add($summary, 0, 7)
    $status = New-PanelLabel ''
    $status.Name = 'transferStatus'
    $grid.Controls.Add($status, 0, 8)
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
    $grid.Controls.Add($actions, 0, 9)

    $state = @{Preview=$null; Busy=$false; Saved=$false}
    $catalogState = $skillCatalogState
    $invoke = ${function:Invoke-PanelProfileData}
    $confirm = ${function:Confirm-PanelChat}
    $update = {
        $full = $mode.SelectedIndex -eq 1
        $importing = $operation.SelectedIndex -eq 1
        $browse.Text = if ($importing) { 'Открыть ZIP…' } else { 'Куда сохранить…' }
        $pathLabel.Text = if ($importing) { 'Архив ZIP' } else { 'Новый ZIP' }
        $archivePassword.Enabled = $full
        $repeatPassword.Enabled = $full -and !$importing
        $includeAuth.Enabled = $full -and (!$importing -or [bool]$state.Preview.includes_auth)
        $includeVault.Enabled = $full -and (!$importing -or [bool]$state.Preview.includes_vault)
        $grantCount = [int]$state.Preview.grant_count
        $hasGrants = $importing -and $full -and [bool]$state.Preview.includes_vault -and $grantCount -gt 0
        $grid.RowStyles[5].Height = if ($hasGrants) { 32 } else { 0 }
        $restoreGrants.Visible = $hasGrants
        $restoreGrants.Enabled = $hasGrants -and $includeVault.Checked
        if (!$restoreGrants.Enabled) { $restoreGrants.Checked = $false }
        $restoreGrants.Text = 'Восстановить разрешения Hermes на вход ({0})' -f $grantCount
        $includeAuth.Text = 'Авторизации и ключи провайдеров'
        $review.Text = if ($importing) { 'Проверить ZIP' } else { 'Экспортировать' }
        $missing = if (!$pathBox.Text) {
            if ($importing) { 'Нажмите «Открыть ZIP…» и выберите свой архив.' }
            else { 'Нажмите «Куда сохранить…» и выберите папку для нового ZIP.' }
        } elseif ($full -and !$archivePassword.Text) {
            if ($importing) { 'Введите пароль, который вы задали при экспорте.' }
            else { 'Придумайте пароль для переноса на другой компьютер.' }
        } elseif ($full -and !$importing -and !$repeatPassword.Text) {
            'Введите пароль ещё раз в поле «Повтор пароля».'
        } elseif ($full -and !$importing -and $archivePassword.Text -cne $repeatPassword.Text) {
            'Пароли не совпадают. Проверьте оба поля.'
        }
        $review.Enabled = !$missing -and !$state.Busy -and !$state.Saved
        $restore.Visible = $importing
        $restore.Enabled = $importing -and [bool]$state.Preview.archive_id -and !$state.Busy
        $explanation.Text = if ($importing) {
            if ($hasGrants -and !$includeVault.Checked) { 'Для восстановления доступа к сайтам отметьте «Пароли пульта и Hermes».' }
            elseif ($hasGrants) { 'Отметьте восстановление разрешений, чтобы Hermes мог входить на ранее разрешённые сайты.' }
            elseif ($full -and $state.Preview.includes_vault) { 'В ZIP нет разрешений на вход. После импорта их можно выдать в «Настройки → Пароли».' }
            elseif ($full) { 'Выбирайте только собственный доверенный ZIP. Полное восстановление заменит выбранные данные.' }
            else { 'Выбирайте только собственный доверенный ZIP. Изменённые навыки с теми же именами остановят импорт.' }
        } elseif ($full) {
            'Навыки открыты без пароля. Настройки, чаты и память хранятся в защищённой части.'
        } else { 'Любой, у кого есть ZIP, может прочитать навыки, карточки и скрипты.' }
        if (!$state.Preview -and !$state.Saved) {
            $status.Text = if ($missing) { $missing }
                elseif ($importing) { 'Нажмите «Проверить ZIP», чтобы увидеть состав архива.' }
                else { 'Всё готово. Нажмите «Экспортировать».' }
            $summary.Text = if ($importing) {
                'После проверки здесь появится список данных. Восстановление начнётся только после подтверждения.'
            } else {
                $steps = @('1. Выберите папку и имя нового файла. Готовый ZIP не нужен.')
                if ($full) {
                    $steps += '2. Задайте пароль и повторите его. Сохраните пароль отдельно от архива.'
                    $steps += '3. Для переноса логинов и ключей отметьте «Пароли пульта и Hermes». Коды 2FA не переносятся.'
                    $steps += '4. Нажмите «Экспортировать».'
                } else { $steps += '2. Нажмите «Экспортировать».' }
                $steps -join [Environment]::NewLine
            }
        }
    }.GetNewClosure()
    $invalidate = {
        $state.Preview = $null
        $state.Saved = $false
        if ($operation.SelectedIndex -eq 1 -or $mode.SelectedIndex -eq 0) {
            $includeAuth.Checked = $false
            $includeVault.Checked = $false
        }
        $summary.Clear()
        $status.Text = ''
        & $update
    }.GetNewClosure()
    $includeVault.Add_CheckedChanged({
        if ($operation.SelectedIndex -eq 1) { & $update }
    }.GetNewClosure())
    $mode.Add_SelectedIndexChanged({
        if ($mode.SelectedIndex -eq 0) { $archivePassword.Clear(); $repeatPassword.Clear() }
        & $invalidate
    }.GetNewClosure())
    $operation.Add_SelectedIndexChanged({
        $includeAuth.Checked = $false
        $includeVault.Checked = $false
        $pathBox.Clear()
        $archivePassword.Clear()
        $repeatPassword.Clear()
        & $invalidate
    }.GetNewClosure())
    $pathBox.Add_TextChanged({ & $invalidate }.GetNewClosure())
    $archivePassword.Add_TextChanged({ & $invalidate }.GetNewClosure())
    $repeatPassword.Add_TextChanged({ & $invalidate }.GetNewClosure())
    $browse.Add_Click({
        $chooser = if ($operation.SelectedIndex -eq 0) { New-Object Windows.Forms.SaveFileDialog }
            else { New-Object Windows.Forms.OpenFileDialog }
        try {
            $chooser.Filter = 'Архив ZIP (*.zip)|*.zip'
            $chooser.DefaultExt = 'zip'
            $chooser.AddExtension = $true
            if ($operation.SelectedIndex -eq 0) {
                $chooser.Title = 'Выберите место и имя нового архива'
                $chooser.FileName = 'Hermes-TIIT-{0:yyyy-MM-dd-HHmmss-fff}.zip' -f [DateTime]::Now
                $chooser.OverwritePrompt = $false
                $chooser.Add_FileOk({
                    param($sender, $eventArgs)
                    if ([IO.File]::Exists($sender.FileName)) {
                        $eventArgs.Cancel = $true
                        [void][Windows.Forms.MessageBox]::Show('Этот ZIP уже существует. Укажите новое имя файла.', 'Hermes TIIT')
                    }
                })
            } else { $chooser.Title = 'Откройте архив Hermes TIIT' }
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
        if ($Action -eq 'preview') { & $invalidate }
        $grantRequested = $Action -eq 'import' -and $full -and $includeVault.Checked -and
            $state.Preview.includes_vault -and [int]$state.Preview.grant_count -gt 0 -and $restoreGrants.Checked
        if ($Action -eq 'import') {
            $warning = if ($full) {
                'Восстанавливайте только собственный доверенный ZIP. Перечисленные данные будут заменены, а предыдущие сохранены в локальной резервной копии.'
            } else { 'Импортируйте только собственный доверенный ZIP. Навыки будут добавлены при отсутствии конфликтов.' }
            if ($includeAuth.Checked) { $warning += ' Авторизации и ключи провайдеров могут изменить подключения Hermes.' }
            if ($grantRequested) {
                $warning += ' Разрешений на вход из ZIP — {0}. Hermes сможет использовать эти логины без повторного запроса пароля.' -f $state.Preview.grant_count
            } elseif ($includeVault.Checked) { $warning += ' После переноса разрешите вход на нужные сайты в разделе «Пароли».' }
            if (!(& $confirm 'Восстановить профиль tiit' ($warning + ' Продолжить?'))) { return }
        }
        $payload = @{action=$Action;mode=$(if ($full) { 'full' } else { 'skills' });path=$pathBox.Text
            password=$(if ($full) { $archivePassword.Text } else { '' })
            include_auth=$full -and $includeAuth.Checked;include_vault=$full -and $includeVault.Checked}
        if ($Action -eq 'import') { $payload.confirm = $true; $payload.archive_id = $state.Preview.archive_id }
        if ($grantRequested) { $payload.restore_grants = $true }
        $state.Busy = $true
        $grid.Enabled = $false
        $status.Text = 'Выполняю локальную операцию…'
        $status.Refresh()
        try { $reply = & $invoke $payload }
        finally { $state.Busy = $false; $grid.Enabled = $true }
        if (!$reply.ok) {
            if ($Action -in 'preview','import') { & $invalidate }
            & $update
            $status.Text = $reply.message
            return
        }
        if ($Action -eq 'preview') {
            $state.Preview = $reply
            $groupTitles = @{skills='Навыки, карточки и скрипты';settings='Настройки профиля';history='История чатов'
                memory='Память';advice='Советы по изучению';auth='Авторизации доступны по выбору, включая ключи провайдеров'
                vault='Пароли пульта и Hermes доступны по выбору.'}
            if ([int]$reply.grant_count -gt 0) {
                $groupTitles.vault += ' Разрешений на вход — {0}.' -f $reply.grant_count
            } else {
                $groupTitles.vault += ' В ZIP нет разрешений. Включить вход можно после импорта в разделе «Пароли».'
            }
            $groups = foreach ($group in @($reply.groups)) {
                if ($group -and $groupTitles.ContainsKey([string]$group)) { $groupTitles[[string]$group] }
            }
            $summary.Text = (@(('Файлов: {0}. Размер: {1:N0} байт.' -f $reply.files, [long]$reply.bytes), '') + $groups) -join "`r`n"
            $status.Text = 'Проверьте состав перед восстановлением.'
        } else {
            $archivePassword.Clear()
            $repeatPassword.Clear()
            $state.Saved = $true
            if ($Action -eq 'import') {
                $state.Preview = $null
                $summary.Text = if ($reply.backup) { 'Готово. До восстановления сохранена локальная резервная копия.' }
                    elseif (!$full) { 'Навыки перенесены.' } else { 'Профиль восстановлен.' }
                if ($payload.include_vault -and !$grantRequested) {
                    $summary.AppendText([Environment]::NewLine + 'Откройте «Настройки → Пароли», проверьте адрес сайта и разрешите вход для нужных записей.')
                }
                if ($catalogState) { $catalogState.RefreshAfter = [DateTime]::MinValue }
                $status.Text = 'Профиль восстановлен.'
                if ($payload.include_vault -and [int]$reply.native_preserved -gt 0) {
                    $preserved = [int]$reply.native_preserved
                    $status.Text = 'Профиль восстановлен. Сохранены местные логины Hermes без замены — {0}.' -f $preserved
                    $summary.Text = ('Сохранены местные логины Hermes без замены — {0}. Изменения этих записей из ZIP не применены.' -f $preserved) +
                        [Environment]::NewLine + $summary.Text
                    $summary.Select(0, 0)
                    $summary.ScrollToCaret()
                }
                if ($grantRequested) {
                    $counts = 'Разрешения на вход. Восстановлено — {0}, уже действовало — {1}, не удалось — {2}.' -f
                        [int]$reply.grants_restored, [int]$reply.grants_existing, [int]$reply.grants_failed
                    $status.Text = $counts
                    if ([int]$reply.grants_failed -gt 0) {
                        $status.Text = 'Профиль восстановлен. Не удалось восстановить разрешения — {0}.' -f $reply.grants_failed
                        $counts += ' Для оставшихся записей проверьте доступ в «Настройки → Пароли».'
                    }
                    $summary.Text = $counts + [Environment]::NewLine + $summary.Text
                    $summary.Select(0, 0)
                    $summary.ScrollToCaret()
                }
            } else {
                $summary.Text = 'Архив создан.' + [Environment]::NewLine + $pathBox.Text
                $status.Text = 'ZIP сохранён. Перенесите этот файл на другой компьютер.'
            }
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
    $dialog = New-PanelTransferDialog 'profileVaultDialog' 'Пароли профиля tiit' 510
    $grid = New-PanelGrid @(-31, 12, -69) @(44, -100, 44, 42)
    $grid.Padding = [Windows.Forms.Padding]::new(14, 10, 14, 10)
    $dialog.Controls.Add($grid)
    $allSources = 'Здесь собраны записи пульта и логины, сохранённые при входе через Hermes. Чтобы увидеть новый логин, нажмите «Обновить».'
    $note = New-PanelLabel $allSources
    $note.Name = 'vaultSources'
    $grid.Controls.Add($note, 0, 0)
    $grid.SetColumnSpan($note, 3)
    $list = New-Object Windows.Forms.ListBox
    $list.Name = 'vaultList'
    $list.AccessibleName = 'Сохранённые записи'
    $list.Dock = 'Fill'
    $list.DisplayMember = 'displayLabel'
    $list.HorizontalScrollbar = $true
    $list.IntegralHeight = $false
    $grid.Controls.Add($list, 0, 1)
    $fields = New-PanelGrid @(112, 8, -100) @(39, 39, 39, 39, 37, 34, 39, -100)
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
    $hint = New-PanelLabel 'Чтобы оставить прежний пароль, не заполняйте поле.'
    $hint.Name = 'vaultHint'
    $fields.Controls.Add($hint, 0, 4)
    $fields.SetColumnSpan($hint, 3)
    $allowSite = New-Object Windows.Forms.CheckBox
    $allowSite.Name = 'vaultAllowSite'
    $allowSite.Dock = 'Fill'
    $allowSite.Text = 'Разрешить Hermes входить на этот сайт'
    $fields.Controls.Add($allowSite, 0, 5)
    $fields.SetColumnSpan($allowSite, 3)
    $site = New-PanelTransferInput 'vaultOrigin' 'Адрес сайта для входа'
    $site.Enabled = $false
    $allowSite.Add_CheckedChanged({ $site.Enabled = $allowSite.Checked }.GetNewClosure())
    $fields.Controls.Add((New-PanelLabel 'Сайт HTTPS'), 0, 6)
    $fields.Controls.Add($site, 2, 6)
    $siteExample = 'Пример — https://example.com без пути. Hermes сохранит локальную копию. Модель увидит сайт, название и логин. После сохранения откройте новый чат.'
    $siteHelp = New-PanelLabel $siteExample
    $siteHelp.Name = 'vaultSiteHelp'
    $fields.Controls.Add($siteHelp, 0, 7)
    $fields.SetColumnSpan($siteHelp, 3)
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
        $native = [bool]$entry.native_only
        $label.Text = [string]$entry.label
        $username.Text = [string]$entry.username
        $notes.Text = [string]$entry.notes
        $site.Text = if ($entry.origin) { [string]$entry.origin } else { [string]$entry.saved_origin }
        $allowSite.Checked = [bool]$entry.origin
        $allowSite.Enabled = !$native
        $site.Enabled = !$native -and $allowSite.Checked
        $label.ReadOnly = $native
        $username.ReadOnly = $native
        $notes.ReadOnly = $native
        $vaultSecret.Enabled = !$native
        $vaultSecret.Clear()
        $hint.Visible = [bool]$entry.id
        $hint.Text = if ($native) { 'Сохранено в Hermes. Изменить или показать пароль здесь нельзя.' }
            else { 'Чтобы оставить прежний пароль, не заполняйте поле.' }
        $siteHelp.Text = if ($native) {
            'Этот логин доступен Hermes на указанном сайте. Для переноса выберите полный ZIP и отметьте «Пароли пульта и Hermes». Удаление сотрёт логин из Hermes на этом ПК.'
        } elseif ($entry.saved_origin -and !$entry.origin) {
            'Вход отключён. Проверьте адрес сайта, отметьте разрешение и нажмите «Сохранить». Hermes увидит сайт, название и логин.'
        } else { $siteExample }
        $save.Enabled = !$native
        $remove.Enabled = [bool]$entry.id
        $reveal.Enabled = !$native -and [bool]$entry.id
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
                $display = if ($entry.native_only) { 'Hermes · ' + $entry.label } else { $entry.label }
                Add-Member -InputObject $entry -NotePropertyName displayLabel -NotePropertyValue $display -Force
                $index = $list.Items.Add($entry)
                if ($entry.id -ceq $SelectId) { $list.SelectedIndex = $index }
            }
        } finally { $list.EndUpdate() }
        & $setSelection
        $note.Text = if ($data.native_unavailable) {
            'Логины Hermes недоступны. Показаны только записи пульта. Проверьте доступ к хранилищу Hermes и нажмите «Обновить».'
        } else { $allSources }
        $status.Text = if ($list.Items.Count) { 'Записей в списке — {0}' -f $list.Items.Count } else { 'В списке пока нет записей.' }
    }.GetNewClosure()
    $new.Add_Click({ $list.ClearSelected(); & $setSelection; [void]$label.Focus() }.GetNewClosure())
    $refresh.Add_Click({ & $reload $list.SelectedItem.id }.GetNewClosure())
    $save.Add_Click({
        if ($list.SelectedItem.native_only) { return }
        $id = $list.SelectedItem.id
        if (!$label.Text.Trim() -or (!$id -and !$vaultSecret.Text)) {
            $status.Text = 'Укажите название и пароль или ключ для новой записи.'
            return
        }
        $origin = ''
        if ($allowSite.Checked) {
            if (!$username.Text.Trim()) {
                $status.Text = 'Укажите логин для входа на сайт.'
                [void]$username.Focus()
                return
            }
            $address = $site.Text.Trim()
            if ($address -notmatch '\Ahttps://[A-Za-z0-9.-]+(?::[0-9]{1,5})?/?\z') {
                $status.Text = 'Укажите HTTPS-адрес без пути, например https://example.com.'
                [void]$site.Focus()
                return
            }
            $origin = $address.TrimEnd('/').ToLowerInvariant()
            if ($origin -cne [string]$list.SelectedItem.origin) {
                $consent = 'Разрешить Hermes входить на ' + $origin + '?' + [Environment]::NewLine +
                    'Hermes сохранит отдельную зашифрованную копию на этом ПК. По умолчанию ключ хранится рядом с ней. ' +
                    'Модель увидит название, сайт и логин. Пароль в чат не передаётся.'
                if (!(& $confirm 'Разрешить вход на сайт' $consent)) { return }
            }
        }
        $payload = @{action=$(if ($id) { 'vault-update' } else { 'vault-create' })
            label=$label.Text.Trim();username=$username.Text.Trim();notes=$notes.Text;origin=$origin}
        if ($id) { $payload.id = $id }
        if ($vaultSecret.Text) { $payload.secret = $vaultSecret.Text }
        $data = & $run $payload
        $vaultSecret.Clear()
        if ($data.ok) { & $reload $data.entry.id } else { $status.Text = $data.message }
    }.GetNewClosure())
    $remove.Add_Click({
        $id = $list.SelectedItem.id
        if (!$id) { return }
        $approved = if ($list.SelectedItem.native_only) {
            & $confirm 'Удалить логин из Hermes' ('Удалить «' + $list.SelectedItem.label + '» для ' + $list.SelectedItem.origin + ' из Hermes на этом ПК? ' +
                'Запись удалится целиком, включая ключ двухфакторной проверки, если он был сохранён. Этот ключ не входит в ZIP. Проверьте, что у вас есть другой способ входа.')
        } elseif ($list.SelectedItem.origin) {
            & $confirm 'Удалить запись' 'Удалить выбранную запись из пульта и отозвать связанный логин в Hermes?'
        } else { & $confirm 'Удалить запись' 'Удалить выбранный пароль или ключ из этого хранилища?' }
        if ($approved) {
            $data = & $run @{action='vault-delete';id=$id}
            if ($data.ok) { & $reload '' } else { $status.Text = $data.message }
        }
    }.GetNewClosure())
    $reveal.Add_Click({
        if ($list.SelectedItem.native_only) { return }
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
