#requires -Version 5.1
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$hermesAvailable = $null -ne (Get-Command hermes -ErrorAction SilentlyContinue)
$settingsFile = Join-Path $env:LOCALAPPDATA 'Hermes-TIIT-Panel\projects.json'
$recentProjects = @()
if (Test-Path -LiteralPath $settingsFile -PathType Leaf) {
    try {
        $saved = Get-Content -LiteralPath $settingsFile -Raw | ConvertFrom-Json
        $savedPaths = if ($saved -is [pscustomobject]) { $saved.paths } else { $saved }
        $recentProjects = @(
            $savedPaths | Where-Object {
                $_ -is [string] -and ![string]::IsNullOrWhiteSpace($_) -and
                (Test-Path -LiteralPath $_ -PathType Container)
            }
        )
    } catch {
        Write-Warning 'Не удалось прочитать список последних проектов.'
    }
}

$form = New-Object System.Windows.Forms.Form
$form.Text = 'Hermes TIIT — пульт'
$form.ClientSize = [System.Drawing.Size]::new(664, 584)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedDialog'
$form.MaximizeBox = $false
$form.AutoScaleMode = 'Font'
$form.Font = [System.Drawing.Font]::new('Segoe UI', 10)
$form.BackColor = [System.Drawing.Color]::FromArgb(242, 245, 251)
$form.ForeColor = [System.Drawing.Color]::FromArgb(32, 45, 70)

$banner = New-Object System.Windows.Forms.Panel
$banner.Dock = 'Top'
$banner.Height = 88
$banner.BackColor = [System.Drawing.Color]::FromArgb(24, 35, 65)
$logo = New-Object System.Windows.Forms.PictureBox
$logo.SetBounds(18, 14, 58, 58)
$logo.Add_Paint({
    param($control, $eventArgs)
    $g = $eventArgs.Graphics
    $g.SmoothingMode = 'AntiAlias'
    $size = [Math]::Min($control.Width, $control.Height) - 2
    $rect = [System.Drawing.Rectangle]::new(1, 1, $size, $size)
    $brush = [System.Drawing.Drawing2D.LinearGradientBrush]::new(
        $rect, [System.Drawing.Color]::MediumSlateBlue, [System.Drawing.Color]::DeepSkyBlue, 45.0
    )
    $pen = [System.Drawing.Pen]::new([System.Drawing.Color]::White, [single]($size * 0.075))
    try {
        $g.FillEllipse($brush, $rect)
        $pen.StartCap = $pen.EndCap = 'Round'
        $g.DrawLine($pen, [single]($size * 0.25), [single]($size * 0.36), [single]($size * 0.76), [single]($size * 0.36))
        $g.DrawLine($pen, [single]($size * 0.51), [single]($size * 0.36), [single]($size * 0.51), [single]($size * 0.72))
        $g.DrawLine($pen, [single]($size * 0.25), [single]($size * 0.52), [single]($size * 0.36), [single]($size * 0.52))
        $g.DrawLine($pen, [single]($size * 0.66), [single]($size * 0.52), [single]($size * 0.76), [single]($size * 0.52))
    } finally {
        $pen.Dispose()
        $brush.Dispose()
    }
})
$banner.Controls.Add($logo)
$heading = New-Object System.Windows.Forms.Label
$heading.SetBounds(89, 11, 460, 38)
$heading.Text = 'Hermes TIIT'
$heading.Font = [System.Drawing.Font]::new('Segoe UI Semibold', 19)
$heading.ForeColor = [System.Drawing.Color]::White
$banner.Controls.Add($heading)
$subtitle = New-Object System.Windows.Forms.Label
$subtitle.SetBounds(92, 54, 500, 23)
$subtitle.Text = 'Рабочие проекты, модели и подключения'
$subtitle.ForeColor = [System.Drawing.Color]::LightSteelBlue
$banner.Controls.Add($subtitle)
$form.Controls.Add($banner)

