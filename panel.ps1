#requires -Version 5.1
$ErrorActionPreference = 'Stop'
$utf8 = [Text.UTF8Encoding]::new($false)
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class TiitPanelWindow
{
    [DllImport("user32.dll")]
    private static extern bool SetWindowPos(IntPtr window, IntPtr insertAfter,
        int x, int y, int width, int height, uint flags);

    public static void Reveal(IntPtr window)
    {
        const uint ShowWindow = 0x0040;
        const uint NoMove = 0x0002;
        const uint NoSize = 0x0001;
        SetWindowPos(window, IntPtr.Zero, 0, 0, 0, 0, ShowWindow | NoMove | NoSize);
    }
}
'@
[System.Windows.Forms.Application]::EnableVisualStyles()

$hermesAvailable = $null -ne (Get-Command hermes -ErrorAction SilentlyContinue)
$settingsFile = Join-Path $env:LOCALAPPDATA 'Hermes-TIIT-Panel\projects.json'
$modelChoiceFile = Join-Path (Split-Path -Parent $settingsFile) 'model-choice.json'
$modelIdPattern = '^[A-Za-z0-9][A-Za-z0-9._:/@+-]{0,159}$'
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
$form.ClientSize = [System.Drawing.Size]::new(1200, 642)
$form.MinimumSize = [System.Drawing.Size]::new(1100, 650)
$form.StartPosition = 'CenterScreen'
$form.AutoScaleMode = 'Font'
$form.Font = [System.Drawing.Font]::new('Segoe UI', 10)
$form.BackColor = [System.Drawing.Color]::FromArgb(242, 245, 251)
$form.ForeColor = [System.Drawing.Color]::FromArgb(32, 45, 70)
$panelInteraction = @{ UserInteracted = $false }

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
    $button.Add_Click({
        $panelInteraction.UserInteracted = $true
        & $Click
    }.GetNewClosure())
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

