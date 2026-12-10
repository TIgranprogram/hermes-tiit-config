$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$settingsFile = Join-Path $env:LOCALAPPDATA 'Hermes-TIIT-Panel\projects.json'
$recentProjects = @()
if (Test-Path -LiteralPath $settingsFile -PathType Leaf) {
    try {
        $recentProjects = @(
            Get-Content -LiteralPath $settingsFile -Raw | ConvertFrom-Json |
                Where-Object {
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
$form.ClientSize = [System.Drawing.Size]::new(548, 337)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedDialog'
$form.MaximizeBox = $false
$form.AutoScaleMode = 'Font'
$form.Font = [System.Drawing.Font]::new('Segoe UI', 10)

function Add-Label([string]$Text, [int]$Top, [int]$Height) {
    $label = New-Object System.Windows.Forms.Label
    $label.Text = $Text
    $label.SetBounds(18, $Top, 510, $Height)
    $form.Controls.Add($label)
}

function Add-Button([string]$Text, [int]$Left, [int]$Top, [int]$Width, [scriptblock]$Click) {
    $button = New-Object System.Windows.Forms.Button
    $button.Text = $Text
    $button.SetBounds($Left, $Top, $Width, 34)
    $button.Add_Click($Click)
    $form.Controls.Add($button)
    return $button
}

function Remember-Project([string]$Path) {
    $paths = @($Path) + @($projectPicker.Items | Where-Object { $_ -ne $Path })
    $paths = @($paths | Select-Object -First 10)
    New-Item -ItemType Directory -Path (Split-Path -Parent $settingsFile) -Force | Out-Null
    ConvertTo-Json -InputObject $paths | Set-Content -LiteralPath $settingsFile -Encoding UTF8
    $projectPicker.Items.Clear()
    $projectPicker.Items.AddRange($paths)
    $projectPicker.SelectedIndex = 0
}

function Start-PanelAction([string]$Action) {
    try {
        $workingDirectory = $PSScriptRoot
        $options = ''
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
                $options = ' -Yolo'
                $unattended.Checked = $false
            }
            Remember-Project $workingDirectory
        }

        $script = Join-Path $PSScriptRoot 'setup.ps1'
        $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Action {1} -Pause{2}' -f $script, $Action, $options
        Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList $arguments -WorkingDirectory $workingDirectory
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show($form, $_.Exception.Message, 'Hermes TIIT')
    }
}

function Show-PanelStatus {
    $dialog = New-Object System.Windows.Forms.Form
    $dialog.Text = 'Hermes TIIT — статусы'
    $dialog.ClientSize = [System.Drawing.Size]::new(660, 480)
    $dialog.StartPosition = 'CenterParent'
    $dialog.Font = $form.Font
    $details = New-Object System.Windows.Forms.TextBox
    $details.Multiline = $true
    $details.ReadOnly = $true
    $details.ScrollBars = 'Vertical'
    $details.Dock = 'Fill'
    $refresh = New-Object System.Windows.Forms.Button
    $refresh.Text = 'Обновить статусы'
    $refresh.Height = 36
    $refresh.Dock = 'Bottom'

    $loadStatus = {
        $refresh.Enabled = $false
        $details.Text = 'Читаю текущее состояние профиля tiit…'
        $details.Refresh()
        try {
            $sections = @(& (Join-Path $PSScriptRoot 'status.ps1'))
            $projectPath = $projectPicker.Text.Trim()
            if ($projectPath) { $sections = @("Рабочая папка: $projectPath", '') + $sections }
            $details.Text = $sections -join "`r`n"
            $details.Select(0, 0)
        } catch {
            $details.Text = 'Не удалось прочитать статусы Hermes. Проверьте, что Hermes установлен и доступен в PATH.'
        } finally {
            $refresh.Enabled = $true
        }
    }
    $dialog.Controls.Add($details)
    $dialog.Controls.Add($refresh)
    $dialog.Add_Shown($loadStatus)
    $refresh.Add_Click($loadStatus)
    try {
        [void]$dialog.ShowDialog($form)
    } finally {
        $dialog.Dispose()
    }
}

Add-Label 'Рабочая папка проекта' 16 24
$projectPicker = New-Object System.Windows.Forms.ComboBox
$projectPicker.SetBounds(18, 46, 392, 28)
$projectPicker.DropDownStyle = 'DropDown'
if ($recentProjects.Count) {
    $projectPicker.Items.AddRange($recentProjects)
    $projectPicker.SelectedIndex = 0
}
$form.Controls.Add($projectPicker)

[void](Add-Button 'Выбрать…' 422 42 106 {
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

$form.AcceptButton = Add-Button 'Открыть чат' 18 86 166 { Start-PanelAction 'Chat' }
$unattended = New-Object System.Windows.Forms.CheckBox
$unattended.Text = 'Без подтверждений в этом чате'
$unattended.SetBounds(202, 89, 326, 26)
$form.Controls.Add($unattended)
Add-Label 'Папка задаёт старт чата, но не ограничивает доступ к файлам.' 129 25

Add-Label 'Подключения и обслуживание' 167 23
[void](Add-Button 'Войти в Nous через браузер' 18 196 247 { Start-PanelAction 'Nous' })
[void](Add-Button 'Другие модели…' 277 196 251 { Start-PanelAction 'Model' })
[void](Add-Button 'Инструменты' 18 243 163 { Start-PanelAction 'Tools' })
[void](Add-Button 'MCP' 193 243 162 { Start-PanelAction 'Mcp' })
[void](Add-Button 'Мессенджеры' 367 243 161 { Start-PanelAction 'Gateway' })
[void](Add-Button 'Обновить из GitHub' 18 288 190 { Start-PanelAction 'Sync' })
[void](Add-Button 'Статусы' 220 288 135 { Show-PanelStatus })

try {
    [void]$form.ShowDialog()
} finally {
    $form.Dispose()
}