function Add-Label([string]$Text, [int]$Top, [int]$Height) {
    $label = New-Object System.Windows.Forms.Label
    $label.Text = $Text
    $label.SetBounds(20, $Top, 620, $Height)
    $form.Controls.Add($label)
}

function Add-Button([string]$Text, [int]$Left, [int]$Top, [int]$Width, [scriptblock]$Click) {
    $button = New-Object System.Windows.Forms.Button
    $button.Text = $Text
    $button.SetBounds($Left, $Top, $Width, 34)
    $button.FlatStyle = 'Flat'
    $button.BackColor = [System.Drawing.Color]::White
    $button.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(181, 195, 220)
    $button.Add_Click($Click)
    $form.Controls.Add($button)
    return $button
}

function Add-Choice([object[]]$Items, [int]$Left, [int]$Top, [int]$Width) {
    $choice = New-Object System.Windows.Forms.ComboBox
    $choice.DropDownStyle = 'DropDownList'
    $choice.SetBounds($Left, $Top, $Width, 28)
    $choice.DisplayMember = 'Label'
    $choice.Items.AddRange($Items)
    $choice.SelectedIndex = 0
    $form.Controls.Add($choice)
    return $choice
}

function Remember-Project([string]$Path) {
    $paths = @($Path) + @($projectPicker.Items | Where-Object { $_ -ne $Path })
    $paths = @($paths | Select-Object -First 10)
    New-Item -ItemType Directory -Path (Split-Path -Parent $settingsFile) -Force | Out-Null
    ConvertTo-Json -InputObject @{ paths = $paths } | Set-Content -LiteralPath $settingsFile -Encoding UTF8
    $projectPicker.Items.Clear()
    $projectPicker.Items.AddRange($paths)
    $projectPicker.SelectedIndex = 0
}

$pendingChange = @{ Running = $false }
function Start-PanelChange([string[]]$Arguments, [string]$WorkingDirectory) {
    if ($pendingChange.Running) { throw 'Дождитесь сохранения предыдущей настройки.' }
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = Join-Path $PSHOME 'powershell.exe'
    $startInfo.Arguments = $Arguments -join ' '
    $startInfo.WorkingDirectory = $WorkingDirectory
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $process = [System.Diagnostics.Process]::Start($startInfo)
    $output = $process.StandardOutput.ReadToEndAsync()
    $errors = $process.StandardError.ReadToEndAsync()
    $pendingChange.Running = $true
    $panelMessage.Text = 'Сохраняю настройку…'
    $watch = New-Object System.Windows.Forms.Timer
    $watch.Interval = 200
    $watch.Add_Tick({
        if (!$process.HasExited -or !$output.IsCompleted -or !$errors.IsCompleted) { return }
        try {
            if ($process.ExitCode -eq 0) {
                $panelMessage.Text = 'Настройка сохранена.'
            } else {
                $panelMessage.Text = 'Не удалось сохранить настройку.'
                $detail = ($errors.Result + "`n" + $output.Result).Trim()
                if (!$detail) { $detail = 'Hermes завершился с ошибкой.' }
                [void][System.Windows.Forms.MessageBox]::Show($form, $detail, 'Hermes TIIT')
            }
        } finally {
            $pendingChange.Running = $false
            $watch.Stop()
            $watch.Dispose()
            $process.Dispose()
        }
    }.GetNewClosure())
    $watch.Start()
}