function Watch-PanelInteraction([System.Windows.Forms.Control]$Control) {
    $handler = { $panelInteraction.UserInteracted = $true }.GetNewClosure()
    $Control.Add_MouseDown($handler)
    $Control.Add_KeyDown($handler)
    foreach ($child in $Control.Controls) { Watch-PanelInteraction $child }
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

$pendingChange = @{ Running = $false; Process = $null; Watch = $null }
$updateState = @{
    Running = $false
    Process = $null
    Watch = $null
    Output = $null
    Errors = $null
    RestartRequired = $false
    StartupRun = $false
    AutoRestartPending = $false
    ReloadStatus = $false
    InitialCompleted = $false
}
$experienceState = @{
    Running = $false
    Process = $null
    Output = $null
    Errors = $null
    Watch = $null
    StorePath = Join-Path (Split-Path -Parent $settingsFile) 'experience\repo'
    ArchivePath = ''
    Queued = $false
}
$accountState = @{
    Auth = @{ nous = 'Pending'; 'openai-codex' = 'Pending' }
    Selection = $null
    SelectionChecked = $false
    Flow = $null
    Refresh = $null
}

function Start-PanelChange([string[]]$Arguments, [string]$WorkingDirectory) {
    if ($pendingChange.Running) { throw 'Дождитесь сохранения предыдущей настройки.' }
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = Get-PanelPowerShellPath
    $startInfo.Arguments = $Arguments -join ' '
    $startInfo.WorkingDirectory = $WorkingDirectory
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.StandardOutputEncoding = $utf8
    $startInfo.StandardErrorEncoding = $utf8
    $process = [System.Diagnostics.Process]::Start($startInfo)
    $output = $process.StandardOutput.ReadToEndAsync()
    $errors = $process.StandardError.ReadToEndAsync()
    $pendingChange.Running = $true
    $pendingChange.Process = $process
    $panelMessage.Text = 'Сохраняю настройку…'
    $panelHints.SetToolTip($panelMessage, '')
    $watch = New-Object System.Windows.Forms.Timer
    $pendingChange.Watch = $watch
    $watch.Interval = 200
    $watch.Add_Tick({
        if (!$process.HasExited -or !$output.IsCompleted -or !$errors.IsCompleted) { return }
        $watch.Stop()
        try {
            if ($process.ExitCode -eq 0) {
                $panelMessage.Text = 'Настройка сохранена.'
                if ($accountState.Refresh) { & $accountState.Refresh }
            } else {
                $detail = $errors.Result.Trim()
                if (!$detail) { $detail = $output.Result.Trim() }
                if (!$detail) { $detail = 'Hermes завершился с ошибкой.' }
                $panelMessage.Text = ($detail -split '\r?\n', 2)[0]
                $panelHints.SetToolTip($panelMessage, $detail)
            }
        } finally {
            $pendingChange.Running = $false
            $pendingChange.Process = $null
            $pendingChange.Watch = $null
            $watch.Dispose()
            $process.Dispose()
        }
    }.GetNewClosure())
    $watch.Start()
}

function Get-PanelPowerShellPath {
    $name = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh.exe' } else { 'powershell.exe' }
    $candidate = Join-Path $PSHOME $name
    if (!(Test-Path -LiteralPath $candidate -PathType Leaf)) {
        throw "Не найден исполняемый файл PowerShell: $candidate"
    }
    return $candidate
}

function Start-PanelAction([string]$Action, [string[]]$Options = @()) {
    try {
        if ($updateState.Running) { throw 'Дождитесь завершения обновления пульта и профиля Hermes.' }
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

            $id = $modelId.Text.Trim()
            if ($id) {
                if ($id -notmatch $modelIdPattern) { throw 'Проверьте идентификатор модели.' }
                $providerId = $providerPicker.SelectedItem.Value
                if ($accountState.Auth[$providerId] -eq 'SignedOut') {
                    throw 'Сначала войдите в аккаунт выбранного провайдера.'
                }
                $launchArguments += @('-Provider', $providerId, '-ModelId', $id)
            } elseif ($providerPicker.Tag -or !$accountState.Selection.Model) {
                throw 'Сначала выберите модель в пульте или в мастере Hermes.'
            }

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

        $executable = Get-PanelPowerShellPath
        if ($Action -in 'Connect', 'Model') {
            if ($accountState.Flow) { return }
            $accountState.Flow = Start-Process -FilePath $executable -ArgumentList $launchArguments -WorkingDirectory $workingDirectory -PassThru
            Update-AccountControls
            $accountWatch.Start()
        } else {
            Start-Process -FilePath $executable -ArgumentList $launchArguments -WorkingDirectory $workingDirectory
        }
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show($form, $_.Exception.Message, 'Hermes TIIT')
    }
}

function Start-PanelUpdate([switch]$Startup) {
    if ($updateState.Running -or (!$Startup -and !$updateState.InitialCompleted)) { return }
    if ($experienceState.Running) {
        $panelMessage.Text = 'Дождитесь синхронизации опыта перед обновлением.'
        return
    }
    if ($pendingChange.Running -or ($accountState.Flow -and !$accountState.Flow.HasExited)) {
        $panelMessage.Text = 'Завершите текущую настройку Hermes перед обновлением.'
        return
    }
    $updateScript = Join-Path $PSScriptRoot 'update.ps1'
    if (!(Test-Path -LiteralPath $updateScript -PathType Leaf)) {
        $panelMessage.Text = 'Файл update.ps1 не найден.'
        $panelHints.SetToolTip($panelMessage, $updateScript)
        Start-ExperienceSync -Automatic
        if ($updateState.StatusRefresh) { & $updateState.StatusRefresh }
        return
    }
    try {
        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = Get-PanelPowerShellPath
        $startInfo.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $updateScript
        $startInfo.WorkingDirectory = $PSScriptRoot
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $startInfo.StandardOutputEncoding = $utf8
        $startInfo.StandardErrorEncoding = $utf8
        $process = [Diagnostics.Process]::Start($startInfo)
        $updateState.Process = $process
        $updateState.Output = $process.StandardOutput.ReadToEndAsync()
        $updateState.Errors = $process.StandardError.ReadToEndAsync()
        $updateState.Running = $true
        $updateState.StartupRun = [bool]$Startup
        $restartButton.Visible = $false
        $updateButton.Enabled = $false
        $updateButton.Text = 'Обновление…'
        $panelMessage.Text = 'Проверяю обновления…'
        $panelHints.SetToolTip($panelMessage, 'Пульт и профиль Hermes временно недоступны для изменений.')
        $updateState.Watch.Start()
    } catch {
        $updateState.Running = $false
        $updateButton.Enabled = $true
        $updateButton.Text = 'Проверить обновления'
        $panelMessage.Text = 'Не удалось запустить обновление.'
        $panelHints.SetToolTip($panelMessage, $_.Exception.Message)
        Start-ExperienceSync -Automatic
        if ($updateState.StatusRefresh) { & $updateState.StatusRefresh }
    }
}

function Invoke-PendingAutoRestart {
    if (!$updateState.AutoRestartPending) { return $false }
    $updateState.AutoRestartPending = $false
    if ($panelInteraction.UserInteracted -or $pendingChange.Running -or
        ($accountState.Flow -and !$accountState.Flow.HasExited)) { return $false }
    Restart-PanelAfterUpdate
    return $true
}

function Restart-PanelAfterUpdate {
    if ($updateState.Running -or !$updateState.RestartRequired) { return }
    try {
        $executable = Get-PanelPowerShellPath
        $script = Join-Path $PSScriptRoot 'panel.ps1'
        $arguments = '-NoProfile -STA -ExecutionPolicy Bypass -File "{0}"' -f $script
        Start-Process -FilePath $executable -ArgumentList $arguments -WorkingDirectory $PSScriptRoot -WindowStyle Hidden -ErrorAction Stop
        $form.Close()
    } catch {
        $panelMessage.Text = 'Не удалось перезапустить пульт.'
        $panelHints.SetToolTip($panelMessage, $_.Exception.Message)
    }
}

function Update-ExperienceArchiveControl {
    if (!$experienceState.ArchivePath) {
        $experienceState.ArchivePath = Join-Path $experienceState.StorePath 'archives'
    }
    $experienceArchiveButton.Enabled = [bool](Test-Path -LiteralPath $experienceState.ArchivePath -PathType Container -ErrorAction SilentlyContinue)
    $panelHints.SetToolTip($experienceArchiveButton, $(if ($experienceArchiveButton.Enabled) { $experienceState.ArchivePath } else { 'Локальный архив появится после первой синхронизации.' }))
}

function Start-ExperienceSync([switch]$Automatic) {
    if ($updateState.Running) {
        $experienceState.Queued = $true
        $experienceMessage.Text = 'Опыт будет синхронизирован после обновления.'
        return
    }
    if ($experienceState.Running) { return }
    $scriptPath = Join-Path $PSScriptRoot 'experience.ps1'
    if (!(Test-Path -LiteralPath $scriptPath -PathType Leaf)) {
        $experienceMessage.Text = 'Синхронизация опыта пока недоступна.'
        $panelHints.SetToolTip($experienceMessage, $scriptPath)
        Update-ExperienceArchiveControl
        return
    }
    try {
        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = Get-PanelPowerShellPath
        $startInfo.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $scriptPath
        $startInfo.WorkingDirectory = $PSScriptRoot
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $startInfo.StandardOutputEncoding = $utf8
        $startInfo.StandardErrorEncoding = $utf8
        $process = [Diagnostics.Process]::Start($startInfo)
        $experienceState.Process = $process
        $experienceState.Output = $process.StandardOutput.ReadToEndAsync()
        $experienceState.Errors = $process.StandardError.ReadToEndAsync()
        $experienceState.Running = $true
        $experienceState.Queued = $false
        $experienceButton.Enabled = $false
        $experienceMessage.Text = if ($Automatic) { 'Синхронизирую опыт…' } else { 'Проверяю синхронизацию опыта…' }
        $panelHints.SetToolTip($experienceMessage, 'Пульт остаётся доступен; синхронизация выполняется в фоне.')
        Update-ExperienceArchiveControl
        $experienceState.Watch.Start()
    } catch {
        $experienceState.Running = $false
        $experienceButton.Enabled = $true
        $experienceMessage.Text = 'Не удалось запустить синхронизацию опыта.'
        $panelHints.SetToolTip($experienceMessage, $_.Exception.Message)
    }
}

function Open-ExperienceArchive {
    Update-ExperienceArchiveControl
    if (!$experienceArchiveButton.Enabled) { return }
    try {
        Invoke-Item -LiteralPath $experienceState.ArchivePath -ErrorAction Stop
    } catch {
        $experienceMessage.Text = 'Не удалось открыть локальный архив.'
        $panelHints.SetToolTip($experienceMessage, $_.Exception.Message)
    }
}

function Update-AccountControls {
    $providerId = $providerPicker.SelectedItem.Value
    if (!$providerId) { return }
    $auth = $accountState.Auth[$providerId]
    $saved = $auth -eq 'Saved'
    $activeModel = $accountState.Selection
    $connect.Text = if ($saved) { 'Добавить вход…' } else { 'Войти в браузере' }
    $connect.Enabled = !$accountState.Flow -and $auth -in 'Saved', 'SignedOut', 'Guest'
    $modelWizard.Enabled = !$accountState.Flow
    $canInitialize = $saved -and $activeModel.CanInitialize
    $saveModel.Enabled = !$accountState.Flow -and $accountState.SelectionChecked -and
        ($activeModel.Provider -eq $providerId -or $canInitialize) -and $modelId.Text.Trim() -match $modelIdPattern

    $loginStatus = if ($accountState.Flow) { 'Завершите настройку в окне Hermes.' } else {
        switch ($auth) {
            'Pending' { 'Проверяю вход…' }
            'Saved' { 'Вход сохранён. Повторно входить не нужно.' }
            'SignedOut' { 'Вход не настроен.' }
            'Guest' { 'Гостевой доступ. Можно войти в аккаунт.' }
            'Unknown' { 'Не удалось проверить вход. Откройте мастер.' }
            default { 'API-ключ настраивается в мастере.' }
        }
    }
    $modelStatus = if (!$accountState.SelectionChecked) { 'Проверяю модель…' } elseif (!$activeModel) {
        'Модель не удалось проверить.'
    } elseif (!$activeModel.Model) {
        if ($canInitialize) { 'Выберите модель и нажмите «Сохранить модель».' }
        else { 'Модель не выбрана: откройте мастер.' }
    } elseif ($activeModel.Provider -eq $providerId) {
        "Активная модель: $($activeModel.Model)"
    } else {
        "Активная модель: $($activeModel.Model). Для смены провайдера откройте мастер."
    }
    $accountMessage.Text = "$loginStatus  $modelStatus"
    $panelHints.SetToolTip($accountMessage, $accountMessage.Text)
}

function Read-ModelChoice {
    if (Test-Path -LiteralPath $modelChoiceFile -PathType Leaf) {
        try {
            Get-Content -LiteralPath $modelChoiceFile -Encoding UTF8 -Raw | ConvertFrom-Json
        } catch {
            Write-Warning 'Не удалось прочитать последний выбор модели.'
        }
    }
}

function Save-ModelChoice {
    if (!$providerPicker.Tag -or !$providerPicker.SelectedItem) { return }
    $providerId = $providerPicker.SelectedItem.Value
    $id = $modelId.Text.Trim()
    if ($id -notmatch $modelIdPattern) { $id = '' }
    $directory = Split-Path -Parent $modelChoiceFile
    $pendingFile = Join-Path $directory ([guid]::NewGuid().ToString() + '.tmp')
    try {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
        @{ provider = $providerId; model = $id } | ConvertTo-Json | Set-Content -LiteralPath $pendingFile -Encoding UTF8
        if (Test-Path -LiteralPath $modelChoiceFile -PathType Leaf) {
            [IO.File]::Replace($pendingFile, $modelChoiceFile, [NullString]::Value)
        } else {
            [IO.File]::Move($pendingFile, $modelChoiceFile)
        }
    } finally {
        if (Test-Path -LiteralPath $pendingFile -PathType Leaf) {
            Remove-Item -LiteralPath $pendingFile -ErrorAction SilentlyContinue
        }
    }
}

function Add-PanelStatus {
    $pane = New-Object System.Windows.Forms.Panel
    $pane.SetBounds(665, 99, 515, 525)
    $pane.Anchor = 'Top, Bottom, Left, Right'
    $pane.Padding = [System.Windows.Forms.Padding]::new(8)
    $pane.BackColor = [System.Drawing.Color]::White
    $details = New-Object System.Windows.Forms.ListView
    $details.View = 'Details'
    $details.FullRowSelect = $true
    $details.GridLines = $true
    $details.HideSelection = $false
    $details.Dock = 'Fill'
    [void]$details.Columns.Add('Показатель', 193)
    [void]$details.Columns.Add('Текущее состояние', 275)
    $details.Add_Resize({
        param($list)
        $list.Columns[1].Width = [Math]::Max(120, $list.ClientSize.Width - $list.Columns[0].Width - 21)
    })
    $toolbar = New-Object System.Windows.Forms.FlowLayoutPanel
    $toolbar.Dock = 'Top'
    $toolbar.Height = 44
    $toolbar.Padding = [System.Windows.Forms.Padding]::new(8, 6, 8, 0)
    $sectionPicker = New-Object System.Windows.Forms.ComboBox
    $sectionPicker.DropDownStyle = 'DropDownList'
    $sectionPicker.Width = 154
    $searchLabel = New-Object System.Windows.Forms.Label
    $searchLabel.Text = 'Поиск:'
    $searchLabel.AutoSize = $true
    $searchLabel.Margin = [System.Windows.Forms.Padding]::new(14, 6, 3, 0)
    $search = New-Object System.Windows.Forms.TextBox
    $search.Width = 152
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
    $message.Text = 'Ожидание запуска…'
    $footer.Controls.AddRange(@($refresh, $message))
    $progress = New-Object System.Windows.Forms.ProgressBar
    $progress.Dock = 'Top'
    $progress.Style = 'Marquee'
    $progress.Visible = $false

    $folders = New-Object System.Windows.Forms.TableLayoutPanel
    $folders.Dock = 'Bottom'
    $folders.Height = 115
    $folders.ColumnCount = 3
    $folders.RowCount = 4
    for ($column = 0; $column -lt 3; $column++) {
        [void]$folders.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new('Percent', 33.333))
    }
    for ($row = 0; $row -lt 4; $row++) {
        [void]$folders.RowStyles.Add([System.Windows.Forms.RowStyle]::new('Percent', 25))
    }
    $folderHeading = New-Object System.Windows.Forms.Label
    $folderHeading.Text = 'ПАПКИ ПРОФИЛЯ'
    $folderHeading.Dock = 'Fill'
    $folders.Controls.Add($folderHeading, 0, 0)
    $folders.SetColumnSpan($folderHeading, 3)
    $folderLinks = [ordered]@{}
    $folderLabels = [ordered]@{
        Profile = 'Профиль и настройки'
        memories = 'Память'
        sessions = 'Сессии'
        logs = 'Журналы'
        skills = 'Навыки'
        attachments = 'Вложения'
        backups = 'Резервные копии'
        Project = 'Текущий проект'
        Panel = 'Данные пульта'
    }
    $folderIndex = 0
    foreach ($key in $folderLabels.Keys) {
        $link = New-Object System.Windows.Forms.LinkLabel
        $link.Text = $folderLabels[$key]
        $link.Dock = 'Fill'
        $link.AutoEllipsis = $true
        $link.Enabled = $false
        $link.LinkColor = [System.Drawing.Color]::FromArgb(45, 70, 165)
        $link.Add_LinkClicked({
            param($sender)
            $path = [string]$sender.Tag
            try {
                if (!$path -or !(Test-Path -LiteralPath $path -PathType Container)) {
                    $sender.Enabled = $false
                    throw 'Эта папка ещё не создана или уже перемещена.'
                }
                Invoke-Item -LiteralPath $path -ErrorAction Stop
            } catch {
                [void][System.Windows.Forms.MessageBox]::Show($sender.FindForm(), $_.Exception.Message, 'Папки Hermes TIIT')
            }
        })
        $folders.Controls.Add($link, ($folderIndex % 3), (1 + [Math]::Floor($folderIndex / 3)))
        $folderLinks[$key] = $link
        $folderIndex++
    }

    $statusPath = Join-Path $PSScriptRoot 'status.ps1'
    $convertStatus = ${function:ConvertTo-StatusRows}
    $updateAccount = ${function:Update-AccountControls}
    $sections = @('AuthNous', 'AuthCodex', 'ModelSelection', 'Summary', 'Memory', 'Tools', 'Mcp', 'Paths')
    $authProviders = @{ AuthNous = 'nous'; AuthCodex = 'openai-codex' }
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 200
    $state = @{ Pool = $null; Jobs = @{}; Rows = @{}; Profile = ''; Reload = $false }
    $panelDirectory = Split-Path -Parent $settingsFile
    $folderTips = New-Object System.Windows.Forms.ToolTip
    $updateLinks = {
        foreach ($key in $folderLinks.Keys) {
            $path = switch ($key) {
                'Project' { $projectPicker.Text.Trim() }
                'Panel' { $panelDirectory }
                'Profile' { $state.Profile }
                default {
                    if ($state.Profile) { Join-Path $state.Profile $key }
                }
            }
            $link = $folderLinks[$key]
            $link.Tag = $path
            $link.Enabled = [bool]($path -and (Test-Path -LiteralPath $path -PathType Container -ErrorAction SilentlyContinue))
            $hint = if ($link.Enabled) { $path } elseif ($path) { "Папка ещё не создана: $path" } else { 'Путь пока недоступен.' }
            $folderTips.SetToolTip($link, $hint)
        }
    }.GetNewClosure()
    $renderStatus = {
        $category = $sectionPicker.SelectedItem
        $query = $search.Text.Trim()
        $details.BeginUpdate()
        try {
            $details.Items.Clear()
            $details.Groups.Clear()
            $groups = @{}
            $projectRows = @(& $convertStatus @() ($projectPicker.Text.Trim()))
            $statusRows = @(foreach ($section in $sections) { $state.Rows[$section] })
            foreach ($row in ($projectRows + $statusRows)) {
                if (!$row) { continue }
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
    $projectPicker.Add_TextChanged({
        & $updateLinks
        & $renderStatus
    }.GetNewClosure())
    $sectionNames = @{ Summary = 'МОДЕЛЬ И ПОДКЛЮЧЕНИЯ'; Memory = 'ПАМЯТЬ'; Tools = 'ИНСТРУМЕНТЫ'; Mcp = 'MCP-СЕРВЕРЫ' }
    $loadStatus = {
        if ($updateState.Running) { $updateState.ReloadStatus = $true; return }
        if ($state.Jobs.Count) { $state.Reload = $true; return }
        if ($updateButton) { $updateButton.Enabled = $false }
        $refresh.Enabled = $false
        if (!$hermesAvailable) {
            $message.Text = 'Hermes не найден в PATH.'
            $accountState.Auth.nous = 'Unknown'
            $accountState.Auth['openai-codex'] = 'Unknown'
            $accountState.SelectionChecked = $true
            & $updateAccount
            $updateState.InitialCompleted = $true
            if ($updateButton) { $updateButton.Enabled = $true }
            $restartButton.Visible = $updateState.RestartRequired
            if (Invoke-PendingAutoRestart) { return }
            return
        }
        $progress.Visible = $true
        $message.Text = 'Читаю текущее состояние профиля tiit…'
        try {
            if (!$state.Pool) {
                $pool = [runspacefactory]::CreateRunspacePool(1, 5)
                try { $pool.Open() } catch { $pool.Dispose(); throw }
                $state.Pool = $pool
            }
            foreach ($section in $sections) {
                $pipeline = [powershell]::Create()
                try {
                    $pipeline.RunspacePool = $state.Pool
                    [void]$pipeline.AddCommand($statusPath).AddParameter('Section', $section)
                    $state.Jobs[$section] = @{ Pipeline = $pipeline; Pending = $pipeline.BeginInvoke() }
                } catch {
                    $pipeline.Dispose()
                    if ($authProviders.ContainsKey($section)) {
                        $accountState.Auth[$authProviders[$section]] = 'Unknown'
                    } elseif ($section -eq 'ModelSelection') {
                        $accountState.Selection = $null
                        $accountState.SelectionChecked = $true
                    } elseif ($section -ne 'Paths') {
                        $state.Rows[$section] = @(& $convertStatus @($sectionNames[$section], 'Недоступно') '')
                    }
                }
            }
            & $updateAccount
            if ($state.Jobs.Count) {
                $timer.Start()
            } else {
                throw 'Не удалось запустить ни одной проверки.'
            }
        } catch {
            $message.Text = 'Не удалось запустить проверку статусов.'
            $progress.Visible = $false
            $refresh.Enabled = $true
            $updateState.InitialCompleted = $true
            if ($updateButton) { $updateButton.Enabled = $true; $updateButton.Text = 'Проверить обновления' }
            $restartButton.Visible = $updateState.RestartRequired
        }
    }.GetNewClosure()
    $accountState.Refresh = $loadStatus
    $timer.Add_Tick({
        $changed = $false
        foreach ($section in @($state.Jobs.Keys)) {
            $job = $state.Jobs[$section]
            if (!$job.Pending.IsCompleted) { continue }
            try {
                $lines = @($job.Pipeline.EndInvoke($job.Pending))
                if ($section -eq 'Paths') {
                    $state.Profile = [string]($lines | Select-Object -First 1)
                    & $updateLinks
                } elseif ($authProviders.ContainsKey($section)) {
                    $authResult = [string]$lines[0]
                    $accountState.Auth[$authProviders[$section]] = if ($authResult) { $authResult } else { 'Unknown' }
                    & $updateAccount
                } elseif ($section -eq 'ModelSelection') {
                    $firstLoad = !$accountState.SelectionChecked
                    $accountState.Selection = $lines | Select-Object -First 1
                    $accountState.SelectionChecked = $true
                    if ($firstLoad -and !$providerPicker.Tag -and $accountState.Selection.Provider) {
                        for ($i = 0; $i -lt $providerPicker.Items.Count; $i++) {
                            if ($providerPicker.Items[$i].Value -eq $accountState.Selection.Provider) {
                                $providerPicker.SelectedIndex = $i
                                break
                            }
                        }
                    }
                    if ($accountState.Selection.Model -and $accountState.Selection.Provider -eq $providerPicker.SelectedItem.Value -and !$modelId.Text) {
                        $modelId.Text = $accountState.Selection.Model
                    }
                    & $updateAccount
                } else {
                    $state.Rows[$section] = @(& $convertStatus $lines '')
                    $changed = $true
                }
            } catch {
                if ($section -eq 'Paths') {
                    $state.Profile = ''
                    & $updateLinks
                } elseif ($authProviders.ContainsKey($section)) {
                    $accountState.Auth[$authProviders[$section]] = 'Unknown'
                    & $updateAccount
                } elseif ($section -eq 'ModelSelection') {
                    $accountState.Selection = $null
                    $accountState.SelectionChecked = $true
                    & $updateAccount
                } else {
                    $state.Rows[$section] = @(& $convertStatus @($sectionNames[$section], 'Недоступно') '')
                    $changed = $true
                }
            } finally {
                $job.Pipeline.Dispose()
                $state.Jobs.Remove($section)
            }
        }
        if ($changed) {
            $selection = [string]$sectionPicker.SelectedItem
            $sectionPicker.BeginUpdate()
            try {
                $sectionPicker.Items.Clear()
                [void]$sectionPicker.Items.Add('Все разделы')
                $names = foreach ($section in $sections) { $state.Rows[$section].Section }
                foreach ($name in ($names | Where-Object { $_ } | Select-Object -Unique)) {
                    [void]$sectionPicker.Items.Add($name)
                }
                $sectionPicker.SelectedIndex = [Math]::Max(0, $sectionPicker.Items.IndexOf($selection))
            } finally {
                $sectionPicker.EndUpdate()
            }
            & $renderStatus
        }
        if (!$state.Jobs.Count) {
            $timer.Stop()
            $progress.Visible = $false
            $refresh.Enabled = $true
            $message.Text = 'Обновлено: ' + (Get-Date -Format 'HH:mm:ss')
            $updateState.InitialCompleted = $true
            $updateState.ReloadStatus = $false
            if ($updateButton) { $updateButton.Enabled = $true; $updateButton.Text = 'Проверить обновления' }
            $restartButton.Visible = $updateState.RestartRequired
            if ($state.Reload) {
                $state.Reload = $false
                & $loadStatus
                return
            }
            if (Invoke-PendingAutoRestart) { return }
        }
    }.GetNewClosure())
    $title = New-Object System.Windows.Forms.Label
    $title.Text = 'СТАТУСЫ HERMES'
    $title.Height = 25
    $title.Dock = 'Top'
    $pane.Controls.Add($details)
    $pane.Controls.Add($folders)
    $pane.Controls.Add($footer)
    $pane.Controls.Add($progress)
    $pane.Controls.Add($toolbar)
    $pane.Controls.Add($title)
    $form.Controls.Add($pane)
    $updateState.StatusRefresh = $loadStatus
    $refresh.Add_Click($loadStatus)
    & $updateLinks
    & $renderStatus
    $form.Add_FormClosed({
        $timer.Stop()
        $timer.Dispose()
        try {
            foreach ($job in $state.Jobs.Values) {
                try {
                    if (!$job.Pending.IsCompleted) { $job.Pipeline.Stop() }
                } catch {
                    Write-Verbose 'Не удалось остановить запрос статуса.'
                } finally {
                    $job.Pipeline.Dispose()
                }
            }
        } finally {
            if ($state.Pool) { $state.Pool.Dispose() }
            $folderTips.Dispose()
        }
    }.GetNewClosure())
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
$projectPicker.Add_TextUpdate({ $panelInteraction.UserInteracted = $true })
$projectPicker.Add_SelectionChangeCommitted({ $panelInteraction.UserInteracted = $true })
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
    # Офлайн-список DEFAULT_CODEX_MODELS из Hermes 0.23.4; доступность зависит от подписки.
    'openai-codex' = @(
        'gpt-6-sol', 'gpt-6-luna',
        'gpt-5.6-sol', 'gpt-5.6-terra', 'gpt-5.6-luna',
        'gpt-5.5', 'gpt-5.4-mini', 'gpt-5.4', 'gpt-5.3-codex-spark'
    )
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
    $providerId = $providerPicker.SelectedItem.Value
    if ($accountState.Auth[$providerId] -eq 'Saved') {
        $confirm = [System.Windows.Forms.MessageBox]::Show(
            $form,
            'Вход уже сохранён. Продолжайте только для добавления другого аккаунта. Повторный вход в тот же аккаунт может заменить предыдущую авторизацию.',
            'Добавить аккаунт',
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Question,
            [System.Windows.Forms.MessageBoxDefaultButton]::Button2
        )
        if ($confirm -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    }
    Start-PanelAction 'Connect' @('-Provider', $providerId)
}
$modelWizard = Add-Button 'Мастер Hermes…' 484 275 160 { Start-PanelAction 'Model' }
$modelId = New-Object System.Windows.Forms.ComboBox
$modelId.SetBounds(20, 320, 452, 28)
$modelId.AccessibleName = 'Идентификатор модели'
$form.Controls.Add($modelId)
$modelHint = New-Object System.Windows.Forms.ToolTip
$modelHint.SetToolTip($modelId, 'Выберите модель или введите её идентификатор. Список для вашего аккаунта доступен в мастере Hermes.')
$providerPicker.Add_SelectionChangeCommitted({ $providerPicker.Tag = $true; $panelInteraction.UserInteracted = $true })
$modelId.Add_SelectionChangeCommitted({ $providerPicker.Tag = $true; $panelInteraction.UserInteracted = $true })
$modelId.Add_TextUpdate({ $providerPicker.Tag = $true; $panelInteraction.UserInteracted = $true })
$providerPicker.Add_SelectedIndexChanged({
    $modelId.Items.Clear()
    $modelId.Text = ''
    $providerId = $providerPicker.SelectedItem.Value
    if ($providerId -and $suggestedModels.ContainsKey($providerId)) {
        $modelId.Items.AddRange($suggestedModels[$providerId])
    }
    if ($accountState.Selection.Provider -eq $providerId) {
        $modelId.Text = $accountState.Selection.Model
    }
    Update-AccountControls
})
$saveModel = Add-Button 'Сохранить модель' 484 316 160 {
    $id = $modelId.Text.Trim()
    if ($id -notmatch $modelIdPattern) {
        [void][System.Windows.Forms.MessageBox]::Show($form, 'Выберите модель из списка или введите её идентификатор.', 'Модель Hermes')
        return
    }
    Start-PanelAction 'SaveModel' @('-Provider', $providerPicker.SelectedItem.Value, '-ModelId', $id)
}
$accountMessage = New-Object System.Windows.Forms.Label
$accountMessage.SetBounds(20, 352, 620, 40)
$accountMessage.ForeColor = [System.Drawing.Color]::FromArgb(70, 88, 125)
$form.Controls.Add($accountMessage)
$accountWatch = New-Object System.Windows.Forms.Timer
$accountWatch.Interval = 300
$accountWatch.Add_Tick({
    if (!$accountState.Flow -or !$accountState.Flow.HasExited) { return }
    $accountWatch.Stop()
    $accountState.Flow.Dispose()
    $accountState.Flow = $null
    if ($accountState.Refresh) { & $accountState.Refresh }
    Update-AccountControls
})

$form.Add_FormClosing({
    $accountWatch.Stop()
    if ($experienceState.Watch) {
        $experienceState.Watch.Stop()
        $experienceState.Watch.Dispose()
        $experienceState.Watch = $null
    }
    if ($updateState.Watch) {
        $updateState.Watch.Stop()
        $updateState.Watch.Dispose()
        $updateState.Watch = $null
    }
    if ($pendingChange.Watch) {
        $pendingChange.Watch.Stop()
        $pendingChange.Watch.Dispose()
        $pendingChange.Watch = $null
    }
})

Add-Label 'ИНСТРУМЕНТЫ CLI' 396 23
$tools = @(
    [pscustomobject]@{ Value = 'web'; Label = 'Поиск и чтение страниц' }
    [pscustomobject]@{ Value = 'browser'; Label = 'Управление браузером' }
    [pscustomobject]@{ Value = 'file'; Label = 'Работа с файлами' }
    [pscustomobject]@{ Value = 'terminal'; Label = 'Терминал и процессы' }
    [pscustomobject]@{ Value = 'memory'; Label = 'Память' }
)
$toolPicker = Add-Choice $tools 20 424 305
[void](Add-Button 'Включить' 337 420 96 { Start-PanelAction 'EnableTool' @('-Tool', $toolPicker.SelectedItem.Value) })
[void](Add-Button 'Выключить' 445 420 99 { Start-PanelAction 'DisableTool' @('-Tool', $toolPicker.SelectedItem.Value) })
[void](Add-Button 'Все…' 556 420 88 { Start-PanelAction 'Tools' })
[void](Add-Button 'MCP…' 20 475 125 { Start-PanelAction 'Mcp' })
[void](Add-Button 'Мессенджеры…' 157 475 167 { Start-PanelAction 'Gateway' })
$restartButton = Add-Button 'Перезапустить пульт' 20 510 192 { Restart-PanelAfterUpdate }
$restartButton.Visible = $false
$experienceButton = Add-Button 'Синхронизировать опыт' 224 510 200 { Start-ExperienceSync }
$experienceArchiveButton = Add-Button 'Открыть архив' 436 510 208 { Open-ExperienceArchive }
$experienceArchiveButton.Enabled = $false
$updateButton = Add-Button 'Проверить обновления' 20 549 192 { Start-PanelUpdate }
$updateButton.Enabled = $false
[void](Add-Button 'Очистить список проектов' 224 549 236 {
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
$panelMessage.SetBounds(20, 585, 620, 23)
$panelMessage.AutoEllipsis = $true
$panelMessage.ForeColor = [System.Drawing.Color]::FromArgb(70, 88, 125)
$experienceMessage = New-Object System.Windows.Forms.Label
$experienceMessage.SetBounds(20, 611, 620, 23)
$experienceMessage.AutoEllipsis = $true
$experienceMessage.ForeColor = [System.Drawing.Color]::FromArgb(70, 88, 125)
$panelHints = New-Object System.Windows.Forms.ToolTip
$form.Controls.AddRange(@($panelMessage, $experienceMessage))
$updateState.Watch = New-Object System.Windows.Forms.Timer
$updateState.Watch.Interval = 250
$updateState.Watch.Add_Tick({
    $process = $updateState.Process
    if (!$process -or !$process.HasExited -or !$updateState.Output.IsCompleted -or !$updateState.Errors.IsCompleted) { return }
    $updateState.Watch.Stop()
    $response = $null
    $detail = ''
    try {
        $raw = $updateState.Output.Result.Trim()
        $stderr = $updateState.Errors.Result.Trim()
        if ($raw) { $response = ConvertFrom-Json -InputObject $raw -ErrorAction Stop }
        if ($process.ExitCode -eq 0 -and $response -and $response.ok) {
            $detail = [string]$response.message
            if (!$detail) { $detail = 'Пульт и профиль Hermes проверены.' }
            $updateState.RestartRequired = $updateState.RestartRequired -or [bool]$response.restartRequired
            $panelMessage.Text = $detail
            $panelHints.SetToolTip($panelMessage, $(if ($response.revision) { "Ревизия: $($response.revision)" } else { $detail }))
            $restartButton.Visible = $false
            $updateState.AutoRestartPending = $updateState.StartupRun -and $updateState.RestartRequired -and !$panelInteraction.UserInteracted
        } else {
            if ($response -and $response.message) { $detail = [string]$response.message }
            if ($stderr) { $detail = (@($detail, $stderr) | Where-Object { $_ }) -join "`r`n" }
            if (!$detail) { $detail = 'Обновление не завершено. Проверьте подключение и состояние клона.' }
            $panelMessage.Text = ($detail -split '\r?\n', 2)[0]
            $panelHints.SetToolTip($panelMessage, $detail)
            $updateState.RestartRequired = $updateState.RestartRequired -or [bool]($response -and $response.restartRequired)
            $restartButton.Visible = $false
            $updateState.AutoRestartPending = $false
        }
    } catch {
        $detail = $_.Exception.Message
        if ($updateState.Errors -and $updateState.Errors.IsCompleted -and $updateState.Errors.Result.Trim()) {
            $detail += "`r`n" + $updateState.Errors.Result.Trim()
        }
        $panelMessage.Text = 'Не удалось прочитать результат обновления.'
        $panelHints.SetToolTip($panelMessage, $detail)
        $updateState.AutoRestartPending = $false
        $restartButton.Visible = $false
    } finally {
        $updateState.Running = $false
        $updateState.Process = $null
        $updateState.Output = $null
        $updateState.Errors = $null
        $process.Dispose()
        $updateButton.Text = 'Проверить обновления'
        Start-ExperienceSync -Automatic
        if ($updateState.StatusRefresh) { & $updateState.StatusRefresh }
    }
})
$experienceState.Watch = New-Object System.Windows.Forms.Timer
$experienceState.Watch.Interval = 250
$experienceState.Watch.Add_Tick({
    $process = $experienceState.Process
    if (!$process -or !$process.HasExited -or !$experienceState.Output.IsCompleted -or !$experienceState.Errors.IsCompleted) { return }
    $experienceState.Watch.Stop()
    $response = $null
    $detail = ''
    try {
        $raw = $experienceState.Output.Result.Trim()
        $stderr = $experienceState.Errors.Result.Trim()
        if ($raw) { $response = ConvertFrom-Json -InputObject $raw -ErrorAction Stop }
        if ($process.ExitCode -eq 0 -and $response -and $response.ok) {
            $detail = [string]$response.message
            if (!$detail) { $detail = 'Синхронизация завершена.' }
            $experienceMessage.Text = $detail
            $panelHints.SetToolTip($experienceMessage, $detail)
        } else {
            if ($response -and $response.message) { $detail = [string]$response.message }
            if ($stderr) { $detail = (@($detail, $stderr) | Where-Object { $_ }) -join "`r`n" }
            if (!$detail) { $detail = 'Не удалось синхронизировать опыт.' }
            $experienceMessage.Text = ($detail -split '\r?\n', 2)[0]
            $panelHints.SetToolTip($experienceMessage, $detail)
        }
    } catch {
        $detail = $_.Exception.Message
        if ($experienceState.Errors -and $experienceState.Errors.IsCompleted -and $experienceState.Errors.Result.Trim()) {
            $detail += "`r`n" + $experienceState.Errors.Result.Trim()
        }
        $experienceMessage.Text = 'Не удалось прочитать результат синхронизации.'
        $panelHints.SetToolTip($experienceMessage, $detail)
    } finally {
        $experienceState.Running = $false
        $experienceState.Process = $null
        $experienceState.Output = $null
        $experienceState.Errors = $null
        $process.Dispose()
        $experienceButton.Enabled = !$updateState.Running
        Update-ExperienceArchiveControl
    }
})
Update-ExperienceArchiveControl
$lastChoice = Read-ModelChoice
if ($lastChoice) {
    for ($i = 0; $i -lt $providerPicker.Items.Count; $i++) {
        if ($providerPicker.Items[$i].Value -eq $lastChoice.provider) {
            $providerPicker.Tag = $true
            $providerPicker.SelectedIndex = $i
            if ([string]$lastChoice.model -match $modelIdPattern) { $modelId.Text = $lastChoice.model }
            break
        }
    }
}
$modelId.Add_TextChanged({ Update-AccountControls })
Update-AccountControls
Add-PanelStatus
foreach ($control in $form.Controls) { Watch-PanelInteraction $control }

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
    $form.Add_Shown({
        # A hidden launcher can hide the first native window even when WinForms reports Visible.
        [void]$form.BeginInvoke([Action]{
            [TiitPanelWindow]::Reveal($form.Handle)
            $form.Activate()
        })
        Start-PanelUpdate -Startup
    })
    [void]$form.ShowDialog()
} finally {
    try { Save-ModelChoice } catch { Write-Warning 'Не удалось сохранить последний выбор модели.' }
    $accountWatch.Stop()
    $accountWatch.Dispose()
    if ($accountState.Flow) { $accountState.Flow.Dispose() }
    $modelHint.Dispose()
    $panelHints.Dispose()
    $form.Dispose()
}