function Start-PanelAction([string]$Action, [string[]]$Options = @()) {
    try {
        $workingDirectory = $PSScriptRoot
        $launchArguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File')
        # Windows PowerShell joins ArgumentList; quote the script path before passing the array.
        $launchArguments += ('"{0}"' -f (Join-Path $PSScriptRoot 'setup.ps1'))
        $launchArguments += @('-Action', $Action) + $Options
        if ($Action -in 'SaveModel', 'EnableTool', 'DisableTool') {
            Start-PanelChange $launchArguments $workingDirectory
            return
        }
        $launchArguments += '-Pause'
        if ($Action -eq 'Chat') {
            $projectPath = $projectPicker.Text.Trim()
            if (!$projectPath) { throw 'Сначала выберите папку проекта.' }
            $project = Get-Item -LiteralPath $projectPath -ErrorAction Stop
            if (!$project.PSIsContainer -or $project.PSProvider.Name -ne 'FileSystem') {
                throw 'Выберите папку проекта.'
            }
            $workingDirectory = $project.FullName

            if ($unattended.Checked) {
                $confirmation = [System.Windows.Forms.MessageBox]::Show(
                    $form,
                    'В этом чате Hermes сможет выполнять опасные команды без вопросов в пределах прав вашей учётной записи Windows. Продолжить?',
                    'Запуск без подтверждений',
                    [System.Windows.Forms.MessageBoxButtons]::YesNo,
                    [System.Windows.Forms.MessageBoxIcon]::Warning,
                    [System.Windows.Forms.MessageBoxDefaultButton]::Button2
                )
                if ($confirmation -ne [System.Windows.Forms.DialogResult]::Yes) { return }
                $launchArguments += '-Yolo'
                $unattended.Checked = $false
            }
            Remember-Project $workingDirectory
        }

        Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList $launchArguments -WorkingDirectory $workingDirectory
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show($form, $_.Exception.Message, 'Hermes TIIT')
    }
}

function Show-PanelStatus {
    $dialog = New-Object System.Windows.Forms.Form
    $dialog.Text = 'Hermes TIIT — статусы'
    $dialog.ClientSize = [System.Drawing.Size]::new(760, 500)
    $dialog.MinimumSize = [System.Drawing.Size]::new(620, 360)
    $dialog.StartPosition = 'CenterParent'
    $dialog.Font = $form.Font
    $dialog.BackColor = $form.BackColor
    $details = New-Object System.Windows.Forms.ListView
    $details.View = 'Details'
    $details.FullRowSelect = $true
    $details.GridLines = $true
    $details.HideSelection = $false
    $details.Dock = 'Fill'
    [void]$details.Columns.Add('Показатель', 235)
    [void]$details.Columns.Add('Текущее состояние', 495)
    $toolbar = New-Object System.Windows.Forms.FlowLayoutPanel
    $toolbar.Dock = 'Top'
    $toolbar.Height = 44
    $toolbar.Padding = [System.Windows.Forms.Padding]::new(8, 6, 8, 0)
    $sectionPicker = New-Object System.Windows.Forms.ComboBox
    $sectionPicker.DropDownStyle = 'DropDownList'
    $sectionPicker.Width = 228
    $searchLabel = New-Object System.Windows.Forms.Label
    $searchLabel.Text = 'Поиск:'
    $searchLabel.AutoSize = $true
    $searchLabel.Margin = [System.Windows.Forms.Padding]::new(14, 6, 3, 0)
    $search = New-Object System.Windows.Forms.TextBox
    $search.Width = 215
    $toolbar.Controls.AddRange(@($sectionPicker, $searchLabel, $search))
    $footer = New-Object System.Windows.Forms.FlowLayoutPanel
    $footer.Dock = 'Bottom'
    $footer.Height = 47
    $footer.Padding = [System.Windows.Forms.Padding]::new(8, 6, 8, 0)
    $refresh = New-Object System.Windows.Forms.Button
    $refresh.Text = 'Обновить'
    $refresh.SetBounds(0, 0, 120, 29)
    $message = New-Object System.Windows.Forms.Label
    $message.AutoSize = $true
    $message.Margin = [System.Windows.Forms.Padding]::new(12, 8, 0, 0)
    $footer.Controls.AddRange(@($refresh, $message))
    $progress = New-Object System.Windows.Forms.ProgressBar
    $progress.Dock = 'Top'
    $progress.Style = 'Marquee'
    $progress.Visible = $false

    $statusPath = Join-Path $PSScriptRoot 'status.ps1'
    $convertStatus = ${function:ConvertTo-StatusRows}
    $projectPath = $projectPicker.Text.Trim()
    $pool = [runspacefactory]::CreateRunspacePool(1, 1)
    $pool.Open()
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 200
    $state = @{ Pipeline = $null; Pending = $null; Rows = @() }
    $renderStatus = {
        $category = $sectionPicker.SelectedItem
        $query = $search.Text.Trim()
        $details.BeginUpdate()
        try {
            $details.Items.Clear()
            $details.Groups.Clear()
            $groups = @{}
            foreach ($row in $state.Rows) {
                if ($category -and $category -ne 'Все разделы' -and $row.Section -ne $category) { continue }
                if ($query -and "$($row.Label) $($row.Value)".IndexOf($query, [StringComparison]::CurrentCultureIgnoreCase) -lt 0) { continue }
                if (!$groups.ContainsKey($row.Section)) {
                    $group = [System.Windows.Forms.ListViewGroup]::new($row.Section)
                    [void]$details.Groups.Add($group)
                    $groups[$row.Section] = $group
                }
                $item = [System.Windows.Forms.ListViewItem]::new($row.Label, $groups[$row.Section])
                [void]$item.SubItems.Add($row.Value)
                $item.ToolTipText = $row.Value
                [void]$details.Items.Add($item)
            }
        } finally {
            $details.EndUpdate()
        }
    }.GetNewClosure()
    $details.ShowItemToolTips = $true
    $sectionPicker.Add_SelectedIndexChanged($renderStatus)
    $search.Add_TextChanged($renderStatus)
    $loadStatus = {
        $refresh.Enabled = $false
        $progress.Visible = $true
        $message.Text = 'Читаю текущее состояние профиля tiit…'
        try {
            $state.Pipeline = [powershell]::Create()
            $state.Pipeline.RunspacePool = $pool
            [void]$state.Pipeline.AddCommand($statusPath)
            $state.Pending = $state.Pipeline.BeginInvoke()
            $timer.Start()
        } catch {
            if ($state.Pipeline) { $state.Pipeline.Dispose() }
            $state.Pipeline = $null
            $message.Text = 'Не удалось запустить проверку статусов.'
            $progress.Visible = $false
            $refresh.Enabled = $true
        }
    }.GetNewClosure()
    $timer.Add_Tick({
        if (!$state.Pending -or !$state.Pending.IsCompleted) { return }
        $timer.Stop()
        try {
            $lines = @($state.Pipeline.EndInvoke($state.Pending))
            $selectedSection = $sectionPicker.SelectedItem
            $state.Rows = @(& $convertStatus $lines $projectPath)
            $sectionPicker.Items.Clear()
            [void]$sectionPicker.Items.Add('Все разделы')
            foreach ($section in ($state.Rows.Section | Select-Object -Unique)) {
                [void]$sectionPicker.Items.Add($section)
            }
            $selectedIndex = $sectionPicker.Items.IndexOf([string]$selectedSection)
            $sectionPicker.SelectedIndex = [Math]::Max(0, $selectedIndex)
            & $renderStatus
            $message.Text = 'Обновлено: ' + (Get-Date -Format 'HH:mm:ss')
        } catch {
            $message.Text = 'Не удалось прочитать статусы Hermes.'
        } finally {
            $state.Pipeline.Dispose()
            $state.Pipeline = $null
            $state.Pending = $null
            $progress.Visible = $false
            $refresh.Enabled = $true
        }
    }.GetNewClosure())
    $dialog.Controls.Add($details)
    $dialog.Controls.Add($toolbar)
    $dialog.Controls.Add($progress)
    $dialog.Controls.Add($footer)
    $dialog.Add_Shown($loadStatus)
    $refresh.Add_Click($loadStatus)
    try {
        [void]$dialog.ShowDialog($form)
    } finally {
        $timer.Stop()
        $timer.Dispose()
        try {
            if ($state.Pipeline) {
                try {
                    if ($state.Pending -and !$state.Pending.IsCompleted) { $state.Pipeline.Stop() }
                } finally {
                    $state.Pipeline.Dispose()
                }
            }
        } finally {
            try { $pool.Dispose() } finally { $dialog.Dispose() }
        }
    }
}

function ConvertTo-StatusRows([string[]]$Lines, [string]$Project) {
    $section = 'Профиль'
    if ($Project) {
        [pscustomobject]@{ Section = $section; Label = 'Рабочая папка'; Value = $Project }
    }
    foreach ($line in $Lines) {
        $text = $line.Trim()
        if (!$text) { continue }
        if ($text -cmatch '^[\p{Lu}\s-]+$') {
            $section = $text
        } elseif ($text -match '^([^:]+):\s+(.+)$') {
            [pscustomobject]@{ Section = $section; Label = $Matches[1]; Value = $Matches[2] }
        } else {
            [pscustomobject]@{ Section = $section; Label = 'Сведения'; Value = $text }
        }
    }
}

Add-Label 'РАБОЧИЙ ПРОЕКТ' 104 24
$projectPicker = New-Object System.Windows.Forms.ComboBox
$projectPicker.SetBounds(20, 132, 478, 28)
$projectPicker.DropDownStyle = 'DropDown'
if ($recentProjects.Count) {
    $projectPicker.Items.AddRange($recentProjects)
    $projectPicker.SelectedIndex = 0
}
$form.Controls.Add($projectPicker)

[void](Add-Button 'Выбрать…' 510 128 134 {
    $picker = New-Object System.Windows.Forms.FolderBrowserDialog
    try {
        $selectedPath = $projectPicker.Text.Trim()
        if ($selectedPath -and (Test-Path -LiteralPath $selectedPath -PathType Container)) {
            $picker.SelectedPath = $selectedPath
        }
        if ($picker.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) {
            Remember-Project $picker.SelectedPath
        }
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show($form, $_.Exception.Message, 'Hermes TIIT')
    } finally {
        $picker.Dispose()
    }
})

$form.AcceptButton = Add-Button 'Открыть чат' 20 174 181 { Start-PanelAction 'Chat' }
$form.AcceptButton.BackColor = [System.Drawing.Color]::FromArgb(59, 75, 182)
$form.AcceptButton.ForeColor = [System.Drawing.Color]::White
$unattended = New-Object System.Windows.Forms.CheckBox
$unattended.Text = 'Без подтверждений в этом чате'
$unattended.SetBounds(220, 178, 424, 26)
$form.Controls.Add($unattended)
Add-Label 'Папка задаёт старт чата, но не ограничивает доступ к файлам.' 214 25

Add-Label 'ПРОВАЙДЕР МОДЕЛИ' 251 23
# Список подсказок обновлять вручную; актуальный каталог доступен в мастере Hermes.
$suggestedModels = @{
    'openai-codex' = @('gpt-5.3-codex')
    deepseek = @('deepseek-chat', 'deepseek-reasoner')
    anthropic = @('claude-sonnet-4-6', 'claude-haiku-4-5-20251001')
}
$providers = @(
    [pscustomobject]@{ Value = 'nous'; Label = 'Nous Portal — вход через браузер' }
    [pscustomobject]@{ Value = 'openai-codex'; Label = 'ChatGPT / Codex — вход через браузер' }
    [pscustomobject]@{ Value = 'openrouter'; Label = 'OpenRouter — API-ключ через мастер' }
    [pscustomobject]@{ Value = 'deepseek'; Label = 'DeepSeek — API-ключ через мастер' }
    [pscustomobject]@{ Value = 'anthropic'; Label = 'Anthropic — API-ключ через мастер' }
)
$providerPicker = Add-Choice $providers 20 279 310
$connect = Add-Button 'Войти в браузере' 342 275 130 {
    Start-PanelAction 'Connect' @('-Provider', $providerPicker.SelectedItem.Value)
}
[void](Add-Button 'Мастер Hermes…' 484 275 160 { Start-PanelAction 'Model' })
$modelId = New-Object System.Windows.Forms.ComboBox
$modelId.SetBounds(20, 320, 452, 28)
$modelId.AccessibleName = 'Идентификатор модели'
$form.Controls.Add($modelId)
$modelHint = New-Object System.Windows.Forms.ToolTip
$modelHint.SetToolTip($modelId, 'Выберите предложенную модель или введите её идентификатор.')
$providerPicker.Add_SelectedIndexChanged({
    $modelId.Items.Clear()
    $modelId.Text = ''
    $providerId = $providerPicker.SelectedItem.Value
    $connect.Enabled = $providerId -in 'nous', 'openai-codex'
    if ($providerId -and $suggestedModels.ContainsKey($providerId)) {
        $modelId.Items.AddRange($suggestedModels[$providerId])
    }
})
[void](Add-Button 'Сохранить модель' 484 316 160 {
    $id = $modelId.Text.Trim()
    if ($id -notmatch '^[A-Za-z0-9][A-Za-z0-9._:/@+-]{0,159}$') {
        [void][System.Windows.Forms.MessageBox]::Show($form, 'Выберите модель из списка или введите её идентификатор.', 'Модель Hermes')
        return
    }
    Start-PanelAction 'SaveModel' @('-Provider', $providerPicker.SelectedItem.Value, '-ModelId', $id)
})

Add-Label 'ИНСТРУМЕНТЫ CLI' 370 23
$tools = @(
    [pscustomobject]@{ Value = 'web'; Label = 'Поиск и чтение страниц' }
    [pscustomobject]@{ Value = 'browser'; Label = 'Управление браузером' }
    [pscustomobject]@{ Value = 'file'; Label = 'Работа с файлами' }
    [pscustomobject]@{ Value = 'terminal'; Label = 'Терминал и процессы' }
    [pscustomobject]@{ Value = 'memory'; Label = 'Память' }
)
$toolPicker = Add-Choice $tools 20 398 305
[void](Add-Button 'Включить' 337 394 96 { Start-PanelAction 'EnableTool' @('-Tool', $toolPicker.SelectedItem.Value) })
[void](Add-Button 'Выключить' 445 394 99 { Start-PanelAction 'DisableTool' @('-Tool', $toolPicker.SelectedItem.Value) })
[void](Add-Button 'Все…' 556 394 88 { Start-PanelAction 'Tools' })
[void](Add-Button 'MCP…' 20 449 125 { Start-PanelAction 'Mcp' })
[void](Add-Button 'Мессенджеры…' 157 449 167 { Start-PanelAction 'Gateway' })
[void](Add-Button 'Статусы…' 336 449 136 { Show-PanelStatus })
[void](Add-Button 'Обновить из GitHub' 20 523 192 { Start-PanelAction 'Sync' })
[void](Add-Button 'Очистить список проектов' 224 523 236 {
    try {
        if (Test-Path -LiteralPath $settingsFile -PathType Leaf) {
            Remove-Item -LiteralPath $settingsFile -ErrorAction Stop
        }
        $projectPicker.Items.Clear()
        $projectPicker.Text = ''
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show($form, $_.Exception.Message, 'Hermes TIIT')
    }
})
$panelMessage = New-Object System.Windows.Forms.Label
$panelMessage.SetBounds(20, 559, 620, 23)
$panelMessage.ForeColor = [System.Drawing.Color]::FromArgb(70, 88, 125)
$form.Controls.Add($panelMessage)

if (!$hermesAvailable) {
    $form.Add_Shown({
        [void][System.Windows.Forms.MessageBox]::Show(
            $form,
            'Команда hermes не найдена в PATH. Установите Hermes CLI, добавьте его в PATH и перезапустите пульт.',
            'Hermes TIIT',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning
        )
    })
}

try {
    [void]$form.ShowDialog()
} finally {
    $form.Dispose()
}
