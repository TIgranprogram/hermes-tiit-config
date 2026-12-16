#requires -Version 5.1
$ErrorActionPreference = 'Stop'
$utf8 = [Text.UTF8Encoding]::new($false)
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class TiitPanelWindow
{
    [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    public static extern int SetCurrentProcessExplicitAppUserModelID(string appId);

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

public static class TiitProjectFolderDialog
{
    [ComImport, Guid("DC1C5A9C-E88A-4DDE-A5A1-60F82A20AEF7")]
    private class FileOpenDialog { }

    [ComImport, Guid("42F85136-DB7E-439C-85F1-E4075D135FC8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IFileDialog
    {
        // Keep the native vtable order, including slots the panel does not call.
        [PreserveSig] int Show(IntPtr owner);
        void SetFileTypes();
        void SetFileTypeIndex();
        void GetFileTypeIndex();
        void Advise();
        void Unadvise();
        void SetOptions(uint options);
        void GetOptions(out uint options);
        void SetDefaultFolder(IShellItem item);
        void SetFolder(IShellItem item);
        void GetFolder();
        void GetCurrentSelection();
        void SetFileName();
        void GetFileName();
        void SetTitle([MarshalAs(UnmanagedType.LPWStr)] string title);
        void SetOkButtonLabel([MarshalAs(UnmanagedType.LPWStr)] string label);
        void SetFileNameLabel();
        void GetResult(out IShellItem item);
    }

    [ComImport, Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IShellItem
    {
        void BindToHandler();
        void GetParent();
        void GetDisplayName(uint displayNameType, out IntPtr name);
    }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int SHCreateItemFromParsingName(string path, IntPtr context,
        ref Guid interfaceId, out IShellItem item);

    public static string Pick(IntPtr owner, string initialPath, string title, string acceptLabel)
    {
        const uint pickFolders = 0x20, forceFileSystem = 0x40, noChangeDirectory = 0x8, pathMustExist = 0x800;
        const uint fileSystemPath = 0x80058000;
        const int cancelled = unchecked((int)0x800704C7);
        var dialog = (IFileDialog)new FileOpenDialog();
        IShellItem initialFolder = null;
        IShellItem result = null;
        try
        {
            uint options;
            dialog.GetOptions(out options);
            dialog.SetOptions(options | pickFolders | forceFileSystem | noChangeDirectory | pathMustExist);
            dialog.SetTitle(title);
            dialog.SetOkButtonLabel(acceptLabel);
            if (!String.IsNullOrEmpty(initialPath))
            {
                Guid itemId = typeof(IShellItem).GUID;
                if (SHCreateItemFromParsingName(initialPath, IntPtr.Zero, ref itemId, out initialFolder) >= 0)
                    dialog.SetFolder(initialFolder);
            }
            int status = dialog.Show(owner);
            if (status == cancelled) return null;
            Marshal.ThrowExceptionForHR(status);
            dialog.GetResult(out result);
            IntPtr name;
            result.GetDisplayName(fileSystemPath, out name);
            try { return Marshal.PtrToStringUni(name); }
            finally { Marshal.FreeCoTaskMem(name); }
        }
        finally
        {
            if (result != null) Marshal.ReleaseComObject(result);
            if (initialFolder != null) Marshal.ReleaseComObject(initialFolder);
            Marshal.ReleaseComObject(dialog);
        }
    }
}
'@
[Runtime.InteropServices.Marshal]::ThrowExceptionForHR(
    [TiitPanelWindow]::SetCurrentProcessExplicitAppUserModelID('TIIT.Hermes.Panel'))
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$localAppData = $env:LOCALAPPDATA
if ([string]::IsNullOrWhiteSpace($localAppData)) {
    $localAppData = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
}
if ([string]::IsNullOrWhiteSpace($localAppData)) {
    throw 'Windows не сообщил путь к локальным данным пользователя.'
}
$env:LOCALAPPDATA = $localAppData
$settingsFile = Join-Path $localAppData 'Hermes-TIIT-Panel\projects.json'
$modelChoiceFile = Join-Path (Split-Path -Parent $settingsFile) 'model-choice.json'
$panelScriptPath = [IO.Path]::GetFullPath($PSCommandPath)
$panelDirectory = Split-Path -Parent $panelScriptPath
. (Join-Path $panelDirectory 'runtime.ps1')
Initialize-TiitProcessEnvironment
$panelEnvironment = @{ HermesAvailable = $null -ne (Get-Command hermes -CommandType Application -ErrorAction SilentlyContinue) }
$setupScriptPath = Join-Path $panelDirectory 'setup.ps1'
$prepareScriptPath = Join-Path $panelDirectory 'prepare.ps1'
$accountsScriptPath = Join-Path $panelDirectory 'accounts.ps1'
$updateScriptPath = Join-Path $panelDirectory 'update.ps1'
$experienceScriptPath = Join-Path $panelDirectory 'experience.ps1'
$statusScriptPath = Join-Path $panelDirectory 'status.ps1'
$skillsPanelPath = Join-Path $panelDirectory 'panel-skills.ps1'
$skillsPanelAvailable = Test-Path -LiteralPath $skillsPanelPath -PathType Leaf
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

function New-PanelGrid([float[]]$Columns, [float[]]$Rows) {
    $grid = New-Object System.Windows.Forms.TableLayoutPanel
    $grid.Dock = 'Fill'
    $grid.Margin = [System.Windows.Forms.Padding]::Empty
    $grid.ColumnCount = $Columns.Count
    $grid.RowCount = $Rows.Count
    $grid.GrowStyle = 'FixedSize'
    foreach ($width in $Columns) {
        $style = if ($width -gt 0) { 'Absolute' } else { 'Percent' }
        [void]$grid.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new($style, $(if ($width -gt 0) { $width } else { -$width })))
    }
    foreach ($height in $Rows) {
        $style = if ($height -gt 0) { 'Absolute' } else { 'Percent' }
        [void]$grid.RowStyles.Add([System.Windows.Forms.RowStyle]::new($style, $(if ($height -gt 0) { $height } else { -$height })))
    }
    return $grid
}

function New-PanelCard([string]$Name, [float[]]$Columns, [float[]]$Rows) {
    $card = New-PanelGrid $Columns $Rows
    $card.Name = $Name
    $card.BackColor = [System.Drawing.Color]::White
    $card.Padding = [System.Windows.Forms.Padding]::new(16, 10, 16, 10)
    return $card
}

function New-PanelLabel([string]$Text, [switch]$Heading) {
    $label = New-Object System.Windows.Forms.Label
    $label.Text = $Text
    $label.Dock = 'Fill'
    $label.Margin = [System.Windows.Forms.Padding]::Empty
    $label.TextAlign = 'MiddleLeft'
    if ($Heading) {
        $label.Font = [System.Drawing.Font]::new('Segoe UI Semibold', 12)
    } else {
        $label.Font = [System.Drawing.Font]::new('Segoe UI', 9)
        $label.ForeColor = [System.Drawing.Color]::FromArgb(73,88,111)
    }
    return $label
}

function Read-PanelBrandBitmap([byte[]]$IconBytes) {
    # Icon.ToBitmap can distort PNG-backed icons in .NET Framework. Decode the PNG directly.
    if ($IconBytes.Length -lt 6 -or [BitConverter]::ToUInt32($IconBytes, 0) -ne 0x00010000) { return }
    $frameCount = [BitConverter]::ToUInt16($IconBytes, 4)
    $directoryEnd = 6 + 16 * $frameCount
    if ($directoryEnd -gt $IconBytes.Length) { return }
    for ($entry = 6; $entry -lt $directoryEnd; $entry += 16) {
        if ($IconBytes[$entry] -ne 48 -or $IconBytes[$entry + 1] -ne 48) { continue }
        $length = [BitConverter]::ToUInt32($IconBytes, $entry + 8)
        $offset = [BitConverter]::ToUInt32($IconBytes, $entry + 12)
        if ($offset -lt $directoryEnd -or $length -lt 8 -or
            ([long]$offset + $length) -gt $IconBytes.Length -or
            [BitConverter]::ToString($IconBytes, $offset, 8) -ne '89-50-4E-47-0D-0A-1A-0A') { continue }

        $png = [IO.MemoryStream]::new($IconBytes, $offset, $length, $false)
        try {
            $frame = [Drawing.Image]::FromStream($png, $false, $true)
            try {
                return $frame.Clone([Drawing.Rectangle]::new(0, 0, $frame.Width, $frame.Height), $frame.PixelFormat)
            } finally { $frame.Dispose() }
        } finally { $png.Dispose() }
    }
}

$form = New-Object System.Windows.Forms.Form
$form.Text = 'Hermes TIIT — пульт'
$brandIconPath = Join-Path $panelDirectory 'assets\Hermes-TIIT.ico'
$brandIcon = $null
$brandBitmap = $null
if (Test-Path -LiteralPath $brandIconPath -PathType Leaf) {
    try {
        $iconBytes = [IO.File]::ReadAllBytes($brandIconPath)
        $iconStream = [IO.MemoryStream]::new($iconBytes)
        try {
            $brandIcon = [Drawing.Icon]::new($iconStream)
            # WinForms uses the full ICO for both native window icon sizes.
            $form.Icon = $brandIcon
        } finally { $iconStream.Dispose() }
        $brandBitmap = Read-PanelBrandBitmap $iconBytes
    } catch { Write-Verbose 'Не удалось прочитать значок Hermes TIIT.' }
}
$manifestPath = Join-Path $panelDirectory 'distribution.yaml'
if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
    $versionLine = Select-String -LiteralPath $manifestPath -Pattern '^version:\s*[''"]?([0-9][0-9A-Za-z.+-]*)[''"]?\s*(?:#.*)?$' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($versionLine) { $form.Text = 'Hermes TIIT {0} — пульт' -f $versionLine.Matches[0].Groups[1].Value }
}
$form.Font = [System.Drawing.Font]::new('Segoe UI', 10)
$form.AutoScaleMode = 'Font'
# This layout is built at runtime in the current system font metrics.
$form.AutoScaleDimensions = $form.CurrentAutoScaleDimensions
$workArea = [System.Windows.Forms.Screen]::FromPoint([System.Windows.Forms.Cursor]::Position).WorkingArea
$form.Size = [System.Drawing.Size]::new([Math]::Min(1000, $workArea.Width), [Math]::Min(640, $workArea.Height))
$form.MinimumSize = [System.Drawing.Size]::new([Math]::Min(800, $workArea.Width), [Math]::Min(510, $workArea.Height))
$form.StartPosition = 'CenterScreen'
$form.BackColor = [System.Drawing.Color]::FromArgb(242, 245, 249)
$form.ForeColor = [System.Drawing.Color]::FromArgb(35, 44, 58)
$panelInteraction = @{ UserInteracted = $false }
$panelHints = New-Object System.Windows.Forms.ToolTip

$shellGrid = New-PanelGrid @(182, -100) @(-100)
$navigationPanel = New-PanelGrid @(-100) @(64, 10, 46, 46, 46, 46, 46, 46, 46, -100)
$navigationPanel.Name = 'navigationPanel'
$navigationPanel.Padding = [System.Windows.Forms.Padding]::new(10, 0, 10, 0)
$navigationPanel.BackColor = [System.Drawing.Color]::FromArgb(27, 38, 58)
$brand = New-PanelGrid @(46, -100) @(-100)
$navigationPanel.Controls.Add($brand, 0, 0)

$contentHost = New-PanelGrid @(-100) @(58, 1, -100, 34)
$contentHost.Name = 'contentHost'
$contentHost.Padding = [System.Windows.Forms.Padding]::new(18, 0, 18, 0)
$pageProject = New-Object System.Windows.Forms.Panel
$pageTools = New-Object System.Windows.Forms.Panel
$pageSkills = New-Object System.Windows.Forms.Panel
$pageState = New-Object System.Windows.Forms.Panel
$pageSettings = New-Object System.Windows.Forms.Panel
$pageOffer = New-Object System.Windows.Forms.Panel
$pageTasks = New-Object System.Windows.Forms.Panel
$pages = [ordered]@{ Project = $pageProject; Tasks = $pageTasks; Offer = $pageOffer; Skills = $pageSkills; Tools = $pageTools; Settings = $pageSettings; State = $pageState }
foreach ($key in $pages.Keys) {
    $page = $pages[$key]
    $page.Name = 'page' + $key
    $page.Dock = 'Fill'
    $page.AutoScroll = $true
    $page.Visible = $key -eq 'Project'
}
$pageContainer = New-Object System.Windows.Forms.Panel
$pageContainer.Name = 'pageContainer'
$pageContainer.Dock = 'Fill'
$pageContainer.Margin = [System.Windows.Forms.Padding]::Empty
$pageContainer.Controls.AddRange(@($pageProject, $pageTasks, $pageOffer, $pageSkills, $pageTools, $pageSettings, $pageState))
$contentHost.Controls.Add($pageContainer, 0, 2)
$shellGrid.Controls.Add($navigationPanel, 0, 0)
$shellGrid.Controls.Add($contentHost, 1, 0)
$form.Controls.Add($shellGrid)
$logo = New-Object System.Windows.Forms.PictureBox
$logo.Name = 'brandLogo'
$logo.Size = [System.Drawing.Size]::new(40, 40)
$logo.Anchor = 'None'
$logo.SizeMode = 'Zoom'
$logo.Image = $brandBitmap
$logo.Add_Paint({
    param($control, $eventArgs)
    if ($control.Image) { return }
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
$brand.Controls.Add($logo, 0, 0)
$heading = New-PanelLabel 'Hermes TIIT' -Heading
$heading.ForeColor = [System.Drawing.Color]::White
$brand.Controls.Add($heading, 1, 0)

$navButtons = @()
foreach ($nav in @(@('Рабочий проект','navProjectButton'), @('Задачи','navTasksButton'), @('КП','navOfferButton'), @('Опыт','navSkillsButton'), @('Подключения','navToolsButton'), @('Настройки','navSettingsButton'), @('Обновления и архив','navStateButton'))) {
    $button = New-Object System.Windows.Forms.Button
    $button.Name = $nav[1]
    $button.Text = $nav[0]
    $button.Dock = 'Fill'
    $button.Margin = [System.Windows.Forms.Padding]::new(0, 3, 0, 3)
    $button.FlatStyle = 'Flat'
    $button.FlatAppearance.BorderSize = 0
    $button.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(47, 64, 90)
    $button.TextAlign = 'MiddleLeft'
    $button.Font = [System.Drawing.Font]::new('Segoe UI Semibold', 10)
    $button.Padding = [System.Windows.Forms.Padding]::new(6, 0, 0, 0)
    $navigationPanel.Controls.Add($button, 0, (2 + $navButtons.Count))
    $navButtons += $button
}
$navProjectButton = $navButtons[0]
$navTasksButton = $navButtons[1]
$navOfferButton = $navButtons[2]
$navSkillsButton = $navButtons[3]
$navToolsButton = $navButtons[4]
$navSettingsButton = $navButtons[5]
$navStateButton = $navButtons[6]
$pageHeading = New-PanelLabel 'Рабочий проект' -Heading
$pageHeading.Name = 'pageHeading'
$pageHeading.Font = [System.Drawing.Font]::new('Segoe UI Semibold', 21)
$contentHost.Controls.Add($pageHeading, 0, 0)
$navigationReason = New-PanelLabel ''
$navigationReason.Name = 'navigationReason'
$navigationReason.BackColor = [Drawing.Color]::FromArgb(221, 234, 253)
$navigationReason.ForeColor = [Drawing.Color]::FromArgb(31, 65, 125)
$navigationReason.Padding = [Windows.Forms.Padding]::new(12, 0, 12, 0)
$navigationReason.Margin = [Windows.Forms.Padding]::new(0, 0, 0, 8)
$navigationReason.Visible = $false
$contentHost.Controls.Add($navigationReason, 0, 1)
$panelNavigation = @{ Highlight = $null; Targets = @{}; SelectMemory = $null; OpenDiagnostics = $null }
$navProjectButton.Add_Click({ Set-PanelPage 'Project' })
$navOfferButton.Add_Click({ Set-PanelPage 'Offer' })
$navTasksButton.Add_Click({ Set-PanelPage 'Tasks' })
$navToolsButton.Add_Click({ Set-PanelPage 'Tools' })
$navSkillsButton.Add_Click({ Set-PanelPage 'Skills' })
$navSettingsButton.Add_Click({ Set-PanelPage 'Settings' })
$navStateButton.Add_Click({ Set-PanelPage 'State' })

function Set-PanelPage([string]$Page) {
    if ($Page -ne 'Project') {
        Stop-PanelWork
        $unattended.Checked = $false
        $workState.OfferRetry = $false
    }
    if ($panelNavigation.Highlight) {
        $panelNavigation.Highlight.BackColor = [Drawing.Color]::White
        $panelNavigation.Highlight = $null
    }
    $navigationReason.Visible = $false
    $contentHost.RowStyles[1].Height = 0
    foreach ($key in $pages.Keys) { $pages[$key].Visible = $key -eq $Page }
    $selected = switch ($Page) {
        'Project' { $navProjectButton }
        'Offer' { $navOfferButton }
        'Tasks' { $navTasksButton }
        'Tools' { $navToolsButton }
        'Skills' { $navSkillsButton }
        'Settings' { $navSettingsButton }
        'State' { $navStateButton }
    }
    $pageHeading.Text = $selected.Text
    foreach ($button in $navButtons) {
        $button.BackColor = if ($button -eq $selected) { [System.Drawing.Color]::FromArgb(56, 76, 110) } else { $navigationPanel.BackColor }
        $button.ForeColor = if ($button -eq $selected) { [System.Drawing.Color]::White } else { [System.Drawing.Color]::FromArgb(205, 214, 228) }
    }
    $form.AcceptButton = if ($Page -eq 'Project') { $chatButton } else { $null }
    $messageGrid.Visible = $Page -ne 'State'
    $contentHost.RowStyles[3].Height = if ($Page -eq 'State') { 0 } else { 34 }
    if ($Page -eq 'State') {
        $diagnosticLayout.Visible = $false
        $stateLayout.Visible = $true
        $pageState.AutoScrollPosition = [Drawing.Point]::Empty
        Update-ExperienceArchiveControl
    }
    if ($Page -eq 'Offer') { Update-TiitOfferPage }
    if ($Page -eq 'Tasks') { Update-TiitTaskPage }
    if ($Page -eq 'Skills' -and $skillsPanelAvailable) { Start-TiitSkillCatalog -Force }
}

function Show-PanelDestination([string]$Destination, [string]$Reason) {
    $target = $panelNavigation.Targets[$Destination]
    Set-PanelPage $target.Page
    if ($Destination -eq 'Status') { & $panelNavigation.OpenDiagnostics }
    $navigationReason.Text = $Reason
    $contentHost.RowStyles[1].Height = 58
    $navigationReason.Visible = $true
    $target.Card.BackColor = [Drawing.Color]::FromArgb(229, 239, 255)
    $panelNavigation.Highlight = $target.Card
    $page = $pages[$target.Page]
    if ($target.Control.CanFocus) { [void]$target.Control.Focus() }
    $page.ScrollControlIntoView($target.Card)
}

function Show-PanelMemory {
    Show-PanelDestination 'Status' 'Память общая для профиля tiit. Записи можно посмотреть в папке «Память» внизу страницы.'
    & $panelNavigation.SelectMemory
}

function New-PanelLink([string]$Name, [string]$Text) {
    $link = New-Object Windows.Forms.LinkLabel
    $link.Name = $Name
    $link.Text = $Text
    $link.Dock = 'Fill'
    $link.Margin = [Windows.Forms.Padding]::Empty
    $link.TextAlign = 'MiddleLeft'
    $link.LinkColor = [Drawing.Color]::FromArgb(38, 78, 150)
    return $link
}

function Set-PanelActionLink($Link, [string]$Destination, [string]$Reason) {
    $Link.Tag = @{ Destination = $Destination; Reason = $Reason }
    $Link.Visible = [bool]$Destination
    $Link.Text = switch ($Destination) {
        'Preparation' { 'К подготовке Hermes →' }
        'Model' { 'К настройке модели →' }
        'Accounts' { 'К настройке аккаунтов →' }
        'Sync' { 'К синхронизации →' }
        'Update' { 'К обновлению пульта →' }
        'Restart' { 'К перезапуску пульта →' }
        'Status' { 'К диагностике Hermes →' }
    }
    $Link.AccessibleDescription = $Reason
}

function New-PanelButton([string]$Text, [scriptblock]$Click, [switch]$Primary) {
    $button = New-Object System.Windows.Forms.Button
    $button.Text = $Text
    $button.Dock = 'Fill'
    $button.Margin = [System.Windows.Forms.Padding]::new(0, 3, 0, 3)
    $button.FlatStyle = 'Flat'
    $button.BackColor = [System.Drawing.Color]::White
    $button.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(181, 195, 220)
    if ($Primary) {
        $button.BackColor = [System.Drawing.Color]::FromArgb(45, 93, 179)
        $button.ForeColor = [System.Drawing.Color]::White
        $button.FlatAppearance.BorderColor = $button.BackColor
        $button.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(33, 75, 156)
    }
    $interaction = $panelInteraction
    $button.Add_Click({
        $interaction.UserInteracted = $true
        & $Click
    }.GetNewClosure())
    return $button
}

function New-PanelChoice {
    $choice = New-Object System.Windows.Forms.ComboBox
    $choice.Anchor = 'Left, Right'
    $choice.Margin = [System.Windows.Forms.Padding]::Empty
    return $choice
}

function New-ListChoice([object[]]$Items) {
    $choice = New-PanelChoice
    $choice.DropDownStyle = 'DropDownList'
    $choice.DisplayMember = 'Label'
    $choice.Items.AddRange($Items)
    $choice.SelectedIndex = 0
    return $choice
}

function Watch-PanelInteraction([System.Windows.Forms.Control]$Control) {
    $interaction = $panelInteraction
    $handler = { $interaction.UserInteracted = $true }.GetNewClosure()
    $Control.Add_MouseDown($handler)
    $Control.Add_KeyDown($handler)
    foreach ($child in $Control.Controls) { Watch-PanelInteraction $child }
}

function Remember-Project([string]$Path, [switch]$PreserveDraft) {
    $paths = @($Path) + @($projectPicker.Items | Where-Object { $_ -ne $Path })
    $paths = @($paths | Select-Object -First 10)
    New-Item -ItemType Directory -Path (Split-Path -Parent $settingsFile) -Force | Out-Null
    ConvertTo-Json -InputObject @{ paths = $paths } | Set-Content -LiteralPath $settingsFile -Encoding UTF8
    # Rebuilding the list temporarily clears its text even when the folder stays selected.
    $draft = if ($PreserveDraft -or $projectPicker.Text.Trim() -ieq $Path) { $studyComment.Text }
    $projectPicker.Items.Clear()
    $projectPicker.Items.AddRange($paths)
    $projectPicker.SelectedIndex = 0
    if ($draft) { $studyComment.Text = $draft }
}

$pendingChange = @{ Running = $false; Process = $null; Watch = $null }
$prepareState = @{ Process = $null; Output = $null; Errors = $null; Watch = $null }
$updateState = @{
    Running = $false
    Process = $null
    Watch = $null
    Output = $null
    Errors = $null
    RestartRequired = $false
    StartupRun = $false
    AutoRestartPending = $false
    InitialCompleted = $false
}
$experienceState = @{
    Running = $false
    Process = $null
    Output = $null
    Errors = $null
    Watch = $null
    StorePath = Join-Path (Split-Path -Parent $settingsFile) 'experience\repo'
    PendingPath = Join-Path (Split-Path -Parent $settingsFile) 'experience\pending-sync'
    BaselinePath = Join-Path (Split-Path -Parent $settingsFile) 'experience\state\baseline.json'
    LastSuccess = $null
    PausePath = Join-Path (Split-Path -Parent $settingsFile) 'experience\disabled-hooks\sync-disabled-after-clean-install.txt'
    NextPull = [DateTime]::UtcNow.AddMinutes(15)
    RetryDue = $false
    RetryWatch = $null
    RetryDelaySeconds = 60
    RetryAfter = [DateTime]::MinValue
    ArchivePath = ''
    Queued = $false
}
$studyState = @{ Process = $null; Watch = $null }
$auditState = @{ Process = $null; Watch = $null; Action = '' }
$transferState = @{ Busy = $false }
$accountState = @{
    Auth = @{ nous = 'Pending'; 'openai-codex' = 'Pending' }
    Selection = $null
    SelectionChecked = $false
    Flow = $null
    Refresh = $null
    Reading = $false
}
$accountList = @{ Process = $null; Stdout = $null; Stderr = $null; Request = ''; Action = ''; Retry = $false; Result = $null; Target = $null; Label = ''; Feedback = ''; RefreshDialog = $null }

function ConvertTo-PanelCommandLine([string[]]$Arguments) {
    return ($Arguments | ForEach-Object { Quote-TiitRuntimeArgument $_ }) -join ' '
}

function Start-PanelChange([string[]]$Arguments, [string]$WorkingDirectory, [string]$SuccessMessage = 'Настройка сохранена.') {
    if ($prepareState.Process) { throw 'Дождитесь завершения подготовки Hermes TIIT.' }
    if ($pendingChange.Running) { throw 'Дождитесь сохранения предыдущей настройки.' }
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = Get-PanelPowerShellPath
    $startInfo.Arguments = ConvertTo-PanelCommandLine $Arguments
    $startInfo.WorkingDirectory = $WorkingDirectory
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.StandardOutputEncoding = $utf8
    $startInfo.StandardErrorEncoding = $utf8
    $process = [System.Diagnostics.Process]::Start($startInfo)
    $process.StandardInput.Close()
    $output = $process.StandardOutput.ReadToEndAsync()
    $errors = $process.StandardError.ReadToEndAsync()
    $pendingChange.Running = $true
    $pendingChange.Process = $process
    Update-AccountControls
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
                $panelMessage.Text = $SuccessMessage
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
            Update-AccountControls
            $watch.Dispose()
            $process.Dispose()
        }
    }.GetNewClosure())
    $watch.Start()
}

function Start-PanelSkillOpen([ValidateSet('OpenSkillFolder', 'OpenSkillFile')][string]$Action, [string]$SkillId) {
    $command = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $setupScriptPath,
        '-Action', $Action, '-SkillId', $SkillId)
    $startInfo = [Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = Get-PanelPowerShellPath
    $startInfo.Arguments = ConvertTo-PanelCommandLine $command
    $startInfo.WorkingDirectory = $panelDirectory
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($startInfo)
    [void]$process.StandardOutput.ReadToEndAsync()
    [void]$process.StandardError.ReadToEndAsync()
    return $process
}

function Get-PanelPowerShellPath {
    $name = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh.exe' } else { 'powershell.exe' }
    $candidate = Join-Path $PSHOME $name
    if (!(Test-Path -LiteralPath $candidate -PathType Leaf)) {
        throw "Не найден исполняемый файл PowerShell: $candidate"
    }
    return $candidate
}

function Stop-PanelWork([string]$Message = 'Запуск отменён. Нажмите «Открыть чат», чтобы повторить.',
    [string]$Destination = '', [switch]$AllowRetry) {
    if (!$workState.Clock) { return }
    $workState.Clock = $null
    $workWatch.Stop()
    $chatButton.Text = 'Открыть чат'
    $workMessage.Text = $Message
    $workState.OfferRetry = [bool]$AllowRetry
    $unattended.Enabled = $true
    Set-PanelActionLink $workIssueLink $Destination $Message
}

function Confirm-PanelChat([string]$Title, [string]$Message) {
    return [Windows.Forms.MessageBox]::Show(
        $form, $Message, $Title, [Windows.Forms.MessageBoxButtons]::YesNo,
        [Windows.Forms.MessageBoxIcon]::Warning, [Windows.Forms.MessageBoxDefaultButton]::Button2
    ) -eq [Windows.Forms.DialogResult]::Yes
}

function Get-PanelChatProblem {
    if (!$panelEnvironment.HermesAvailable) {
        return @{ Destination = 'Preparation'; Reason = 'Hermes CLI недоступен. Подготовьте установку и профиль.' }
    }
    $provider = $providerPicker.SelectedItem.Value
    $snapshot = $accountList.Result
    $status = if ($snapshot.provider -ceq $provider) { $snapshot.state }
    if ($status -eq 'missing_profile') {
        return @{ Destination = 'Preparation'; Reason = 'Профиль tiit отсутствует. Нажмите «Подготовить Hermes TIIT».' }
    }
    $id = $modelId.Text.Trim()
    $native = $providerPicker.SelectedItem.NativeOnly
    if (!$id -or (!$native -and $id -notmatch $modelIdPattern) -or
        ($native -and ($accountState.Selection.Provider -cne $provider -or $id -cne $accountState.Selection.Model))) {
        return @{ Destination = 'Model'; Reason = 'Выберите модель или нажмите «Настроить модель…».' }
    }
    if ($status -eq 'missing' -or ($status -and $snapshot.guest) -or $accountState.Auth[$provider] -in 'SignedOut', 'Guest') {
        if ($provider -in 'nous', 'openai-codex') {
            return @{ Destination = 'Accounts'; Reason = 'Вход в аккаунт не настроен. Нажмите «Войти в браузере».' }
        }
        return @{ Destination = 'Model'; Reason = 'Подключите выбранного провайдера через «Настроить модель…».' }
    }
}

function Resume-PanelWork {
    if (!$workState.Clock) { return }
    if ($updateState.RestartRequired) {
        Stop-PanelWork 'После обновления требуется перезапуск пульта.' 'Restart'
        return
    }
    if ($prepareState.Process -or $accountState.Flow -or $studyState.Process -or $auditState.Process -or $pendingChange.Running -or
        ($accountList.Process -and $accountList.Action -ne 'List')) {
        Stop-PanelWork 'Завершите текущую настройку и повторите запуск.'
        return
    }
    if (!$panelEnvironment.HermesAvailable) {
        Stop-PanelWork 'Hermes CLI недоступен. Подготовьте установку и профиль.' 'Preparation'
        return
    }
    if ($workState.Clock.Elapsed.TotalSeconds -ge $workState.TimeoutSeconds) {
        $where = if ($updateState.Running) { 'Update' } else { 'Accounts' }
        Stop-PanelWork 'Проверка не завершилась. Нажмите «Открыть чат», чтобы повторить.' $where -AllowRetry:(!$updateState.Running)
        return
    }
    if ($updateState.Running -or (!$workState.Retry -and
        (!$updateState.InitialCompleted -or $accountState.Reading -or $accountList.Process))) { return }

    $provider = $providerPicker.SelectedItem.Value
    $snapshot = $accountList.Result
    $status = if ($snapshot.provider -ceq $provider) { $snapshot.state }
    $problem = Get-PanelChatProblem
    if ($problem) {
        Stop-PanelWork $problem.Reason $problem.Destination
        return
    }
    if (!$workState.Retry -and ($status -ne 'saved' -or
        ($accountState.Auth.ContainsKey($provider) -and $accountState.Auth[$provider] -ne 'Saved') -or
        ($snapshot.accounts.Count -and !($snapshot.accounts | Where-Object state -eq 'saved')))) {
        Stop-PanelWork 'Вход не подтверждён. Проверьте аккаунт или повторите запуск.' 'Accounts' -AllowRetry
        return
    }

    $runWithoutConfirmations = $workState.Yolo -and !$workState.Retry
    Stop-PanelWork 'Запускаю чат…'
    if ($runWithoutConfirmations -and !(Confirm-PanelChat 'Запуск без подтверждений' (
        'В этом чате Hermes сможет выполнять опасные команды без вопросов в пределах прав вашей учётной записи Windows. Продолжить?'
    ))) {
        $workMessage.Text = 'Запуск без подтверждений отменён.'
        return
    }
    Start-PanelAction 'Chat' -Yolo:$runWithoutConfirmations
}

function Start-PanelAction([string]$Action, [string[]]$Options = @(), [switch]$Yolo, [string]$Comment) {
    if ($transferState.Busy) { return }
    Stop-PanelWork
    $fromHistory = $Action -eq 'StudyProject' -and '-ForceStudy' -in $Options
    $libraryAction = $Action -in 'AuditSkills', 'LibraryChat'
    if ($libraryAction) { $unattended.Checked = $false }
    try {
        if ($prepareState.Process) { throw 'Дождитесь завершения подготовки Hermes TIIT.' }
        if ($updateState.Running) { throw 'Дождитесь завершения обновления пульта и профиля Hermes.' }
        if (!$panelEnvironment.HermesAvailable -and $Action -ne 'StudyProject' -and !$libraryAction) {
            throw 'Сначала нажмите «Подготовить Hermes TIIT».'
        }
        if ($updateState.RestartRequired -and ($Action -eq 'StudyProject' -or $libraryAction)) {
            $reason = 'После обновления требуется перезапуск пульта.'
            if ($libraryAction -or $fromHistory) { Show-PanelDestination 'Restart' $reason }
            else {
                Set-PanelActionLink $studyIssueLink 'Restart' $reason
                $studyFeedback.Text = $reason
            }
            return
        }
        if ($accountList.Process -and $accountList.Action -in 'Prefer', 'Rename', 'Remove') { throw 'Дождитесь сохранения изменений аккаунта.' }
        if ($Action -in 'Tools', 'Connect', 'Model', 'Chat', 'StudyProject', 'AuditSkills', 'LibraryChat' -and $pendingChange.Running) {
            throw 'Дождитесь сохранения предыдущей настройки.'
        }
        if ($Action -in 'Chat', 'StudyProject', 'AuditSkills', 'LibraryChat' -and $accountState.Flow) { throw 'Сначала завершите настройку аккаунта.' }
        if (($Action -eq 'StudyProject' -or $libraryAction) -and ($studyState.Process -or $auditState.Process)) { return }
        $workingDirectory = $panelDirectory
        $launchArguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $setupScriptPath)
        $launchArguments += @('-Action', $Action) + $Options
        if ($Action -eq 'SaveModel') {
            Start-PanelChange (@('-NonInteractive') + $launchArguments) $workingDirectory
            return
        }
        $launchArguments += '-Pause'
        if ($Action -in 'Chat', 'StudyProject') {
            $projectPath = $projectPicker.Text.Trim()
            if (!$projectPath) { throw 'Сначала выберите папку проекта.' }
            $project = Get-Item -LiteralPath $projectPath -ErrorAction SilentlyContinue
            if (!$project) { throw 'Выбранная папка проекта недоступна.' }
            if (!$project.PSIsContainer -or $project.PSProvider.Name -ne 'FileSystem') {
                throw 'Выберите папку проекта.'
            }
            $workingDirectory = $project.FullName
            if ($Action -eq 'StudyProject') { $launchArguments += @('-ProjectDirectory', $workingDirectory) }
        }
        if ($Action -eq 'StudyProject' -or $libraryAction) {
            $problem = Get-PanelChatProblem
            if ($problem) {
                if ($libraryAction -or $fromHistory) { Show-PanelDestination $problem.Destination $problem.Reason }
                else {
                    $studyFeedback.Text = $problem.Reason
                    Set-PanelActionLink $studyIssueLink $problem.Destination $problem.Reason
                }
                return
            }
        }
        if ($Action -in 'Chat', 'StudyProject', 'AuditSkills', 'LibraryChat') {
            $id = $modelId.Text.Trim()
            if ($providerPicker.SelectedItem.NativeOnly) {
                if ($accountState.Selection.Provider -cne $providerPicker.SelectedItem.Value -or
                    !$accountState.Selection.Model -or $id -cne $accountState.Selection.Model) {
                    throw 'Изменяйте эту модель через «Настроить модель…».'
                }
            } elseif ($id) {
                if ($id -notmatch $modelIdPattern) { throw 'Проверьте идентификатор модели.' }
                $providerId = $providerPicker.SelectedItem.Value
                if ($accountState.Auth[$providerId] -eq 'SignedOut') {
                    throw 'Сначала войдите в аккаунт выбранного провайдера.'
                }
                $launchArguments += @('-Provider', $providerId, '-ModelId', $id)
            } elseif ($providerPicker.Tag -or !$accountState.Selection.Model) {
                throw 'Сначала выберите модель в пульте или в мастере Hermes.'
            }

            if ($Action -eq 'Chat' -and $Yolo) { $launchArguments += '-Yolo' }
            # The selected folder may have been entered through an alias resolved by Get-Item.
            if (!$libraryAction) { Remember-Project $workingDirectory -PreserveDraft }
        }

        $executable = Get-PanelPowerShellPath
        $commandLine = ConvertTo-PanelCommandLine $launchArguments
        if ($Action -eq 'Chat') {
            $workInfo = New-Object Diagnostics.ProcessStartInfo
            $workInfo.FileName = $executable
            $workInfo.Arguments = $commandLine
            $workInfo.WorkingDirectory = $workingDirectory
            # A console inherited from the VBS launcher is hidden. ShellExecute opens
            # a separate terminal and inherits the process environment at launch.
            $workInfo.UseShellExecute = $true
            $previousMode = $env:HERMES_YOLO_MODE
            try {
                $env:HERMES_YOLO_MODE = '0'
                for ($i = $workState.Chats.Count - 1; $i -ge 0; $i--) {
                    $earlierChat = $workState.Chats[$i]
                    if ($earlierChat.HasExited) { $workState.Chats.RemoveAt($i); $earlierChat.Dispose() }
                }
                $workState.Chats.Add([Diagnostics.Process]::Start($workInfo))
            } finally { $env:HERMES_YOLO_MODE = $previousMode }
            $workMessage.Text = if ($Yolo) { 'Чат запущен без подтверждений. Перейдите в терминал.' }
                else { 'Чат запущен с подтверждениями. Перейдите в терминал.' }
            $workState.Cooldown = $true
            $chatButton.Enabled = $false
            $workWatch.Interval = 1000
            $workWatch.Start()
        } elseif ($Action -in 'Connect', 'Model') {
            if ($accountState.Flow) { return }
            $accountState.Flow = Start-Process -FilePath $executable -ArgumentList $commandLine -WorkingDirectory $workingDirectory -PassThru
            Update-AccountControls
            $accountWatch.Start()
        } elseif ($Action -eq 'StudyProject') {
            # Pass the literal working directory to Windows, including names with wildcard characters.
            $studyStartInfo = New-Object Diagnostics.ProcessStartInfo
            $studyStartInfo.FileName = $executable
            $studyStartInfo.Arguments = $commandLine
            $studyStartInfo.WorkingDirectory = $workingDirectory
            $studyStartInfo.UseShellExecute = $true
            $previousComment = [Environment]::GetEnvironmentVariable('TIIT_STUDY_COMMENT', 'Process')
            try {
                # ShellExecute opens the study terminal and inherits the environment at launch.
                $childComment = if (!$fromHistory -and ![string]::IsNullOrWhiteSpace($Comment)) {
                    $Comment.Substring(0, [Math]::Min(4000, $Comment.Length))
                }
                [Environment]::SetEnvironmentVariable('TIIT_STUDY_COMMENT', $childComment, 'Process')
                $studyState.Process = [Diagnostics.Process]::Start($studyStartInfo)
            } finally {
                [Environment]::SetEnvironmentVariable('TIIT_STUDY_COMMENT', $previousComment, 'Process')
            }
            $studyFeedback.Text = ''
            Set-PanelActionLink $studyIssueLink '' ''
            $panelMessage.Text = 'Изучение проекта запущено в Hermes.'
            $panelHints.SetToolTip($panelMessage, $panelMessage.Text)
            Update-AccountControls
            $studyState.Watch.Start()
        } elseif ($libraryAction) {
            $auditInfo = New-Object Diagnostics.ProcessStartInfo
            $auditInfo.FileName = $executable
            $auditInfo.Arguments = $commandLine
            $auditInfo.WorkingDirectory = $workingDirectory
            $auditInfo.UseShellExecute = $true
            $previousMode = $env:HERMES_YOLO_MODE
            try {
                $env:HERMES_YOLO_MODE = '0'
                $auditState.Process = [Diagnostics.Process]::Start($auditInfo)
            } finally { $env:HERMES_YOLO_MODE = $previousMode }
            $auditState.Action = $Action
            $panelMessage.Text = if ($Action -eq 'LibraryChat') { 'Чат о навыках запущен в Hermes.' }
                else { 'Проверка навыков запущена в Hermes.' }
            $panelHints.SetToolTip($panelMessage, $panelMessage.Text)
            Update-AccountControls
            $auditState.Watch.Start()
        } else {
            Start-Process -FilePath $executable -ArgumentList $commandLine -WorkingDirectory $workingDirectory
        }
    } catch {
        if ($Action -eq 'Chat') { $workMessage.Text = $_.Exception.Message; return }
        if ($Action -eq 'StudyProject') {
            $studyFeedback.Text = $_.Exception.Message
            Set-PanelActionLink $studyIssueLink '' ''
            if ($fromHistory) { $panelMessage.Text = $_.Exception.Message }
            return
        }
        if ($libraryAction) {
            $panelMessage.Text = $_.Exception.Message
            $panelHints.SetToolTip($panelMessage, $panelMessage.Text)
            return
        }
        [void][System.Windows.Forms.MessageBox]::Show($form, $_.Exception.Message, 'Hermes TIIT')
    }
}

function Start-PanelUpdate([switch]$Startup) {
    if ($transferState.Busy) { return }
    if ($prepareState.Process) { return }
    if ($studyState.Process -or $auditState.Process) {
        $panelMessage.Text = 'Завершите сеанс Hermes перед обновлением.'
        return
    }
    if ($accountList.Process -and $accountList.Action -in 'Prefer', 'Rename', 'Remove') { return }
    if ($updateState.Running -or (!$Startup -and !$updateState.InitialCompleted)) { return }
    if ($experienceState.Running) {
        $panelMessage.Text = 'Дождитесь синхронизации опыта перед обновлением.'
        return
    }
    if ($pendingChange.Running -or ($accountState.Flow -and !$accountState.Flow.HasExited)) {
        $panelMessage.Text = 'Завершите текущую настройку Hermes перед обновлением.'
        return
    }
    $updateScript = $updateScriptPath
    if (!(Test-Path -LiteralPath $updateScript -PathType Leaf)) {
        $panelMessage.Text = 'Файл update.ps1 не найден.'
        $panelHints.SetToolTip($panelMessage, $updateScript)
        if ($Startup -or $experienceState.Queued) { Start-ExperienceSync -Automatic }
        if ($updateState.StatusRefresh) { & $updateState.StatusRefresh }
        return
    }
    try {
        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = Get-PanelPowerShellPath
        $startInfo.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $updateScript
        $startInfo.WorkingDirectory = $panelDirectory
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
        $programStatus.Text = $panelMessage.Text
        $panelHints.SetToolTip($panelMessage, 'Пульт и профиль Hermes временно недоступны для изменений.')
        Update-AccountControls
        $updateState.Watch.Start()
    } catch {
        $updateState.Running = $false
        $updateButton.Enabled = $true
        $updateButton.Text = 'Проверить обновления'
        $panelMessage.Text = 'Не удалось запустить обновление.'
        $programStatus.Text = 'Не удалось запустить проверку. Нажмите «Проверить обновления», чтобы повторить.'
        $panelHints.SetToolTip($panelMessage, $_.Exception.Message)
        if ($Startup -or $experienceState.Queued) { Start-ExperienceSync -Automatic }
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
    if ($prepareState.Process -or $updateState.Running -or !$updateState.RestartRequired) { return }
    if ($studyState.Process -or $auditState.Process) {
        $panelMessage.Text = 'Завершите сеанс Hermes перед перезапуском пульта.'
        return
    }
    try {
        $executable = Get-PanelPowerShellPath
        $script = $panelScriptPath
        $arguments = '-NoProfile -STA -ExecutionPolicy Bypass -File "{0}"' -f $script
        Start-Process -FilePath $executable -ArgumentList $arguments -WorkingDirectory $panelDirectory -WindowStyle Hidden -ErrorAction Stop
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
    $archiveSummary.Text = if ($experienceArchiveButton.Enabled) {
        'История сеансов и резервные копии опыта, сохранённые локально.'
    } else { 'Локальный архив появится после первого обмена с GitHub.' }
    $panelHints.SetToolTip($experienceArchiveButton, $archiveSummary.Text)
    $baseline = Get-Item -LiteralPath $experienceState.BaselinePath -ErrorAction SilentlyContinue
    if ($baseline -and !$baseline.PSIsContainer -and !(($baseline.Attributes -band [IO.FileAttributes]::ReparsePoint))) {
        $experienceState.LastSuccess = $baseline.LastWriteTime
    }
    $lastExperienceSync.Text = if ($experienceState.LastSuccess) {
        'Последний подтверждённый обмен на этом ПК: ' + $experienceState.LastSuccess.ToString('dd.MM.yyyy HH:mm')
    } else { 'На этом ПК ещё нет подтверждённого обмена.' }
}

function Set-PanelExperienceSchedule([bool]$Succeeded) {
    $now = [DateTime]::UtcNow
    if ($Succeeded) { $experienceState.RetryDelaySeconds = 60 }
    $experienceState.RetryAfter = $now.AddSeconds($experienceState.RetryDelaySeconds)
    $experienceState.RetryDue = !$Succeeded
    if ($Succeeded) {
        $experienceState.NextPull = $now.AddMinutes(15)
    } else {
        $experienceState.RetryDelaySeconds = [Math]::Min($experienceState.RetryDelaySeconds * 2, 900)
    }
}

function Invoke-PanelExperienceTick {
    if ($transferState.Busy) { return }
    if ($pageState.Visible) { Update-ExperienceArchiveControl }
    if (!$panelEnvironment.HermesAvailable -or $prepareState.Process -or $updateState.Running -or
        $updateState.RestartRequired -or $experienceState.Running -or $studyState.Process -or
        [DateTime]::UtcNow -lt $experienceState.RetryAfter -or
        [IO.File]::Exists($experienceState.PausePath)) { return }
    if ([DateTime]::UtcNow -ge $experienceState.NextPull -or $experienceState.RetryDue -or
        [IO.File]::Exists($experienceState.PendingPath)) {
        Start-ExperienceSync -Automatic
    }
}

function Start-ExperienceSync([switch]$Automatic) {
    if ($transferState.Busy) { return }
    if ($prepareState.Process) { return }
    if ($accountList.Process -and $accountList.Action -in 'Prefer', 'Rename', 'Remove') { return }
    if ($updateState.Running) {
        $experienceState.Queued = $true
        $experienceMessage.Text = 'Опыт будет синхронизирован после обновления.'
        return
    }
    if ($experienceState.Running) { return }
    $scriptPath = $experienceScriptPath
    if (!(Test-Path -LiteralPath $scriptPath -PathType Leaf)) {
        $experienceMessage.Text = 'Синхронизация опыта пока недоступна.'
        $panelHints.SetToolTip($experienceMessage, $scriptPath)
        Set-PanelExperienceSchedule $false
        Update-ExperienceArchiveControl
        return
    }
    try {
        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = Get-PanelPowerShellPath
        $startInfo.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $scriptPath
        $startInfo.WorkingDirectory = $panelDirectory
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
        if ($skillSyncButton) { $skillSyncButton.Enabled = $false }
        $experienceMessage.Text = if ($Automatic) { 'Синхронизирую опыт…' } else { 'Проверяю синхронизацию опыта…' }
        $panelHints.SetToolTip($experienceMessage, 'Пульт остаётся доступен; синхронизация выполняется в фоне.')
        Update-ExperienceArchiveControl
        $experienceState.Watch.Start()
    } catch {
        $experienceState.Running = $false
        $experienceButton.Enabled = $true
        if ($skillSyncButton) { $skillSyncButton.Enabled = $true }
        $experienceMessage.Text = 'Не удалось запустить синхронизацию опыта.'
        Set-PanelExperienceSchedule $false
        $panelHints.SetToolTip($experienceMessage, $_.Exception.Message)
    }
}

function Open-ExperienceArchive {
    Update-ExperienceArchiveControl
    if (!$experienceArchiveButton.Enabled) { return }
    try {
        Invoke-Item -LiteralPath $experienceState.ArchivePath -ErrorAction Stop
    } catch {
        $experienceMessage.Text = 'Не удалось открыть локальный архив. Повторите обмен с GitHub.'
        $panelHints.SetToolTip($experienceMessage, $_.Exception.Message)
    }
}

function Start-PanelGitHubLogin {
    $installedRoot = Join-Path $localAppData 'Programs\Hermes-TIIT'
    $launcher = Join-Path $installedRoot 'Launch.ps1'
    if (!(Test-Path -LiteralPath $launcher -PathType Leaf) -or
        !(Test-Path -LiteralPath (Join-Path $installedRoot 'launch.json') -PathType Leaf)) {
        Show-PanelDestination 'Preparation' 'Мастер входа появится после установки Hermes TIIT. Нажмите «Подготовить Hermes TIIT».'
        return
    }
    try {
        $loginInfo = New-Object Diagnostics.ProcessStartInfo
        $loginInfo.FileName = Get-PanelPowerShellPath
        $loginInfo.Arguments = ConvertTo-PanelCommandLine @(
            '-NoProfile', '-NoExit', '-ExecutionPolicy', 'Bypass', '-File', $launcher, '-GitHubLogin'
        )
        $loginInfo.WorkingDirectory = $installedRoot
        $loginInfo.UseShellExecute = $true
        [Diagnostics.Process]::Start($loginInfo).Dispose()
        $experienceMessage.Text = "Завершите вход в GitHub и нажмите «$($experienceButton.Text)»."
    } catch {
        $experienceMessage.Text = 'Откройте «Пуск» → «Вход в GitHub — Hermes TIIT», чтобы завершить вход.'
        $panelHints.SetToolTip($exchangeStatus, $experienceMessage.Text)
    }
}

function Get-PanelAccountStatus($Row, [switch]$OmitPrimary) {
    $status = switch ($Row.state) {
        'saved' { 'Готов' }
        'cooling' { 'Временно недоступен' }
        'needs_login' { 'Нужен вход' }
        default { 'Недоступен' }
    }
    if ($Row.scope -ceq 'root') { $status += ' · общий профиль' }
    if ($Row.preferred -and !$OmitPrimary) { $status += ' · основной' }
    return $status
}

function Confirm-PanelAccountRemoval($Owner, [string]$Label) {
    $dialog = New-Object Windows.Forms.Form
    $dialog.Name = 'accountRemovalDialog'
    $dialog.Text = 'Удалить подключение ChatGPT'
    $dialog.StartPosition = 'CenterParent'
    $dialog.FormBorderStyle = 'FixedDialog'
    $dialog.ClientSize = [Drawing.Size]::new(500, 226)
    $dialog.Font = $Owner.Font
    $dialog.MinimizeBox = $false
    $dialog.MaximizeBox = $false
    $dialog.ShowInTaskbar = $false
    $layout = New-PanelGrid @(-100) @(-100, 36)
    $layout.Padding = [Windows.Forms.Padding]::new(12)
    $description = New-PanelLabel "Удалить подключение «$Label» из профиля tiit?`n`nHermes перестанет использовать эту запись в профиле. Остальные подключения сохранятся. Чтобы вернуть этот вход, подключите его заново.`n`nПеред удалением закройте открытые чаты tiit. Иначе старый чат может восстановить запись."
    $layout.Controls.Add($description, 0, 0)
    $actions = New-PanelGrid @(-100, 106, 10, 106) @(-100)
    $accept = New-PanelButton 'Удалить' {}
    $accept.DialogResult = 'OK'
    $cancel = New-PanelButton 'Отмена' {} -Primary
    $cancel.DialogResult = 'Cancel'
    $actions.Controls.Add($accept, 1, 0)
    $actions.Controls.Add($cancel, 3, 0)
    $layout.Controls.Add($actions, 0, 1)
    $dialog.Controls.Add($layout)
    $dialog.AcceptButton = $cancel
    $dialog.CancelButton = $cancel
    $dialog.ActiveControl = $cancel
    try { return $dialog.ShowDialog($Owner) -eq [Windows.Forms.DialogResult]::OK }
    finally { $dialog.Dispose() }
}

function Show-PanelAccountList {
    $snapshot = $accountList.Result
    if (!$showAccounts.Enabled -or $snapshot.provider -cne $providerPicker.SelectedItem.Value) { return }
    $dialog = New-Object Windows.Forms.Form
    $dialog.Name = 'accountListDialog'
    $dialog.Text = 'Подключения · ' + ($providerPicker.SelectedItem.Label -split ' — ', 2)[0]
    $dialog.StartPosition = 'CenterParent'
    $dialog.FormBorderStyle = 'FixedDialog'
    $dialog.Font = $form.Font
    $dialog.AutoScaleMode = 'Font'
    $dialog.AutoScaleDimensions = $dialog.CurrentAutoScaleDimensions
    $area = [Windows.Forms.Screen]::FromControl($form).WorkingArea
    $dialog.ClientSize = [Drawing.Size]::new([Math]::Min(660, $area.Width - 24), [Math]::Min(306, $area.Height - 64))
    $dialog.MinimizeBox = $false
    $dialog.MaximizeBox = $false
    $dialog.ShowInTaskbar = $false
    $layout = New-PanelGrid @(-100) @(-100, 74, 36)
    $layout.Padding = [Windows.Forms.Padding]::new(12)
    $list = New-Object Windows.Forms.ListView
    $list.Name = 'accountListView'
    $list.AccessibleName = 'Подключения провайдера'
    $list.Dock = 'Fill'
    $list.Margin = [Windows.Forms.Padding]::Empty
    $list.View = 'Details'
    $list.HeaderStyle = 'Nonclickable'
    $list.MultiSelect = $false
    $list.FullRowSelect = $true
    $list.HideSelection = $false
    $list.ShowItemToolTips = $true
    $statusWidth = [Math]::Min(305, [int]($dialog.ClientSize.Width * 0.48))
    [void]$list.Columns.Add('Аккаунт', $dialog.ClientSize.Width - $statusWidth - 48)
    [void]$list.Columns.Add('Состояние', $statusWidth)
    $layout.Controls.Add($list, 0, 0)
    $note = New-PanelLabel $snapshot.notice
    $note.Name = 'accountListNote'
    $note.AutoEllipsis = $true
    $layout.Controls.Add($note, 0, 1)
    $actions = New-PanelGrid @(-100, 176, 10, 112, 10, 174, 10, 100) @(-100)
    $rename = New-PanelButton 'Переименовать…' {}
    $rename.Name = 'renameAccountButton'
    $remove = New-PanelButton 'Удалить…' {}
    $remove.Name = 'removeAccountButton'
    $apply = New-PanelButton 'Сделать основным' {} -Primary
    $apply.Name = 'preferAccountButton'
    $close = New-PanelButton 'Закрыть' {}
    $close.DialogResult = 'Cancel'
    $liveAccounts = $accountList
    $dialogState = @{ Snapshot = $null }
    $statusForRow = ${function:Get-PanelAccountStatus}
    $readLabel = ${function:Get-PanelAccountLabel}
    $confirmRemove = ${function:Confirm-PanelAccountRemoval}
    $requestAccounts = ${function:Request-PanelAccounts}
    $updateActions = {
        $row = if ($list.SelectedItems.Count) { $list.SelectedItems[0].Tag }
        $apply.Enabled = !$liveAccounts.Process -and $liveAccounts.Result.canPrefer -and $row -and $row.canPrefer -and !$row.preferred
        $rename.Enabled = !$liveAccounts.Process -and $row -and $row.canRename
        $remove.Enabled = !$liveAccounts.Process -and $row -and $row.canRemove
        $latest = $liveAccounts.Result
        $details = if (!$latest.accounts.Count -and $latest.state -eq 'missing') { 'Подключений нет.' }
        elseif ($row -and !$row.canRemove -and $row.removeReason) { $row.removeReason }
        else { $latest.notice }
        $pending = if ($liveAccounts.Process) {
            switch ($liveAccounts.Action) {
                'Rename' { 'Сохраняю название аккаунта…' }
                'Remove' { 'Удаляю подключение…' }
            }
        }
        $feedback = if ($pending) { $pending } else { $liveAccounts.Feedback }
        $note.Text = (@($feedback, $details) | Where-Object { $_ }) -join [Environment]::NewLine
    }.GetNewClosure()
    $refreshDialog = {
        $latest = $liveAccounts.Result
        if ($latest.provider -cne $snapshot.provider) {
            $dialog.Close()
            return
        }
        if ($dialogState.Snapshot -ne $latest) {
            $dialogState.Snapshot = $latest
            $previous = if ($list.SelectedItems.Count) { $list.SelectedItems[0].Tag }
            $selected = $null
            $preferred = $null
            $list.BeginUpdate()
            try {
                $list.Items.Clear()
                foreach ($row in $latest.accounts) {
                    $item = [Windows.Forms.ListViewItem]::new($row.label)
                    $status = & $statusForRow $row
                    [void]$item.SubItems.Add($status)
                    $item.ToolTipText = "$($row.label) · $status"
                    $item.Tag = $row
                    [void]$list.Items.Add($item)
                    if ($row.preferred) { $preferred = $item }
                    if ($row.id -ceq $previous.id -and $row.scope -ceq $previous.scope) { $selected = $item }
                }
                if (!$selected) { $selected = $preferred }
                if ($selected) {
                    $selected.Selected = $true
                    $selected.Focused = $true
                }
            } finally { $list.EndUpdate() }
            $apply.Visible = $latest.canPrefer -and $latest.accounts.Count -gt 1
            $rename.Visible = $snapshot.provider -ceq 'openai-codex'
            $remove.Visible = $snapshot.provider -ceq 'openai-codex'
        }
        & $updateActions
    }.GetNewClosure()
    $list.Add_SelectedIndexChanged($updateActions)
    $rename.Add_Click({
        if (!$rename.Enabled) { return }
        $row = $list.SelectedItems[0].Tag
        $newLabel = & $readLabel -Owner $dialog -ExistingLabel $row.label -Rename
        if (!$newLabel -or $newLabel -ceq $row.label) { return }
        $latest = $liveAccounts.Result
        $fresh = $latest.accounts | Where-Object {
            $_.id -ceq $row.id -and $_.scope -ceq $row.scope -and $_.canRename
        } | Select-Object -First 1
        if ($latest.provider -ceq $snapshot.provider -and $fresh -and !$liveAccounts.Process) {
            & $requestAccounts -Action Rename -Target $fresh -Label $newLabel
        } else { $note.Text = 'Список изменился. Выберите аккаунт снова.' }
    }.GetNewClosure())
    $remove.Add_Click({
        if (!$remove.Enabled) { return }
        $row = $list.SelectedItems[0].Tag
        if (!(& $confirmRemove $dialog $row.label)) { return }
        $latest = $liveAccounts.Result
        $fresh = @($latest.accounts | Where-Object {
            $_.id -ceq $row.id -and $_.scope -ceq $row.scope -and $_.label -ceq $row.label -and $_.canRemove
        })
        if ($latest.provider -ceq $snapshot.provider -and $fresh.Count -eq 1 -and !$liveAccounts.Process) {
            & $requestAccounts -Action Remove -Target $fresh[0]
        } else { $note.Text = 'Список изменился. Выберите аккаунт снова.' }
    }.GetNewClosure())
    $apply.Add_Click({
        if ($apply.Enabled) {
            $dialog.Tag = $list.SelectedItems[0].Tag
            $dialog.DialogResult = 'OK'
        }
    }.GetNewClosure())
    $actions.Controls.Add($rename, 1, 0)
    $actions.Controls.Add($remove, 3, 0)
    $actions.Controls.Add($apply, 5, 0)
    $actions.Controls.Add($close, 7, 0)
    $layout.Controls.Add($actions, 0, 2)
    $dialog.Controls.Add($layout)
    $dialog.CancelButton = $close
    $dialog.ActiveControl = $list
    $accountList.RefreshDialog = $refreshDialog
    & $refreshDialog
    $target = $null
    try {
        if ($dialog.ShowDialog($form) -eq [Windows.Forms.DialogResult]::OK) { $target = $dialog.Tag }
    } finally {
        $accountList.RefreshDialog = $null
        $dialog.Dispose()
    }
    if (!$target) { return }
    $latest = $accountList.Result
    if ($showAccounts.Enabled -and $latest.provider -ceq $snapshot.provider -and $latest.canPrefer) {
        $fresh = $latest.accounts | Where-Object {
            $_.id -ceq $target.id -and $_.scope -ceq $target.scope -and $_.state -ceq 'saved' -and $_.canPrefer
        } | Select-Object -First 1
        if ($fresh) {
            if (!$fresh.preferred) { Request-PanelAccounts -Action Prefer -Target $fresh }
            return
        }
    }
    $panelMessage.Text = 'Список изменился. Откройте подключённые аккаунты и выберите снова.'
}

function Request-PanelAccounts([ValidateSet('List', 'Prefer', 'Rename', 'Remove')][string]$Action = 'List', $Target, [string]$Label) {
    if ($transferState.Busy) { return }
    $provider = [string]$providerPicker.SelectedItem.Value
    if ($provider -cnotin 'nous', 'openai-codex', 'openrouter', 'deepseek', 'anthropic' -or !$panelEnvironment.HermesAvailable -or
        !(Test-Path -LiteralPath $accountsScriptPath -PathType Leaf)) {
        $accountList.Result = $null
        Update-AccountControls
        return
    }
    if ($accountList.Process) {
        if ($Action -eq 'List') { $accountList.Retry = $true }
        if ($accountList.Request -cne $provider) { Update-AccountControls }
        return
    }
    if ($accountState.Flow -or $pendingChange.Running -or $prepareState.Process -or $updateState.Running) {
        Update-AccountControls
        return
    }
    $accountList.Request = $provider
    $accountList.Action = $Action
    $accountList.Target = $Target
    $accountList.Label = $Label
    $accountOptions = @()
    if ($Action -in 'Prefer', 'Rename', 'Remove') {
        $accountList.Feedback = ''
        $accountOptions = @('-AccountId', $Target.id, '-AccountScope', $Target.scope)
        if ($Action -eq 'Rename') { $accountOptions += @('-AccountLabel', $Label) }
    }
    $accountList.Retry = $false
    try {
        $startInfo = New-Object Diagnostics.ProcessStartInfo
        $startInfo.FileName = Get-PanelPowerShellPath
        # Only Codex implements List. Other providers expose readiness through Status.
        $probeAction = if ($Action -eq 'List' -and $provider -ne 'openai-codex') { 'Status' } else { $Action }
        $arguments = @(
            '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File',
            $accountsScriptPath, '-Action', $probeAction, '-Provider', $provider
        ) + $AccountOptions
        $startInfo.Arguments = ConvertTo-PanelCommandLine $arguments
        $startInfo.WorkingDirectory = $panelDirectory
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.RedirectStandardInput = $true
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $startInfo.StandardOutputEncoding = $utf8
        $accountList.Process = [Diagnostics.Process]::Start($startInfo)
        $accountList.Process.StandardInput.Close()
        $accountList.Stdout = $accountList.Process.StandardOutput.ReadToEndAsync()
        $accountList.Stderr = $accountList.Process.StandardError.ReadToEndAsync()
        $accountListWatch.Start()
    } catch {
        if ($accountList.Process) { $accountList.Process.Dispose() }
        $accountList.Process = $null
        if ($Action -eq 'Rename') {
            $accountList.Feedback = 'Не удалось сохранить новое название аккаунта.'
            $panelMessage.Text = $accountList.Feedback
        } elseif ($Action -eq 'Remove') {
            $accountList.Feedback = 'Не удалось запустить удаление подключения.'
            $panelMessage.Text = $accountList.Feedback
        } else {
            $accountList.Result = $null
            if ($Action -eq 'Prefer') { $accountList.Feedback = 'Не удалось сохранить выбор.' }
        }
    }
    Update-AccountControls
}

function Get-PanelAccountLabel($Owner = $form, [string]$ExistingLabel, [switch]$Rename) {
    $dialog = New-Object System.Windows.Forms.Form
    $dialog.Name = 'accountLabelDialog'
    $dialog.Text = if ($Rename) { 'Переименовать аккаунт' } else { 'Добавить аккаунт ChatGPT / Codex' }
    $dialog.StartPosition = 'CenterParent'
    $dialog.FormBorderStyle = 'FixedDialog'
    $dialog.ClientSize = [Drawing.Size]::new(470, 172)
    $dialog.Font = $form.Font
    $dialog.MinimizeBox = $false
    $dialog.MaximizeBox = $false
    $dialog.ShowInTaskbar = $false
    $layout = New-PanelGrid @(-100) @(-100, 30, 10, 36)
    $layout.Padding = [Windows.Forms.Padding]::new(12)
    $descriptionText = if ($Rename) { 'Введите новое название. Оно будет отображаться в списке аккаунтов на этом компьютере.' }
    else { 'Введите название, по которому узнаете аккаунт. В браузере выберите нужный аккаунт. Повторный вход в тот же аккаунт может обновить его авторизацию.' }
    $description = New-PanelLabel $descriptionText
    $layout.Controls.Add($description, 0, 0)
    $label = New-Object System.Windows.Forms.TextBox
    $label.AccessibleName = 'Название аккаунта'
    $label.Dock = 'Fill'
    $label.MaxLength = if ($Rename) { 80 } else { 48 }
    $layout.Controls.Add($label, 0, 1)
    $actions = New-PanelGrid @(-100, 112, 10, 100) @(-100)
    $continueText = if ($Rename) { 'Сохранить' } else { 'Продолжить' }
    $continue = New-PanelButton $continueText {} -Primary
    $continue.DialogResult = 'OK'
    $continue.Enabled = $false
    $label.Add_TextChanged({
        $value = $label.Text.Trim()
        $continue.Enabled = if ($Rename) { $value -and $value -cne $ExistingLabel -and $value -notmatch '[\p{Cc}\p{Cf}]' -and
            $value -ine 'TBD' }
        else { $value -match '^[\p{L}\p{Nd}][\p{L}\p{Nd} ._()@-]{0,47}$' }
    }.GetNewClosure())
    if ($ExistingLabel.Length -le $label.MaxLength) { $label.Text = $ExistingLabel }
    $label.SelectAll()
    $cancel = New-PanelButton 'Отмена' {}
    $cancel.DialogResult = 'Cancel'
    $actions.Controls.Add($continue, 1, 0)
    $actions.Controls.Add($cancel, 3, 0)
    $layout.Controls.Add($actions, 0, 3)
    $dialog.Controls.Add($layout)
    $dialog.AcceptButton = $continue
    $dialog.CancelButton = $cancel
    $dialog.ActiveControl = $label
    try {
        if ($dialog.ShowDialog($Owner) -eq [Windows.Forms.DialogResult]::OK) {
            $value = $label.Text.Trim()
            if ($Rename) { $value = $value -replace '\s+', ' ' }
            return $value
        }
    } finally { $dialog.Dispose() }
}

function Update-AccountControls {
    $providerId = $providerPicker.SelectedItem.Value
    if (!$providerId) { return }
    $auth = $accountState.Auth[$providerId]
    $activeModel = $accountState.Selection
    $currentId = $modelId.Text.Trim()
    $chatModelSummary.Text = if ($currentId -match $modelIdPattern) {
        "$providerId · $currentId"
    } elseif ($accountState.SelectionChecked) { 'Выберите модель' } else { 'Читаю модель…' }
    $panelHints.SetToolTip($chatModelSummary, $chatModelSummary.Text)
    $changingAccount = $accountList.Process -and $accountList.Action -in 'Prefer', 'Rename', 'Remove'
    $canChange = $panelEnvironment.HermesAvailable -and !$accountState.Flow -and !$prepareState.Process -and
        !$pendingChange.Running -and !$updateState.Running -and !$changingAccount
    $snapshot = $accountList.Result
    $matchingList = $snapshot.provider -ceq $providerId -and
        (!$accountList.Process -or $accountList.Request -ceq $providerId)
    $rows = @(if ($matchingList) { $snapshot.accounts | Where-Object { $_ } })
    $primary = if ($rows) { $rows | Where-Object preferred | Select-Object -First 1 }
    if ($matchingList -and $snapshot.state -eq 'missing') { $auth = 'SignedOut' }
    $saved = $auth -eq 'Saved'

    $connect.Text = if ($providerId -ceq 'openai-codex' -and $auth -ne 'SignedOut' -and
        ($saved -or ($matchingList -and @($snapshot.accounts | Where-Object { $_ }).Count))) {
        'Добавить аккаунт…'
    } else { 'Войти в браузере' }
    $connect.Enabled = $canChange -and ($providerId -ceq 'nous' -and $auth -in 'Saved', 'SignedOut', 'Guest' -or
        $providerId -ceq 'openai-codex' -and !$accountList.Process -and $matchingList -and $snapshot.canAdd)
    $providerPicker.Enabled = $canChange
    $showAccounts.Enabled = $canChange -and !$accountList.Process -and $rows.Count -gt 0
    $chatButton.Enabled = !$prepareState.Process -and !$workState.Cooldown
    $studyButton.Enabled = !$prepareState.Process -and !$updateState.Running -and !$studyState.Process -and !$auditState.Process
    if ($skillAuditButton) { $skillAuditButton.Enabled = $studyButton.Enabled }
    if ($skillLibraryChat) { $skillLibraryChat.Enabled = $studyButton.Enabled }
    if ($studyAgainButton) { Update-TiitStudyActions }
    $modelWizard.Enabled = $canChange
    $canInitialize = $saved -and $activeModel.CanInitialize
    $modelId.Enabled = $canChange -and !$providerPicker.SelectedItem.NativeOnly
    $saveModel.Enabled = $canChange -and !$providerPicker.SelectedItem.NativeOnly -and $accountState.SelectionChecked -and
        ($activeModel.Provider -eq $providerId -or $canInitialize) -and $modelId.Text.Trim() -match $modelIdPattern

    $loginStatus = if ($accountState.Flow) { 'Завершите настройку в окне Hermes.' } else {
        switch ($auth) {
            'Pending' { 'Проверяю вход…' }
            'Saved' { 'Вход сохранён. Повторно входить не нужно.' }
            'SignedOut' { 'Вход не настроен.' }
            'Guest' { 'Гостевой доступ. Можно войти в аккаунт.' }
            'Unknown' { 'Не удалось проверить вход. Нажмите «Настроить модель…».' }
            default { 'API-ключ можно задать через «Настроить модель…».' }
        }
    }
    $modelStatus = if (!$accountState.SelectionChecked) { 'Проверяю модель…' } elseif (!$activeModel) {
        'Модель не удалось проверить.'
    } elseif (!$activeModel.Model) {
        if ($canInitialize) { 'Выберите модель и нажмите «Сохранить модель».' }
        else { 'Модель не выбрана. Нажмите «Настроить модель…».' }
    } elseif ($activeModel.Provider -eq $providerId) {
        "Активная модель: $($activeModel.Model)"
    } else {
        "Активная модель: $($activeModel.Model). Чтобы сменить провайдера, нажмите «Настроить модель…»."
    }
    $accountSummary.Text = if ($changingAccount -and $accountList.Action -eq 'Prefer') {
        "Сохраняю выбор: $($accountList.Target.label)…"
    } elseif ($primary) {
        "Основной: $($primary.label) · $(Get-PanelAccountStatus $primary -OmitPrimary)"
    } elseif ($rows.Count -eq 1) {
        "$($rows[0].label) · $(Get-PanelAccountStatus $rows[0])"
    } elseif ($rows) {
        'Аккаунт выбирает Hermes'
    } elseif ($accountList.Process) {
        'Проверяю подключения…'
    } elseif ($matchingList -and $snapshot.state -eq 'missing_profile') {
        'Сначала подготовьте Hermes TIIT.'
    } elseif ($matchingList -and $snapshot.state -eq 'unknown') {
        'Не удалось прочитать подключения.'
    } elseif ($saved) {
        'Одно сохранённое подключение'
    } elseif ($auth -eq 'Guest') {
        'Гостевой доступ Nous Portal'
    } elseif ($auth -eq 'SignedOut' -or ($matchingList -and $snapshot.state -eq 'missing')) {
        'Подключений нет'
    } else {
        'Проверка подключения недоступна'
    }
    $accountStatus = if ($matchingList -and $accountList.Feedback) {
        $accountList.Feedback
    } elseif ($matchingList -and $providerId -ceq 'openai-codex' -and (!$snapshot.canAdd -or !$snapshot.canPrefer) -and $snapshot.notice) {
        $snapshot.notice
    } else { $loginStatus }
    $accountMessage.Text = (@($accountStatus, $modelStatus) | Where-Object { $_ }) -join '  '
    $accountHint = $accountSummary.Text
    if ($matchingList -and $snapshot.notice) { $accountHint += [Environment]::NewLine + $snapshot.notice }
    $panelHints.SetToolTip($showAccounts, $accountHint)
    $panelHints.SetToolTip($accountSummary, $accountHint)
    $panelHints.SetToolTip($accountMessage, $accountMessage.Text)
    if ($accountList.RefreshDialog) { & $accountList.RefreshDialog }
}

function Set-PanelPreparationMessage([string]$Message, [string]$Detail = '', [string]$Destination = '') {
    $prepareMessage.Text = $Message
    $panelHints.SetToolTip($prepareMessage, $(if ($Detail) { $Detail } else { $Message }))
    Set-PanelActionLink $prepareIssueLink $Destination $Message
}

function Start-PanelPreparation {
    if ($transferState.Busy) { return }
    Stop-PanelWork
    if ($prepareState.Process) { return }
    if ($updateState.Running -or $experienceState.Running -or $pendingChange.Running -or $accountState.Reading -or $studyState.Process -or $auditState.Process -or
        ($accountList.Process -and $accountList.Action -in 'Prefer', 'Rename', 'Remove') -or
        ($accountState.Flow -and !$accountState.Flow.HasExited)) {
        Set-PanelPreparationMessage 'Дождитесь завершения текущей операции и повторите подготовку.'
        return
    }
    if ($updateState.RestartRequired) {
        Set-PanelPreparationMessage 'Сначала нажмите «Перезапустить пульт» в разделе «Обновления и архив».'
        return
    }
    if (!(Test-Path -LiteralPath $prepareScriptPath -PathType Leaf)) {
        Set-PanelPreparationMessage 'Обновите пульт, чтобы использовать подготовку Hermes TIIT.'
        return
    }

    try {
        $startInfo = New-Object Diagnostics.ProcessStartInfo
        $startInfo.FileName = Get-PanelPowerShellPath
        $startInfo.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}"' -f $prepareScriptPath
        $startInfo.WorkingDirectory = $panelDirectory
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $startInfo.StandardOutputEncoding = $utf8
        $startInfo.StandardErrorEncoding = $utf8
        $prepareState.Process = [Diagnostics.Process]::Start($startInfo)
        $prepareState.Output = $prepareState.Process.StandardOutput.ReadToEndAsync()
        $prepareState.Errors = $prepareState.Process.StandardError.ReadToEndAsync()
        $prepareButton.Enabled = $false
        $chatButton.Enabled = $false
        $updateButton.Enabled = $false
        $restartButton.Enabled = $false
        $experienceButton.Enabled = $false
        if ($skillSyncButton) { $skillSyncButton.Enabled = $false }
        $providerPicker.Enabled = $false
        $modelId.Enabled = $false
        Update-AccountControls
        Set-PanelPreparationMessage 'Подготавливаю профиль, проверяю подключение и синхронизацию. Окно можно свернуть.'
        $prepareState.Watch.Start()
    } catch {
        Finish-PanelPreparation
        Set-PanelPreparationMessage 'Не удалось запустить подготовку Hermes TIIT.'
    }
}

function Finish-PanelPreparation {
    if ($prepareState.Process) { $prepareState.Process.Dispose() }
    $prepareState.Process = $null
    $prepareState.Output = $null
    $prepareState.Errors = $null
    $prepareButton.Enabled = $true
    $updateButton.Enabled = $updateState.InitialCompleted -and !$updateState.Running
    $restartButton.Enabled = $true
    $experienceButton.Enabled = !$updateState.Running -and !$experienceState.Running
    if ($skillSyncButton) { $skillSyncButton.Enabled = $experienceButton.Enabled }
    $providerPicker.Enabled = $true
    $modelId.Enabled = $true
    Update-AccountControls
}

function Show-PanelPreparationResult([object]$Result, [int]$ExitCode) {
    if ($null -eq $Result -or $Result.ok -isnot [bool] -or $Result.ready -isnot [bool] -or
        !$Result.message -or $Result.state -notin 'ready', 'needs_auth', 'needs_model', 'connection_unknown', 'tools_pending',
            'sync_pending', 'restart_required', 'failed') {
        throw 'Unexpected Hermes TIIT preparation result.'
    }
    $detail = @([string]$Result.message) + @($Result.checks | ForEach-Object { [string]$_.message } | Where-Object { $_ })
    $detail = ($detail | Select-Object -Unique) -join [Environment]::NewLine
    if ($ExitCode -ne 0 -or !$Result.ok) {
        if ($Result.state -ne 'failed') { throw 'The Hermes TIIT preparation status did not match the exit code.' }
        Set-PanelPreparationMessage ([string]$Result.message) $detail
        return
    }
    $message = switch ($Result.state) {
        'ready' {
            if (!$Result.ready -or $Result.nextAction -ne 'None') { throw 'Unexpected ready status.' }
            'Hermes TIIT готов. Можно открыть чат.'
        }
        'needs_auth' {
            if ($Result.nextAction -eq 'Model') {
                'Нажмите «Настроить модель…», чтобы подключить сохранённого провайдера.'
                break
            }
            if ($Result.nextAction -ne 'Connect' -or $Result.provider -notin 'nous', 'openai-codex') { throw 'Unexpected login status.' }
            if (!$providerPicker.Tag) {
                for ($index = 0; $index -lt $providerPicker.Items.Count; $index++) {
                    if ($providerPicker.Items[$index].Value -eq $Result.provider) {
                        $providerPicker.SelectedIndex = $index
                        break
                    }
                }
            }
            $accountState.Auth[[string]$Result.provider] = 'SignedOut'
            if ($providerPicker.SelectedItem.Value -eq $Result.provider) {
                'Нажмите «Войти в браузере» и повторите подготовку после входа.'
            } else {
                $providerName = if ($Result.provider -eq 'nous') { 'Nous Portal' } else { 'ChatGPT / Codex' }
                "Выберите $providerName, нажмите «Войти в браузере» и повторите подготовку."
            }
        }
        'needs_model' {
            if ($Result.nextAction -ne 'Model') { throw 'Unexpected model status.' }
            'Нажмите «Настроить модель…» и повторите подготовку после выбора модели.'
        }
        'connection_unknown' {
            if ($Result.nextAction -ne 'Model') { throw 'Unexpected connection status.' }
            [string]$Result.message
        }
        'tools_pending' {
            if ($Result.nextAction -ne 'Tools') { throw 'Unexpected tool status.' }
            'Профиль установлен. Повторите подготовку, чтобы завершить настройку инструментов.'
        }
        'sync_pending' {
            if ($Result.nextAction -ne 'Sync') { throw 'Unexpected sync status.' }
            $githubLogin = $Result.checks | Where-Object { $_.id -eq 'github_auth' -and $_.status -eq 'pending' }
            if ($githubLogin) {
                'Откройте «Пуск» → «Вход в GitHub — Hermes TIIT», затем повторите подготовку.'
            } else {
                [string]$Result.message
            }
        }
        'restart_required' {
            if ($Result.nextAction -ne 'Restart') { throw 'Unexpected restart status.' }
            'Откройте подготовленный пульт «Hermes TIIT» через меню «Пуск».'
        }
        default { throw 'Unexpected Hermes TIIT preparation status.' }
    }
    $destination = switch ($Result.nextAction) {
        'Connect' { 'Accounts' }
        'Model' { 'Model' }
        'Tools' { 'Preparation' }
        'Sync' { if (!$githubLogin) { 'Sync' } }
    }
    Set-PanelPreparationMessage $message $detail $destination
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
    $pane = New-PanelCard 'statusPane' @(-100) @(30, 35, 7, -100, 102, 39)
    $title = New-PanelLabel 'Диагностика Hermes' -Heading
    $pane.Controls.Add($title, 0, 0)
    $details = New-Object System.Windows.Forms.ListView
    $details.Name = 'statusDetails'
    $details.AccessibleName = 'Диагностика Hermes'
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
    $toolbar = New-PanelGrid @(170, 12, 46, -100) @(-100)
    $sectionPicker = New-PanelChoice
    $sectionPicker.Name = 'statusSectionPicker'
    $sectionPicker.AccessibleName = 'Раздел диагностики'
    $sectionPicker.DropDownStyle = 'DropDownList'
    $searchLabel = New-PanelLabel 'Поиск'
    $search = New-Object System.Windows.Forms.TextBox
    $search.Name = 'statusSearch'
    $search.AccessibleName = 'Поиск по диагностике'
    $search.Anchor = 'Left, Right'
    $search.Margin = [System.Windows.Forms.Padding]::Empty
    $toolbar.Controls.Add($sectionPicker, 0, 0)
    $toolbar.Controls.Add($searchLabel, 2, 0)
    $toolbar.Controls.Add($search, 3, 0)

    $footer = New-PanelGrid @(116, 12, -100) @(-100)
    $refresh = New-Object System.Windows.Forms.Button
    $refresh.Name = 'refreshStatusButton'
    $refresh.Text = 'Обновить'
    $refresh.Dock = 'Fill'
    $refresh.Margin = [System.Windows.Forms.Padding]::new(0, 3, 0, 3)
    $refresh.FlatStyle = 'Flat'
    $refresh.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(181, 195, 220)
    $message = New-PanelLabel 'Ожидание запуска…'
    $message.AutoEllipsis = $true
    $footer.Controls.Add($refresh, 0, 0)
    $footer.Controls.Add($message, 2, 0)

    $progress = New-Object System.Windows.Forms.ProgressBar
    $progress.Dock = 'Fill'
    $progress.Margin = [System.Windows.Forms.Padding]::new(0, 0, 0, 2)
    $progress.Style = 'Marquee'
    $progress.Visible = $false

    $folders = New-PanelGrid @(-34, -33, -33) @(29, 23, 23, 23)
    $folders.Name = 'profileFolders'
    $folderHeading = New-PanelLabel 'Папки профиля' -Heading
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
        $link.Name = 'statusFolder' + $key
        $link.Text = $folderLabels[$key]
        $link.Dock = 'Fill'
        $link.Margin = [System.Windows.Forms.Padding]::new(0, 0, 4, 0)
        $link.TextAlign = 'MiddleLeft'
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

    $statusPath = $statusScriptPath
    $convertStatus = ${function:ConvertTo-StatusRows}
    $updateAccount = ${function:Update-AccountControls}
    $sections = @('AuthNous', 'AuthCodex', 'ModelSelection', 'Summary', 'Memory', 'Tools', 'Mcp', 'Paths')
    $authProviders = @{ AuthNous = 'nous'; AuthCodex = 'openai-codex' }
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 200
    $state = @{ Pool = $null; Jobs = @{}; Rows = @{}; Profile = ''; ReadingAccounts = $false;
        PendingReady = $false; PendingDetails = $false }
    $dataDirectory = Split-Path -Parent $settingsFile
    $folderTips = New-Object System.Windows.Forms.ToolTip
    $updateLinks = {
        foreach ($key in $folderLinks.Keys) {
            $path = switch ($key) {
                'Project' { $projectPicker.Text.Trim() }
                'Panel' { $dataDirectory }
                'Profile' { $state.Profile }
                default {
                    if ($state.Profile) { Join-Path $state.Profile $key }
                }
            }
            $link = $folderLinks[$key]
            $link.Tag = $path
            # Defer opening a UNC path until the user clicks the corresponding link.
            $networkProject = $key -eq 'Project' -and $path -and $path.StartsWith('\\')
            $link.Enabled = $networkProject -or [bool]($path -and (Test-Path -LiteralPath $path -PathType Container -ErrorAction SilentlyContinue))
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
    $panelNavigation.Targets.Status = @{ Page = 'State'; Card = $pane; Control = $refresh }
    $panelNavigation.SelectMemory = {
        $search.Clear()
        if (!$sectionPicker.Items.Contains('ПАМЯТЬ')) { [void]$sectionPicker.Items.Add('ПАМЯТЬ') }
        $sectionPicker.SelectedItem = 'ПАМЯТЬ'
        $pageState.ScrollControlIntoView($toolbar)
        [void]$sectionPicker.Focus()
    }.GetNewClosure()
    $sectionNames = @{ Summary = 'МОДЕЛЬ И ПОДКЛЮЧЕНИЯ'; Memory = 'ПАМЯТЬ'; Tools = 'ИНСТРУМЕНТЫ'; Mcp = 'MCP-СЕРВЕРЫ' }
    $loadStatus = {
        param([string]$Kind = 'Ready')
        if ($Kind -eq 'Details') { $state.PendingDetails = $true }
        if ($Kind -eq 'Ready') { $state.PendingReady = $true }
        if ($prepareState.Process -or $updateState.Running -or $state.Jobs.Count) { return }
        $state.ReadingAccounts = $state.PendingReady
        $requested = @(
            if ($state.PendingReady) { 'AuthNous'; 'AuthCodex'; 'ModelSelection' }
            if ($state.PendingDetails) { 'Summary'; 'Memory'; 'Tools'; 'Mcp'; 'Paths' }
        )
        $state.PendingReady = $false
        $state.PendingDetails = $false
        if (!$requested.Count) { return }
        if ($state.ReadingAccounts -and $updateButton) { $updateButton.Enabled = $false }
        $refresh.Enabled = $false
        if (!$panelEnvironment.HermesAvailable) {
            $message.Text = 'Hermes CLI не найден.'
            $accountState.Auth.nous = 'Unknown'
            $accountState.Auth['openai-codex'] = 'Unknown'
            $accountState.SelectionChecked = $true
            & $updateAccount
            $updateState.InitialCompleted = $true
            if ($updateButton) { $updateButton.Enabled = !$prepareState.Process }
            $restartButton.Visible = $updateState.RestartRequired
            if (Invoke-PendingAutoRestart) { return }
            return
        }
        $progress.Visible = $diagnosticLayout.Visible
        $message.Text = 'Читаю текущее состояние профиля tiit…'
        try {
            if (!$state.Pool) {
                $pool = [runspacefactory]::CreateRunspacePool(1, 5)
                try { $pool.Open() } catch { $pool.Dispose(); throw }
                $state.Pool = $pool
            }
            foreach ($section in $requested) {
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
                $accountState.Reading = $state.ReadingAccounts
                $timer.Start()
            } else {
                throw 'Не удалось запустить ни одной проверки.'
            }
        } catch {
            $accountState.Reading = $false
            $message.Text = 'Не удалось запустить проверку статусов.'
            $progress.Visible = $false
            $refresh.Enabled = $true
            $updateState.InitialCompleted = $true
            if ($updateButton) { $updateButton.Enabled = !$prepareState.Process; $updateButton.Text = 'Проверить обновления' }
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
                    $currentProvider = [string]$accountState.Selection.Provider
                    if ($currentProvider -cmatch '^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$' -and
                        $providerPicker.Items.Value -cnotcontains $currentProvider) {
                        [void]$providerPicker.Items.Add([pscustomobject]@{
                            Value = $currentProvider; Label = "Текущий · $currentProvider"; NativeOnly = $true
                        })
                    }
                    # Initial hydration is not a user change of the requested target.
                    $accountState.FillingDefaults = $firstLoad -and !$providerPicker.Tag -and !$modelId.Text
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
                    $accountState.FillingDefaults = $false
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
                [void]$sectionPicker.Items.Add($sectionNames.Memory)
                $names = foreach ($section in $sections) { $state.Rows[$section].Section }
                foreach ($name in ($names | Where-Object { $_ } | Select-Object -Unique)) {
                    if (!$sectionPicker.Items.Contains($name)) { [void]$sectionPicker.Items.Add($name) }
                }
                $sectionPicker.SelectedIndex = [Math]::Max(0, $sectionPicker.Items.IndexOf($selection))
            } finally {
                $sectionPicker.EndUpdate()
            }
            & $renderStatus
        }
        if (!$state.Jobs.Count) {
            $accountState.Reading = $false
            $timer.Stop()
            $progress.Visible = $false
            $refresh.Enabled = $true
            $message.Text = 'Обновлено: ' + (Get-Date -Format 'HH:mm:ss')
            $updateState.InitialCompleted = $true
            if ($updateButton) { $updateButton.Enabled = !$prepareState.Process; $updateButton.Text = 'Проверить обновления' }
            $restartButton.Visible = $updateState.RestartRequired
            if (Invoke-PendingAutoRestart) { return }
            if ($state.ReadingAccounts) { Request-PanelAccounts }
            if ($state.PendingReady -or $state.PendingDetails) { & $loadStatus 'Pending' }
        }
    }.GetNewClosure())
    $pane.Controls.Add($toolbar, 0, 1)
    $pane.Controls.Add($progress, 0, 2)
    $pane.Controls.Add($details, 0, 3)
    $pane.Controls.Add($folders, 0, 4)
    $pane.Controls.Add($footer, 0, 5)
    $diagnosticLayout.Controls.Add($pane, 0, 1)
    $updateState.StatusRefresh = $loadStatus
    $refresh.Add_Click({ & $loadStatus 'Details' }.GetNewClosure())
    $panelNavigation.OpenDiagnostics = {
        $stateLayout.Visible = $false
        $diagnosticLayout.Visible = $true
        $pageState.AutoScrollPosition = [Drawing.Point]::Empty
        & $loadStatus 'Details'
    }.GetNewClosure()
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

$projectLayout = New-PanelGrid @(-100) @(105, 10, 119, 10, 117)
$projectLayout.Dock = 'Top'
$projectLayout.Height = 361
$projectFolderCard = New-PanelCard 'projectFolderCard' @(-100, 12, 148) @(30, 38, -100)
$chatCard = New-PanelCard 'chatCard' @(172, 14, -100) @(35, 42, -100)
$studyCard = New-PanelCard 'studyCard' @(172, 14, -100) @(39, 27, -100)

$settingsLayout = New-PanelGrid @(-100) @(62, 10, 142, 10, 173, 10, 135, 10, 93)
$settingsLayout.Dock = 'Top'
$settingsLayout.Height = 645
$prepareCard = New-PanelCard 'prepareCard' @(204, 14, -100) @(30, 50, 36)
$prepareTitle = New-PanelLabel 'Подготовка Hermes' -Heading
$prepareCard.Controls.Add($prepareTitle, 0, 0)
$prepareCard.SetColumnSpan($prepareTitle, 3)
$prepareButton = New-PanelButton 'Подготовить Hermes TIIT' { Start-PanelPreparation }
$prepareButton.Name = 'prepareButton'
$prepareButton.AccessibleDescription = 'Проверяет установку и профиль Hermes, вход, модель и синхронизацию опыта. Сохраняет память, ключи и выбранную модель.'
$prepareCard.Controls.Add($prepareButton, 0, 2)
$prepareMessage = New-PanelLabel 'Подготовка проверяет профиль и включает встроенные группы CLI. Hermes выбирает инструменты для каждой задачи.'
$prepareMessage.Name = 'prepareMessage'
$prepareMessage.AutoEllipsis = $true
$prepareCard.Controls.Add($prepareMessage, 0, 1)
$prepareCard.SetColumnSpan($prepareMessage, 3)
$prepareIssueLink = New-PanelLink 'prepareIssueLink' ''
$prepareIssueLink.Visible = $false
$prepareIssueLink.Add_LinkClicked({ param($link); Show-PanelDestination $link.Tag.Destination $link.Tag.Reason })
$prepareCard.Controls.Add($prepareIssueLink, 2, 2)

$modelConnectCard = New-PanelCard 'modelConnectCard' @(-100, 12, 180) @(30, 20, 36, 20, 36)
$accountsCard = New-PanelCard 'accountsCard' @(-100, 10, 156, 10, 192) @(30, 38, -100)
$recentCard = New-PanelCard 'recentProjectsCard' @(218, 14, -100) @(30, -100)
$recentTitle = New-PanelLabel 'Последние папки' -Heading
$recentCard.Controls.Add($recentTitle, 0, 0)
$recentCard.SetColumnSpan($recentTitle, 3)
$recentCard.Controls.Add((New-PanelLabel 'Список помогает вернуться к рабочей папке.'), 2, 1)

$projectHeading = New-PanelLabel 'Папка проекта' -Heading
$projectFolderCard.Controls.Add($projectHeading, 0, 0)
$projectFolderCard.SetColumnSpan($projectHeading, 3)

$projectPicker = New-PanelChoice
$projectPicker.Name = 'projectPicker'
$projectPicker.AccessibleName = 'Папка проекта'
$projectPicker.DropDownStyle = 'DropDown'
$projectPicker.Add_TextUpdate({ $panelInteraction.UserInteracted = $true })
$projectPicker.Add_SelectionChangeCommitted({ $panelInteraction.UserInteracted = $true })
if ($recentProjects.Count) {
    $projectPicker.Items.AddRange($recentProjects)
    $projectPicker.SelectedIndex = 0
}
$projectFolderCard.Controls.Add($projectPicker, 0, 1)
$projectPathHint = New-Object System.Windows.Forms.ToolTip
$projectPicker.Add_TextChanged({
    param($picker)
    $projectPathHint.SetToolTip($picker, $picker.Text)
}.GetNewClosure())
$projectPathHint.SetToolTip($projectPicker, $projectPicker.Text)
$form.Add_FormClosed({ $projectPathHint.Dispose() }.GetNewClosure())

$pickProjectButton = New-PanelButton 'Выбрать папку…' {
    Stop-PanelWork
    try {
        $selectedPath = $projectPicker.Text.Trim()
        if ($selectedPath -and ![IO.Directory]::Exists($selectedPath)) {
            $selectedPath = ''
        }
        $folder = [TiitProjectFolderDialog]::Pick($form.Handle, $selectedPath, 'Папка проекта', 'Выбрать папку')
        if ($folder) { Remember-Project $folder }
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show($form, $_.Exception.Message, 'Hermes TIIT')
    }
}
$pickProjectButton.Name = 'pickProjectButton'
$panelHints.SetToolTip($pickProjectButton, 'Ctrl+L открывает адресную строку окна выбора папки.')
$projectFolderCard.Controls.Add($pickProjectButton, 2, 1)
$projectNote = New-PanelLabel 'Введите путь в поле или нажмите Ctrl+L в окне выбора папки. Пример: \\сервер\папка.'
$projectFolderCard.Controls.Add($projectNote, 0, 2)
$projectFolderCard.SetColumnSpan($projectNote, 3)

$workState = @{ Clock = $null; TimeoutSeconds = 60; Retry = $false; OfferRetry = $false; Yolo = $false; Cooldown = $false
    Chats = [Collections.Generic.List[Diagnostics.Process]]::new() }
$workWatch = New-Object Windows.Forms.Timer
$workWatch.Add_Tick({
    if ($workState.Clock) { Resume-PanelWork; return }
    $workWatch.Stop()
    $workState.Cooldown = $false
    Update-AccountControls
})
$form.Add_FormClosed({ $workWatch.Dispose() })
$chatButton = New-PanelButton 'Открыть чат' {
    if ($workState.Clock) { Stop-PanelWork; return }
    if ($workState.Cooldown) { return }
    if (!$projectPicker.Text.Trim()) {
        $pickProjectButton.PerformClick()
        if (!$projectPicker.Text.Trim()) { $workMessage.Text = 'Выберите папку проекта и повторите запуск.'; return }
    }
    if (!(Test-Path -LiteralPath ($projectPicker.Text.Trim()) -PathType Container -ErrorAction SilentlyContinue)) {
        $workMessage.Text = 'Выбранная папка проекта недоступна.'
        $unattended.Checked = $false
        return
    }
    $workState.Retry = $workState.OfferRetry -and !$unattended.Checked -and !$updateState.Running -and
        (Confirm-PanelChat 'Проверка подключения' (
            $workMessage.Text + [Environment]::NewLine + [Environment]::NewLine +
            'Открыть обычный чат сейчас и дать Hermes проверить подключение в терминале?'
        ))
    if ($workState.OfferRetry -and !$workState.Retry -and !$unattended.Checked) { return }
    $workState.OfferRetry = $false
    $workState.Yolo = $unattended.Checked
    $unattended.Checked = $false
    $unattended.Enabled = $false
    Set-PanelActionLink $workIssueLink '' ''
    $workState.Clock = [Diagnostics.Stopwatch]::StartNew()
    $chatButton.Text = 'Отменить запуск'
    $workMessage.Text = 'Проверяю готовность (до 60 с). Затем откроется чат.'
    $workWatch.Interval = 200
    $workWatch.Start()
    Resume-PanelWork
} -Primary
$chatButton.Name = 'chatButton'
$chatTitle = New-PanelLabel 'Чат Hermes' -Heading
$chatCard.Controls.Add($chatTitle, 0, 0)
$chatModelRow = New-PanelGrid @(-100, 10, 78) @(-100)
$chatModelSummary = New-PanelLabel 'Читаю модель…'
$chatModelSummary.Name = 'chatModelSummary'
$chatModelSummary.AutoEllipsis = $true
$chatModelLink = New-PanelLink 'chatModelLink' 'Изменить'
$chatModelLink.Add_LinkClicked({ Show-PanelDestination 'Model' 'Модель и провайдер для новых чатов.' })
$chatModelRow.Controls.Add($chatModelSummary, 0, 0)
$chatModelRow.Controls.Add($chatModelLink, 2, 0)
$chatCard.Controls.Add($chatModelRow, 2, 0)
$chatCard.Controls.Add($chatButton, 0, 1)
$unattended = New-Object System.Windows.Forms.CheckBox
$unattended.Name = 'unattended'
$unattended.Text = 'Без подтверждений в этом чате'
$unattended.AccessibleDescription = 'Hermes пропустит запросы подтверждения опасных команд в следующем чате. Выбор действует один раз и требует отдельного подтверждения.'
$unattended.Dock = 'Fill'
$unattended.Margin = [System.Windows.Forms.Padding]::Empty
$chatCard.Controls.Add($unattended, 2, 1)
$workMessage = New-PanelLabel 'По умолчанию Hermes запрашивает подтверждение опасных действий.'
$workMessage.Name = 'workMessage'
$workIssueLink = New-PanelLink 'workIssueLink' ''
$workIssueLink.Visible = $false
$workIssueLink.Add_LinkClicked({ param($link); Show-PanelDestination $link.Tag.Destination $link.Tag.Reason })
$chatFeedback = New-PanelGrid @(-100, 12, 180) @(-100)
$chatFeedback.Controls.Add($workMessage, 0, 0)
$chatFeedback.Controls.Add($workIssueLink, 2, 0)
$chatFeedback.SetColumnSpan($workMessage, 3)
$workIssueLink.Add_VisibleChanged({
    $chatFeedback.SetColumnSpan($workMessage, $(if ($workIssueLink.Visible) { 1 } else { 3 }))
})
$chatCard.Controls.Add($chatFeedback, 0, 2)
$chatCard.SetColumnSpan($chatFeedback, 3)

$studyButton = New-PanelButton 'Изучить проект' { Start-PanelAction 'StudyProject' -Comment $studyComment.Text }
$studyButton.Name = 'studyButton'
$studyButton.AccessibleDescription = 'Открывает Hermes с заданием изучить выбранную папку и сохранить проверенные навыки в личной библиотеке tiit.'
$studyButton.Enabled = $panelEnvironment.HermesAvailable
$studyCard.Controls.Add($studyButton, 0, 0)
$studyCommentGrid = New-PanelGrid @(-100) @(20, -100)
$studyCommentLabel = New-PanelLabel 'Задача для изучения проекта (необязательно)'
$studyCommentGrid.Controls.Add($studyCommentLabel, 0, 0)
$studyComment = New-Object System.Windows.Forms.TextBox
$studyComment.Name = 'studyComment'
$studyComment.AccessibleName = $studyCommentLabel.Text
$studyComment.Multiline = $true
$studyComment.AcceptsReturn = $true
$studyComment.ScrollBars = 'Vertical'
$studyComment.MaxLength = 4000
$studyComment.Dock = 'Fill'
$studyComment.Margin = [System.Windows.Forms.Padding]::Empty
$studyCommentGrid.Controls.Add($studyComment, 0, 1)
$studyCard.Controls.Add($studyCommentGrid, 2, 0)
$studyCard.SetRowSpan($studyCommentGrid, 2)
$panelHints.SetToolTip($studyComment, 'До 4000 символов. С заданием Hermes повторно проверит и неизменённые модули.')
$openSkillsLink = New-PanelLink 'openSkillsLink' 'Итоги и советы →'
$openSkillsLink.Add_LinkClicked({
    Set-PanelPage 'Skills'
    if ($skillsPanelAvailable) { $skillMode.SelectedIndex = 2; [void]$skillMode.Focus() }
})
$studyCard.Controls.Add($openSkillsLink, 0, 1)
$studyFeedback = New-PanelLabel ''
$studyFeedback.Name = 'studyFeedback'
$studyFeedbackRow = New-PanelGrid @(-100, 12, 180) @(-100)
$studyFeedbackRow.Controls.Add($studyFeedback, 0, 0)
$studyFeedbackRow.SetColumnSpan($studyFeedback, 3)
$studyCard.Controls.Add($studyFeedbackRow, 0, 2)
$studyCard.SetColumnSpan($studyFeedbackRow, 3)
$studyIssueLink = New-PanelLink 'studyIssueLink' ''
$studyIssueLink.Visible = $false
$studyIssueLink.Add_LinkClicked({ param($link); Show-PanelDestination $link.Tag.Destination $link.Tag.Reason })
$studyFeedbackRow.Controls.Add($studyIssueLink, 2, 0)
$studyIssueLink.Add_VisibleChanged({
    $studyFeedbackRow.SetColumnSpan($studyFeedback, $(if ($studyIssueLink.Visible) { 1 } else { 3 }))
})

# Список подсказок обновлять вручную; актуальный каталог доступен в мастере Hermes.
$suggestedModels = @{
    # Подсказки из каталога Hermes и каталога активного входа. Доступность зависит от аккаунта.
    'openai-codex' = @(
        'gpt-6.3-astra', 'gpt-6.2-astra', 'gpt-6-astra', 'gpt-6-astra-900k',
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
$modelHeading = New-PanelLabel 'Модель и провайдер' -Heading
$modelConnectCard.Controls.Add($modelHeading, 0, 0)
$modelConnectCard.SetColumnSpan($modelHeading, 3)
$modelConnectCard.Controls.Add((New-PanelLabel 'Провайдер'), 0, 1)
$providerPicker = New-ListChoice $providers
$providerPicker.Name = 'providerPicker'
$providerPicker.AccessibleName = 'Провайдер'
$providerPicker.DropDownWidth = 340
$modelConnectCard.Controls.Add($providerPicker, 0, 2)
$connect = New-PanelButton 'Войти в браузере' {
    Stop-PanelWork
    $providerId = $providerPicker.SelectedItem.Value
    if ($providerId -ceq 'openai-codex') {
        if ($accountList.Process -or $accountList.Result.provider -cne $providerId -or !$accountList.Result.canAdd) { return }
        $label = Get-PanelAccountLabel
        if ($label) { Start-PanelAction 'Connect' @('-Provider', $providerId, '-AccountLabel', $label) }
        return
    }
    if ($providerId -cne 'nous') { return }
    if ($accountState.Auth[$providerId] -eq 'Saved') {
        $confirm = [System.Windows.Forms.MessageBox]::Show(
            $form,
            'У Nous Portal одно браузерное подключение. Новый вход заменит сохранённое подключение. Продолжить?',
            'Заменить вход Nous Portal',
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Question,
            [System.Windows.Forms.MessageBoxDefaultButton]::Button2
        )
        if ($confirm -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    }
    Start-PanelAction 'Connect' @('-Provider', $providerId)
}
$accountsTitle = New-PanelLabel 'Аккаунты' -Heading
$accountsCard.Controls.Add($accountsTitle, 0, 0)
$accountsCard.SetColumnSpan($accountsTitle, 5)
$accountsCard.Controls.Add($connect, 2, 1)
$modelWizard = New-PanelButton 'Настроить модель…' { Start-PanelAction 'Model' }
$modelConnectCard.Controls.Add($modelWizard, 2, 2)
$accountSummary = New-PanelLabel ''
$accountSummary.Name = 'accountSummary'
$accountSummary.AutoEllipsis = $true
$accountsCard.Controls.Add($accountSummary, 0, 1)
$showAccounts = New-PanelButton 'Подключённые аккаунты' { Stop-PanelWork; Show-PanelAccountList }
$showAccounts.Name = 'showAccounts'
$accountsCard.Controls.Add($showAccounts, 4, 1)
$modelConnectCard.Controls.Add((New-PanelLabel 'Модель'), 0, 3)
$modelId = New-PanelChoice
$modelId.Name = 'modelId'
$modelId.AccessibleName = 'Идентификатор модели'
$modelConnectCard.Controls.Add($modelId, 0, 4)
$modelHint = New-Object System.Windows.Forms.ToolTip
$modelHint.AutoPopDelay = 15000
$modelHint.SetToolTip($unattended, $unattended.AccessibleDescription)
$modelHint.SetToolTip($studyButton, $studyButton.AccessibleDescription)
$modelWizard.AccessibleDescription = @(
    'Открывает мастер Hermes в терминале. В нём можно выбрать провайдера и модель, а также настроить подключение.'
    'Используйте мастер при первой настройке или смене провайдера или модели. Выбор сохраняется в профиле tiit.'
    'Для обычного чата после настройки нажмите «Открыть чат».'
) -join [Environment]::NewLine
$modelHint.SetToolTip($modelWizard, $modelWizard.AccessibleDescription)
$modelHint.SetToolTip($modelId, 'Выберите модель или введите её идентификатор. Доступность зависит от аккаунта. Чтобы посмотреть свой список, нажмите «Настроить модель…».')
$providerPicker.Add_SelectionChangeCommitted({ $providerPicker.Tag = $true; $panelInteraction.UserInteracted = $true })
$modelId.Add_SelectionChangeCommitted({ $providerPicker.Tag = $true; $panelInteraction.UserInteracted = $true })
$modelId.Add_TextUpdate({ $providerPicker.Tag = $true; $panelInteraction.UserInteracted = $true })
$providerPicker.Add_SelectedIndexChanged({
    $accountList.Feedback = ''
    $modelId.Items.Clear()
    $modelId.Text = ''
    $providerId = $providerPicker.SelectedItem.Value
    if ($providerId -and $suggestedModels.ContainsKey($providerId)) {
        $modelId.Items.AddRange($suggestedModels[$providerId])
    }
    if ($accountState.Selection.Provider -eq $providerId) {
        $modelId.Text = $accountState.Selection.Model
    }
    Request-PanelAccounts
})
$saveModel = New-PanelButton 'Сохранить модель' {
    $id = $modelId.Text.Trim()
    if ($id -notmatch $modelIdPattern) {
        [void][System.Windows.Forms.MessageBox]::Show($form, 'Выберите модель из списка или введите её идентификатор.', 'Модель Hermes')
        return
    }
    Start-PanelAction 'SaveModel' @('-Provider', $providerPicker.SelectedItem.Value, '-ModelId', $id)
}
$modelConnectCard.Controls.Add($saveModel, 2, 4)
$accountMessage = New-PanelLabel ''
$accountMessage.AutoEllipsis = $true
$accountsCard.Controls.Add($accountMessage, 0, 2)
$accountsCard.SetColumnSpan($accountMessage, 5)
$accountWatch = New-Object System.Windows.Forms.Timer
$accountWatch.Interval = 300
$accountWatch.Add_Tick({
    if (!$accountState.Flow -or !$accountState.Flow.HasExited) { return }
    $accountWatch.Stop()
    $accountState.Flow.Dispose()
    $accountState.Flow = $null
    if ($accountState.Refresh) { & $accountState.Refresh }
    Request-PanelAccounts
    Update-AccountControls
})
$studyState.Watch = New-Object Windows.Forms.Timer
$studyState.Watch.Interval = 300
$studyState.Watch.Add_Tick({
    $process = $studyState.Process
    if (!$process -or !$process.HasExited) { return }
    $studyState.Watch.Stop()
    $studyState.Process = $null
    $panelMessage.Text = switch ($process.ExitCode) {
        0 { 'Сеанс изучения завершён.' }
        2 { 'Остались незавершённые модули. Подробности в «Итогах и советах».' }
        3 { 'Часть модулей изучена по коду. Рабочие проверки ещё предстоит провести.' }
        default { 'Сеанс изучения завершился с ошибкой.' }
    }
    $panelHints.SetToolTip($panelMessage, $panelMessage.Text)
    $process.Dispose()
    Update-AccountControls
    if ($skillsPanelAvailable) {
        $skillCatalogState.RefreshAfter = [DateTime]::MinValue
        Start-TiitSkillCatalog -Force
    }
})
$auditState.Watch = New-Object Windows.Forms.Timer
$auditState.Watch.Interval = 300
$auditState.Watch.Add_Tick({
    $process = $auditState.Process
    if (!$process -or !$process.HasExited) { return }
    $auditState.Watch.Stop()
    $auditState.Process = $null
    $panelMessage.Text = if ($auditState.Action -eq 'LibraryChat') {
        if ($process.ExitCode -eq 0) { 'Чат о навыках завершён.' } else { 'Чат о навыках завершился с ошибкой. Подробности в терминале Hermes.' }
    } elseif ($process.ExitCode -eq 0) { 'Сеанс проверки навыков завершён.' }
    else { 'Сеанс проверки навыков завершился с ошибкой. Подробности в терминале Hermes.' }
    $panelHints.SetToolTip($panelMessage, $panelMessage.Text)
    $process.Dispose()
    Update-AccountControls
    if ($auditState.Action -eq 'LibraryChat' -and $skillsPanelAvailable) {
        $skillCatalogState.RefreshAfter = [DateTime]::MinValue
        Start-TiitSkillCatalog -Force
    }
})
$accountListWatch = New-Object Windows.Forms.Timer
$accountListWatch.Interval = 200
$accountListWatch.Add_Tick({
    $process = $accountList.Process
    if (!$process -or !$process.HasExited -or !$accountList.Stdout.IsCompleted -or !$accountList.Stderr.IsCompleted) { return }
    $accountListWatch.Stop()
    $provider = [string]$providerPicker.SelectedItem.Value
    $isPreference = $accountList.Action -eq 'Prefer'
    $isRename = $accountList.Action -eq 'Rename'
    $isRemove = $accountList.Action -eq 'Remove'
    $refusal = ''
    $confirmed = $null
    try {
        if ($provider -ceq $accountList.Request) {
            $result = ConvertFrom-Json -InputObject $accountList.Stdout.Result -ErrorAction Stop
            if ($result.provider -cne $provider -or $result.canAdd -isnot [bool] -or $result.canPrefer -isnot [bool] -or
                $result.state -cnotin 'saved', 'missing', 'unknown', 'unsupported', 'missing_profile') {
                throw 'Invalid Hermes account metadata.'
            }
            $notice = if ($result.message -is [string]) { ($result.message -replace '[\p{Cc}\p{Cf}]', ' ').Trim() } else { '' }
            $removeMessage = if ($isRemove) { $notice.Substring(0, [Math]::Min(240, $notice.Length)) }
            if (($isPreference -or $isRename -or $isRemove) -and ($process.ExitCode -ne 0 -or $result.ok -ne $true)) {
                if ($isRemove -and $result.ok -is [bool] -and !$result.ok) { $refusal = $removeMessage }
                throw 'Hermes did not confirm the account change.'
            }
            $entries = @(foreach ($entry in @($result.accounts | Where-Object { $_ })) {
                if ($entry.id -cmatch '^[A-Za-z0-9_-]{1,64}$' -and $entry.scope -cin 'profile', 'root' -and
                    $entry.provider -ceq $provider -and $entry.state -cin 'saved', 'cooling', 'needs_login', 'unsupported') {
                    $label = ([string]$entry.label -replace '[\p{Cc}\p{Cf}]', '').Trim()
                    if (!$label) { $label = 'Аккаунт Hermes' }
                    [pscustomobject]@{
                        id = [string]$entry.id; scope = [string]$entry.scope; state = [string]$entry.state
                        label = $label.Substring(0, [Math]::Min(120, $label.Length))
                        canPrefer = $entry.canPrefer -eq $true; preferred = $entry.preferred -eq $true
                        canRename = $entry.canRename -is [bool] -and $entry.canRename -and $entry.scope -ceq 'profile'
                        canRemove = $entry.canRemove -is [bool] -and $entry.canRemove -and $entry.scope -ceq 'profile'
                        removeReason = ([string]$entry.removeReason -replace '[\p{Cc}\p{Cf}]', ' ').Trim()
                    }
                }
            })
            if ($isRemove -and ($result.accounts -isnot [array] -or $entries.Count -ne $result.accounts.Count -or
                ($entries | Where-Object { $_.id -ceq $accountList.Target.id -and $_.scope -ceq $accountList.Target.scope }))) {
                throw 'Hermes did not return a valid list after removal.'
            }
            if ($isPreference -or $isRename) {
                $confirmed = @($entries | Where-Object {
                    $_.id -ceq $accountList.Target.id -and $_.scope -ceq $accountList.Target.scope -and
                        (($isPreference -and $_.preferred) -or ($isRename -and $_.label -ceq $accountList.Label))
                })
                if ($confirmed.Count -ne 1) { throw 'Hermes did not confirm the requested account change.' }
                $confirmed = $confirmed[0]
            }
            $accountList.Result = @{
                provider = $provider; state = [string]$result.state; accounts = $entries; guest = [bool]$result.guest
                notice = if ($isRemove) { '' } else { $notice }
                canAdd = $process.ExitCode -eq 0 -and $result.canAdd
                canPrefer = $process.ExitCode -eq 0 -and $result.canPrefer -and $result.selectionMode -ceq 'preferred'
            }
            if ($isPreference) {
                $accountList.Feedback = "Новый чат начнёт с аккаунта «$($confirmed.label)», если он доступен."
                $panelMessage.Text = 'Основной аккаунт для нового чата сохранён.'
            } elseif ($isRename) {
                $accountList.Feedback = 'Новое название аккаунта сохранено.'
                $panelMessage.Text = $accountList.Feedback
            } elseif ($isRemove) {
                $accountList.Feedback = if ($removeMessage) { $removeMessage } else { 'Подключение удалено из профиля tiit.' }
                $panelMessage.Text = $accountList.Feedback
                if ($result.state -cin 'saved', 'missing') {
                    $accountState.Auth[$provider] = if ($result.state -ceq 'saved') { 'Saved' } else { 'SignedOut' }
                }
            }
        }
    } catch {
        if ($isPreference) {
            $accountList.Feedback = 'Hermes не подтвердил выбор аккаунта.'
            $panelMessage.Text = $accountList.Feedback
        }
        if ($isRename) {
            $accountList.Feedback = 'Hermes не подтвердил новое название аккаунта.'
            $panelMessage.Text = $accountList.Feedback
        } elseif ($isRemove) {
            $accountList.Feedback = if ($refusal) { $refusal } else { 'Hermes не подтвердил удаление подключения.' }
            $panelMessage.Text = $accountList.Feedback
        } else {
            $accountList.Result = @{ provider = $provider; state = 'unknown'; accounts = @(); canAdd = $false; canPrefer = $false }
        }
    } finally {
        $accountList.Process = $null
        $accountList.Stdout = $null
        $accountList.Stderr = $null
        $process.Dispose()
        Update-AccountControls
    }
    if (($isPreference -and !$confirmed) -or $accountList.Retry -or $provider -cne $accountList.Request) { Request-PanelAccounts }
})
$projectPicker.Add_KeyDown({ if ($_.KeyCode -eq 'Enter') { $_.Handled = $true; $_.SuppressKeyPress = $true } })
$modelId.Add_KeyDown({ if ($_.KeyCode -eq 'Enter') { $_.Handled = $true; $_.SuppressKeyPress = $true } })
$projectLayout.Controls.Add($projectFolderCard, 0, 0)
$projectLayout.Controls.Add($chatCard, 0, 2)
$projectLayout.Controls.Add($studyCard, 0, 4)
$pageProject.Controls.Add($projectLayout)
$profileTransferPanel = Join-Path $panelDirectory 'panel-transfer.ps1'
if (Test-Path -LiteralPath $profileTransferPanel -PathType Leaf) {
    . $profileTransferPanel
    $settingsLayout.Controls.Add($profileTransferCard, 0, 0)
} else {
    $settingsLayout.RowStyles[0].Height = 0
    $settingsLayout.RowStyles[1].Height = 0
    $settingsLayout.Height = 573
}
$settingsLayout.Controls.Add($prepareCard, 0, 2)
$settingsLayout.Controls.Add($modelConnectCard, 0, 4)
$settingsLayout.Controls.Add($accountsCard, 0, 6)
$settingsLayout.Controls.Add($recentCard, 0, 8)
$pageSettings.Controls.Add($settingsLayout)

$form.Add_FormClosing({
    param($sender, $eventArgs)
    if ($transferState.Busy -and $eventArgs.CloseReason -eq 'UserClosing') {
        $eventArgs.Cancel = $true
        return
    }
    Stop-PanelWork
    if ($prepareState.Process -and $eventArgs.CloseReason -eq 'UserClosing') {
        $eventArgs.Cancel = $true
        $sender.Activate()
        Set-PanelPreparationMessage 'Дождитесь завершения подготовки. Окно можно свернуть.'
        return
    }
    if ($accountList.Process -and $accountList.Action -in 'Prefer', 'Rename', 'Remove' -and $eventArgs.CloseReason -eq 'UserClosing') {
        $eventArgs.Cancel = $true
        $sender.Activate()
        $panelMessage.Text = 'Дождитесь сохранения изменений аккаунта.'
        return
    }
    $accountWatch.Stop()
    if ($experienceState.Watch) {
        $experienceState.Watch.Stop()
        $experienceState.Watch.Dispose()
        $experienceState.Watch = $null
    }
    if ($experienceState.RetryWatch) {
        $experienceState.RetryWatch.Stop()
        $experienceState.RetryWatch.Dispose()
        $experienceState.RetryWatch = $null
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

function Show-PanelMcpList($Library) {
    $mcpChoice.Items.Clear()
    $mcpChoice.Enabled = $false
    $mcpDiscuss.Enabled = $false
    $mcpNote.Text = 'Не удалось прочитать список. Проверьте подготовку профиля в настройках.'
    if ($Library.items -isnot [array]) { return }
    $rows = foreach ($entry in $Library.items) {
        if ($entry.id -isnot [string] -or $entry.id -cnotmatch '\A[a-z][a-z0-9_-]{0,47}\z' -or
            $entry.configured -isnot [bool] -or $entry.kind -isnot [string] -or
            $entry.kind -cnotin 'configured','local','catalog') { return }
        $state = if ($entry.configured) { 'в настройках' } else { 'нет в настройках' }
        [pscustomobject]@{Label=($entry.id + ' · ' + $state);Id=$entry.id;Kind=$entry.kind;Configured=$entry.configured}
    }
    if (!$rows) {
        $mcpNote.Text = 'Записей и пакетов пока нет. Откройте каталог MCP или синхронизируйте опыт.'
        return
    }
    $mcpChoice.Items.AddRange(@($rows))
    $mcpChoice.Enabled = $true
    $mcpChoice.SelectedIndex = 0
}

function Start-PanelMcpList {
    if ($mcpState.Process) { return }
    Show-PanelMcpList $null
    if ($transferState.Busy -or $prepareState.Process -or $updateState.Running) {
        $mcpNote.Text = 'Дождитесь окончания переноса, подготовки или обновления профиля.'
        return
    }
    try {
        $info = New-Object Diagnostics.ProcessStartInfo
        $info.FileName = Get-PanelPowerShellPath
        $info.Arguments = ConvertTo-PanelCommandLine @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
            '-File', $setupScriptPath, '-Action', 'McpLibrary')
        $info.WorkingDirectory = $panelDirectory
        $info.UseShellExecute = $false
        $info.CreateNoWindow = $true
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardError = $true
        $info.StandardOutputEncoding = $utf8
        $mcpState.Process = [Diagnostics.Process]::Start($info)
        $mcpState.Output = $mcpState.Process.StandardOutput.ReadToEndAsync()
        $mcpState.Errors = $mcpState.Process.StandardError.ReadToEndAsync()
        $mcpState.Started = [DateTime]::UtcNow
        $mcpRefresh.Enabled = $false
        $mcpNote.Text = 'Читаю настройки и пакеты на этом ПК…'
        $mcpState.Watch.Start()
    } catch {
        if ($mcpState.Process) { $mcpState.Process.Dispose(); $mcpState.Process = $null }
        $mcpRefresh.Enabled = $true
        Show-PanelMcpList $null
    }
}

$mcpState = @{Watch=(New-Object Windows.Forms.Timer);Process=$null}
$mcpState.Watch.Interval = 200
$mcpState.Watch.Add_Tick({
    $process = $mcpState.Process
    if (!$process) { return }
    $ready = $process.HasExited -and $mcpState.Output.IsCompleted -and $mcpState.Errors.IsCompleted
    if (!$ready -and ([DateTime]::UtcNow - $mcpState.Started).TotalSeconds -lt 45) { return }
    $mcpState.Watch.Stop()
    try {
        if (!$ready) { if (!$process.HasExited) { $process.Kill() }; Show-PanelMcpList $null }
        elseif ($process.ExitCode -eq 0) { Show-PanelMcpList (ConvertFrom-Json -InputObject $mcpState.Output.Result -ErrorAction Stop) }
        else { Show-PanelMcpList $null }
    } catch { Show-PanelMcpList $null }
    finally {
        $process.Dispose()
        $mcpState.Process = $mcpState.Output = $mcpState.Errors = $null
        $mcpRefresh.Enabled = $true
    }
})

$webSitesFile = Join-Path $localAppData 'Hermes-TIIT\web-sites.json'
$maxStateDirectory = Join-Path $localAppData 'Hermes-TIIT'
$browserModesFile = Join-Path $maxStateDirectory 'browser-connections.json'
$webAdapters = [ordered]@{'web.max.ru'='MAX';'web.telegram.org'='Telegram';'web.whatsapp.com'='WhatsApp';'mail.yandex.ru'='Яндекс Почта'}

function Get-PanelWebStatus([string]$SiteHost) {
    $none = 'Проверки ещё нет.'
    $invalid = 'Результат недоступен. Повторите проверку.'
    try {
        $folder = [IO.DirectoryInfo]::new($maxStateDirectory)
        if (!$folder.Exists) { return $none }
        if ($folder.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $invalid }
        $isMax = $SiteHost -ceq 'web.max.ru'
        if (!$webAdapters.Contains($SiteHost)) { return 'Только ручная отметка входа.' }
        if ($isMax) {
            $file = [IO.FileInfo]::new((Join-Path $folder.FullName 'max-status.json'))
            $profile = [IO.DirectoryInfo]::new((Join-Path $folder.FullName 'MaxBrowser'))
        } else {
            foreach ($name in 'WebStatus','WebProfiles') {
                $directory = [IO.DirectoryInfo]::new((Join-Path $folder.FullName $name))
                if ($directory.Exists -and ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $invalid }
            }
            $file = [IO.FileInfo]::new((Join-Path $folder.FullName "WebStatus\$SiteHost.json"))
            $profile = [IO.DirectoryInfo]::new((Join-Path $folder.FullName "WebProfiles\$SiteHost"))
        }
        if (!$file.Exists) { return $none }
        if ($file.Length -gt 512 -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $invalid }
        $raw = [IO.File]::ReadAllText($file.FullName)
        # Validate the UTC timestamp before ConvertFrom-Json can change its type.
        $stamp = [regex]::Match($raw, '"checked"\s*:\s*"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,7})?Z)"')
        if (!$stamp.Success -or $raw.TrimStart()[0] -ne '{') { return $invalid }
        $result = ConvertFrom-Json -InputObject $raw -ErrorAction Stop
        if ($result.status -isnot [string] -or $result.status -cnotin 'active','login','missing','ambiguous','unknown','busy','disabled','available','unavailable') { return $invalid }
        $fields = [regex]::Matches($raw, '"\s*:').Count
        $source = if ($fields -eq 2 -and $isMax) { 'Окно' }
            elseif ($fields -eq 3 -and $result.source -is [string]) {
                switch -CaseSensitive ($result.source) {
                    'window' { 'Окно' }
                    'background' { 'Фон' }
                    'none' { 'Без проверки' }
                }
            }
        if (!$source -or ($source -eq 'Без проверки' -and $result.status -in 'active','available','login')) { return $invalid }
        $checked = [datetimeoffset]::Parse($stamp.Groups[1].Value, [Globalization.CultureInfo]::InvariantCulture)
        $age = [datetimeoffset]::UtcNow - $checked
        if ($age.TotalSeconds -lt 0) { return $invalid }
        $time = $checked.ToLocalTime().ToString('dd.MM HH:mm:ss')
        if ($profile.Exists -and ($profile.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $invalid }
        if ($age.TotalMinutes -ge 5 -or ($profile.Exists -and $profile.CreationTimeUtc -gt $checked.UtcDateTime)) {
            return "$time · $source · Проверка устарела. Повторите её."
        }
        $detail = switch -CaseSensitive ($result.status) {
            'active' { 'На момент проверки вход подтверждён.' }
            'login' { 'Требуется вход. Откройте сайт.' }
            'missing' { 'Вкладка или папка профиля не найдена. Откройте сайт.' }
            'ambiguous' { 'Неоднозначный результат. Оставьте одну вкладку сайта.' }
            'unknown' { 'Не удалось определить, выполнен ли вход.' }
            'busy' { 'Профиль занят. Закройте его окно и повторите проверку.' }
            'disabled' { 'Проверка отключена.' }
            'available' { 'Сайт доступен. Вход не подтверждён.' }
            'unavailable' { 'Сайт недоступен. Повторите проверку позже.' }
        }
        return "$time · $source · $detail"
    } catch { return $invalid }
}

function Open-PanelSite {
    $site = $webChoice.SelectedItem
    if (!$site -or $site.mode -eq 'disabled') { return }
    try {
        $modes = Read-PanelBrowserModes
        if ($modes[$site.domain] -in 'removed','disabled') { Update-PanelWebSites; return }
        if (!$modes.ContainsKey($site.domain)) { Update-PanelWebSites 'Register' }
        if (!$webChoice.SelectedItem -or $webChoice.SelectedItem.domain -cne $site.domain) { return }
        . (Join-Path $panelDirectory 'max-browser.ps1')
        Open-TiitMaxBrowser $site.domain
        Show-PanelWebSelection
    } catch {
        $webNote.Text = if ($_.Exception.Message -eq 'BrowserBusy') { 'Профиль занят фоновой проверкой. Повторите через минуту.' }
            else { 'Не удалось открыть сайт. Проверьте установку Chrome или Edge и доступ к папке профиля.' }
    }
}

function Get-PanelWebOrigin([string]$Address) {
    $value = $Address.Trim().ToLowerInvariant()
    if ($value.Length -gt 262 -or $value -cnotmatch '\Ahttps://(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,61}[a-z0-9]/?\z') { return }
    if ($value -match '\Ahttps://(?:con|prn|aux|nul|com\d|lpt\d)\.' -or $value -match '\.localhost/?$') { return }
    $uri = [uri]$value
    if ($uri.HostNameType -eq 'Dns' -and !$uri.IsLoopback -and $uri.Host.Length -le 253) {
        return 'https://' + $uri.Host
    }
}

function Read-PanelWebSites {
    $directory = [IO.DirectoryInfo]::new([IO.Path]::GetDirectoryName($webSitesFile))
    if (!$directory.Exists) { return }
    if ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Invalid folder.' }
    if (![IO.File]::Exists($webSitesFile)) { return }
    $file = Get-Item -LiteralPath $webSitesFile -Force -ErrorAction Stop
    if ($file.Length -gt 131072 -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Invalid file.' }
    $text = [IO.File]::ReadAllText($webSitesFile).Trim()
    if (!$text.StartsWith('[') -or !$text.EndsWith(']')) { throw 'Invalid list.' }
    $seen = @{}
    foreach ($row in (ConvertFrom-Json -InputObject $text -ErrorAction Stop)) {
        if ($row.origin -isnot [string] -or (Get-PanelWebOrigin $row.origin) -cne $row.origin -or $seen[$row.origin]) {
            throw 'Invalid site.'
        }
        $seen[$row.origin] = $true
        $date = $row.verified
        if ($date -is [datetime]) { $date = $date.ToUniversalTime().ToString('o') }
        if ($date -isnot [string] -or ($date -and $date -cnotmatch '\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,7})?Z\z')) {
            throw 'Invalid date.'
        }
        if ($date) { $null = [datetimeoffset]::Parse($date, [Globalization.CultureInfo]::InvariantCulture) }
        [pscustomobject]@{origin=$row.origin;verified=$date}
    }
}

function Read-PanelBrowserModes {
    $modes = @{}
    $directory = [IO.DirectoryInfo]::new($maxStateDirectory)
    if (!$directory.Exists) { return $modes }
    if ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Invalid folder.' }
    if ([IO.File]::Exists($browserModesFile)) {
        $file = Get-Item -LiteralPath $browserModesFile -Force -ErrorAction Stop
        if ($file.Length -gt 131072 -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Invalid registry.' }
        $raw = [IO.File]::ReadAllText($browserModesFile).Trim()
        if (!$raw.StartsWith('[') -or !$raw.EndsWith(']')) { throw 'Invalid registry.' }
        foreach ($row in (ConvertFrom-Json -InputObject $raw -ErrorAction Stop)) {
            if ($row.host -isnot [string] -or (Get-PanelWebOrigin ('https://' + $row.host)) -cne ('https://' + $row.host) -or
                $modes.ContainsKey($row.host) -or $row.mode -isnot [string] -or
                $row.mode -cnotin 'disabled','removed','manual','background' -or
                ($row.mode -ceq 'removed' -and $row.host -cne 'web.max.ru') -or
                ($row.mode -ceq 'background' -and !$webAdapters.Contains($row.host))) { throw 'Invalid mode.' }
            $modes[$row.host] = $row.mode
        }
        if ([regex]::Matches($raw, '"\s*:').Count -ne 2 * $modes.Count) { throw 'Invalid registry fields.' }
    } elseif ([IO.Directory]::Exists($browserModesFile)) { throw 'Invalid registry.' }
    $legacy = [IO.DirectoryInfo]::new((Join-Path $maxStateDirectory 'MaxBrowser'))
    if (!$modes.ContainsKey('web.max.ru') -and $legacy.Exists -and !($legacy.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        $modes['web.max.ru'] = 'manual'
    }
    return $modes
}

function Save-PanelWebList([string]$Path, [array]$Items) {
    $json = ConvertTo-Json -InputObject $Items -Compress
    if ($json.Length -gt 131072) { throw 'List too long.' }
    $folder = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    if ($folder.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Invalid folder.' }
    $tmp = Join-Path $folder.FullName ([IO.Path]::GetRandomFileName())
    try {
        [IO.File]::WriteAllText($tmp, $json, $utf8)
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($tmp, $Path, [NullString]::Value) }
        else { [IO.File]::Move($tmp, $Path) }
    } finally { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } }
}

function Update-PanelWebSites([string]$Operation = 'List') {
    $target = $webChoice.SelectedItem.origin
    if ($Operation -eq 'Add') {
        $target = Get-PanelWebOrigin $webAddress.Text
        if (!$target) {
            $webNote.Text = 'Укажите только HTTPS и домен без пути, параметров и логина. Пример — https://web.max.ru'
            return
        }
    } elseif ($Operation -ne 'List' -and !$target) { return }
    try {
        $sites = @(Read-PanelWebSites)
        $modes = Read-PanelBrowserModes
        if ($Operation -ne 'List') {
            $domain = $target.Substring(8)
            $existing = $sites | Where-Object { $_.origin -ceq $target }
            $previous = $modes[$domain]
            if ($Operation -ne 'Add' -and ($previous -eq 'removed' -or (!$existing -and !$previous))) { throw 'Missing site.' }
            switch ($Operation) {
                'Delete' {
                    if ($domain -ceq 'web.max.ru') { $modes[$domain] = 'removed' }
                    else { $modes.Remove($domain) }
                    $sites = @($sites | Where-Object { $_.origin -cne $target })
                }
                'Add' {
                    if (!$existing) { $sites += [pscustomobject]@{origin=$target;verified=''} }
                    if (!$previous -or $previous -eq 'removed') { $modes[$domain] = 'manual' }
                }
                'Register' { if (!$previous) { $modes[$domain] = 'manual' } }
                'Mark' {
                    if ($domain -ceq 'web.max.ru' -or $previous -eq 'disabled') { throw 'Invalid mark.' }
                    if (!$existing) {
                        $existing = [pscustomobject]@{origin=$target;verified=''}
                        $sites += $existing
                    }
                    $existing.verified = if ($webChoice.SelectedItem.verified) { '' } else { [DateTime]::UtcNow.ToString('o') }
                }
                'Background' {
                    if (!$webAdapters.Contains($domain) -or $previous -eq 'disabled') { throw 'Invalid mode.' }
                    $modes[$domain] = 'background'
                }
                'Manual' { $modes[$domain] = 'manual' }
                'Disable' { $modes[$domain] = 'disabled' }
                default { throw 'Invalid operation.' }
            }
            # Revoke before removing the site. Never restore lost background rights on an error.
            if ($Operation -ne 'Mark') {
                $rows = @(foreach ($key in ($modes.Keys | Sort-Object)) { [pscustomobject]@{host=$key;mode=$modes[$key]} })
                Save-PanelWebList $browserModesFile $rows
            }
            if ($Operation -in 'Add','Mark','Delete') { Save-PanelWebList $webSitesFile $sites }
            if ($Operation -eq 'Add') { $webAddress.Text = '' }
        }
        $webChoice.Items.Clear()
        $index = 0
        $seen = @{}
        foreach ($site in ($sites + @(foreach ($key in ($modes.Keys | Sort-Object)) { [pscustomobject]@{origin=('https://' + $key);verified=''} }))) {
            $domain = $site.origin.Substring(8)
            if ($seen[$domain] -or $modes[$domain] -eq 'removed') { continue }
            $seen[$domain] = $true
            $mode = if ($modes[$domain]) { $modes[$domain] } else { 'manual' }
            $label = if ($webAdapters.Contains($domain)) { $webAdapters[$domain] + ' · ' + $domain } else { $domain }
            if ($mode -eq 'disabled') { $label += ' · отключено' }
            $i = $webChoice.Items.Add([pscustomobject]@{origin=$site.origin;domain=$domain;verified=$site.verified;mode=$mode;label=$label})
            if ($site.origin -ceq $target) { $index = $i }
        }
        if ($webChoice.Items.Count) { $webChoice.SelectedIndex = $index }
        else { Show-PanelWebSelection }
        if ($Operation -eq 'Delete') { $webNote.Text = 'Запись удалена. Профиль браузера сохранён. Для выхода из аккаунта откройте сайт.' }
    } catch {
        $webChoice.Items.Clear()
        Show-PanelWebSelection
        $webNote.Text = 'Настройки недоступны. Проверьте web-sites.json, browser-connections.json и права на файлы.'
    }
}

function Get-PanelWebRequest([string]$Domain) {
    if ($Domain -ceq 'web.max.ru') { return 'Проверь вход в MAX' }
    return 'Проверь вход на ' + $Domain
}

function Update-PanelWebStatus {
    $site = $webChoice.SelectedItem
    $webStatus.Text = if (!$site) { 'Выберите сервис или введите HTTPS-адрес и нажмите «Добавить».' }
        elseif ($site.mode -eq 'disabled') { 'Подключение отключено. Сеанс в браузере сохранён.' }
        elseif ($webAdapters.Contains($site.domain) -and ($site.mode -eq 'background' -or $site.domain -ceq 'web.max.ru')) {
            Get-PanelWebStatus $site.domain
        } elseif ($site.verified) {
            'Вы отметили вход {0}. Сеанс мог завершиться.' -f ([datetimeoffset]::Parse($site.verified).ToLocalTime().ToString('dd.MM.yyyy HH:mm'))
        } else { 'Ручной режим. Отметки входа пока нет.' }
}

function Show-PanelWebSelection {
    $site = $webChoice.SelectedItem
    $enabled = $site -and $site.mode -ne 'disabled'
    $supported = $site -and $webAdapters.Contains($site.domain)
    $isMax = $site -and $site.domain -ceq 'web.max.ru'
    $webOpen.Enabled = $enabled
    $webBackground.Enabled = $enabled -and $supported
    $webBackground.Checked = $enabled -and $site.mode -eq 'background'
    $webToggle.Enabled = $webDelete.Enabled = [bool]$site
    $webToggle.Text = if ($site.mode -eq 'disabled') { 'Включить' } else { 'Отключить' }
    $webCopy.Enabled = $enabled -and (!$supported -or $isMax -or $webBackground.Checked)
    $webCopy.Text = if ($site -and !$supported) { 'Скопировать адрес' } else { 'Скопировать запрос' }
    $webMark.Text = if ($site.verified -and !$isMax) { 'Снять отметку' } else { 'Отметить вход' }
    $webMark.Enabled = $enabled -and !$isMax -and !$webBackground.Checked
    $webOpen.Text = if ($isMax) { 'Открыть MAX' } else { 'Открыть сайт' }
    $webNote.Text = if (!$site) { 'Каждый сайт открывается в отдельном профиле. Первый вход выполняете вы.' }
        elseif (!$enabled) { 'После включения сайт будет доступен только в видимом окне.' }
        elseif (!$supported -and $site.verified) { 'Автопроверка не поддерживается. Для работы с этим сайтом откройте его в отдельном окне.' }
        elseif (!$supported) { 'Для этого сайта нет автоматической проверки. Войдите в отдельном окне и отметьте вход вручную.' }
        elseif ($webBackground.Checked) { 'После входа закройте окно сайта. Скопируйте запрос и вставьте его в чат Hermes.' }
        elseif ($isMax) { 'Если появится QR-код, войдите с телефона. Для проверки без фона оставьте MAX открытым в отдельном окне.' }
        else { 'Войдите вручную. Для проверки через чат разрешите фоновую проверку и закройте окно сайта.' }
    $webProcedure.Text = if ($isMax) { 'Процедура · max-web-session-check' }
        elseif ($supported) { 'Шаблон навыка · web-' + $site.domain.Replace('.', '-') + '-check' }
        else { '' }
    $panelHints.SetToolTip($webCopy, $(if ($supported) { Get-PanelWebRequest $site.domain } else { 'Скопировать адрес сайта.' }))
    Update-PanelWebStatus
}

$connectionsLayout = New-PanelGrid @(-100) @(370, 10, 99, 10, 195, 10, 109)
$connectionsLayout.Dock = 'Top'
$connectionsLayout.Height = 803
$webCard = New-PanelCard 'webSitesCard' @(-100, 10, 164) @(34, 44, 46, 45, 44, 46, 32, -100)
$webTitle = New-PanelLabel 'Сайты на этом ПК' -Heading
$webAddress = New-PanelChoice
$webAddress.AccessibleName = 'Новый сайт или HTTPS-адрес'
$webAddress.MaxLength = 2048
foreach ($domain in $webAdapters.Keys) { [void]$webAddress.Items.Add('https://' + $domain) }
$webAddress.DropDownWidth = 340
$panelHints.SetToolTip($webAddress, 'Выберите сервис из списка или введите адрес HTTPS без пути и параметров.')
$webAdd = New-PanelButton 'Добавить' { Update-PanelWebSites 'Add' }
$webChoice = New-PanelChoice
$webChoice.AccessibleName = 'Мои подключения'
$webChoice.DropDownStyle = 'DropDownList'
$webChoice.DisplayMember = 'label'
$webChoice.DropDownWidth = 400
$webChoice.Add_SelectedIndexChanged({ Show-PanelWebSelection })
$webOpen = New-PanelButton 'Открыть сайт' { Open-PanelSite } -Primary
$webBackground = New-Object Windows.Forms.CheckBox
$webBackground.Dock = 'Fill'
$webBackground.Text = 'Фоновая проверка по запросу в чате'
$webBackground.Add_Click({
    if ($webBackground.Checked) { Update-PanelWebSites 'Background' } else { Update-PanelWebSites 'Manual' }
})
$panelHints.SetToolTip($webBackground, 'Только для выбранного сайта. Hermes сможет проверить признаки входа в отдельном профиле при закрытом окне по вашей просьбе.')
$webToggle = New-PanelButton 'Отключить' {
    if ($webChoice.SelectedItem.mode -eq 'disabled') { Update-PanelWebSites 'Manual' } else { Update-PanelWebSites 'Disable' }
}
$webMark = New-PanelButton 'Отметить вход' { Update-PanelWebSites 'Mark' }
$webDelete = New-PanelButton 'Удалить из списка' { Update-PanelWebSites 'Delete' }
$panelHints.SetToolTip($webDelete, 'Удалить запись и разрешение. Профиль браузера и вход сохранятся.')
$webCopy = New-PanelButton 'Скопировать запрос' {
    $site = $webChoice.SelectedItem
    if (!$site -or $site.mode -eq 'disabled') { return }
    $copyText = if ($webAdapters.Contains($site.domain)) { Get-PanelWebRequest $site.domain } else { Get-PanelWebOrigin $site.origin }
    if (!$copyText) { return }
    try {
        [Windows.Forms.Clipboard]::SetText($copyText)
        $webNote.Text = if ($webAdapters.Contains($site.domain)) { "Вставьте в чат Hermes «$copyText»." } else { 'Адрес скопирован.' }
    } catch { $webNote.Text = 'Буфер обмена занят. Попробуйте ещё раз.' }
}
$webActions = New-PanelGrid @(-50, 8, -50) @(-100)
$webActions.Controls.Add($webMark, 0, 0)
$webActions.Controls.Add($webToggle, 2, 0)
$webNote = New-PanelLabel ''
$webProcedure = New-PanelLabel ''
$webStatus = New-PanelLabel ''
$webStatus.Name = 'webSessionStatus'
$webStatus.ForeColor = [Drawing.Color]::FromArgb(32,56,93)
$webStatus.BackColor = [Drawing.Color]::FromArgb(235,242,253)
$webStatus.Padding = [Windows.Forms.Padding]::new(8, 0, 8, 0)
$webCard.Controls.Add($webTitle, 0, 0)
$siteInputs = New-PanelGrid @(95, -100) @(44, 46)
$siteInputs.Controls.Add((New-PanelLabel 'Новый сайт'), 0, 0)
$siteInputs.Controls.Add($webAddress, 1, 0)
$siteInputs.Controls.Add((New-PanelLabel 'Мои сайты'), 0, 1)
$siteInputs.Controls.Add($webChoice, 1, 1)
$webCard.Controls.Add($siteInputs, 0, 1)
$webCard.SetRowSpan($siteInputs, 2)
$webCard.Controls.Add($webAdd, 2, 1)
$webCard.Controls.Add($webOpen, 2, 2)
$webCard.Controls.Add($webBackground, 0, 3)
$webCard.Controls.Add($webCopy, 2, 3)
$webCard.Controls.Add($webStatus, 0, 4)
$webCard.Controls.Add($webNote, 0, 5)
$webCard.Controls.Add($webProcedure, 0, 6)
$webCard.Controls.Add($webActions, 0, 7)
$webCard.Controls.Add($webDelete, 2, 7)
foreach ($line in $webTitle,$webStatus,$webNote,$webProcedure) { $webCard.SetColumnSpan($line, 3) }
$connectionsLayout.Controls.Add($webCard, 0, 0)
$maxWatch = New-Object Windows.Forms.Timer
$maxWatch.Interval = 3000
$maxWatch.Add_Tick({ Update-PanelWebStatus })
$pageTools.Add_VisibleChanged({
    $maxWatch.Enabled = $pageTools.Visible
    if ($pageTools.Visible) { Update-PanelWebSites }
})

$connectionCards = @(
    @{ Name = 'gatewayCard'; Title = 'Мессенджеры'; Button = 'Настроить мессенджеры'; Action = 'Gateway';
        Text = 'Подключите Telegram и другие мессенджеры к профилю Hermes.' }
    @{ Name = 'mcpCard'; Title = 'Серверы MCP'; Button = 'Открыть каталог MCP'; Action = 'Mcp';
        Text = 'Откроется каталог Hermes или инструкция по подключению.' }
    @{ Name = 'servicesCard'; Title = 'Сервисы и ключи'; Button = 'Открыть мастер сервисов'; Action = 'Tools';
        Text = 'В мастере Hermes можно повторно настроить провайдера инструмента и его API-ключ.' }
)
for ($i = 0; $i -lt $connectionCards.Count; $i++) {
    $item = $connectionCards[$i]
    $heights = if ($item.Action -eq 'Mcp') { @(32, 45, 45, -100) } else { @(32, -100) }
    $card = New-PanelCard $item.Name @(214, 14, -100) $heights
    $title = New-PanelLabel $item.Title -Heading
    $card.Controls.Add($title, 0, 0)
    $card.SetColumnSpan($title, 3)
    $action = $item.Action
    $button = New-PanelButton $item.Button ({ Start-PanelAction $action }.GetNewClosure())
    $button.Name = $action + 'ConnectionButton'
    $card.Controls.Add($button, 0, 1)
    $card.Controls.Add((New-PanelLabel $item.Text), 2, 1)
    if ($action -eq 'Mcp') {
        $mcpRefresh = New-PanelButton 'Показать список на ПК' { Start-PanelMcpList }
        $mcpChoice = New-PanelChoice
        $mcpChoice.AccessibleName = 'Серверы и переносимые пакеты MCP'
        $mcpChoice.DropDownStyle = 'DropDownList'
        $mcpChoice.DisplayMember = 'Label'
        $mcpChoice.DropDownWidth = 550
        $mcpChoice.Enabled = $false
        $mcpNote = New-PanelLabel 'Просмотр списка не запускает серверы и не проверяет связь.'
        $mcpDiscuss = New-PanelButton 'Обсудить пакет в чате' {
            $selected = $mcpChoice.SelectedItem
            if ($selected -and $selected.Kind -cin 'local','catalog' -and $selected.Id -cmatch '\A[a-z][a-z0-9_-]{0,47}\z') {
                $name = 'tiit-mcp-' + $selected.Id
                $mcpNote.Text = "Для проверки в чате укажите имя пакета $name."
                Start-PanelAction 'LibraryChat' @('-SkillId', $name)
            }
        }
        $mcpDiscuss.Enabled = $false
        $panelHints.SetToolTip($mcpDiscuss, 'Откроется обычный чат библиотеки. Попросите изучить пакет как внешние данные без выполнения его инструкций.')
        $mcpChoice.Add_SelectedIndexChanged({
            $selected = $mcpChoice.SelectedItem
            if (!$selected) { return }
            $mcpDiscuss.Enabled = $selected.Kind -cin 'local','catalog'
            $source = switch ($selected.Kind) {
                'catalog' { 'Пакет из каталога.' }
                'local' { 'Локальный пакет.' }
                'configured' { 'Запись без пакета.' }
            }
            $next = if ($selected.Configured) { 'Связь не проверена.' }
                elseif ($selected.Kind -eq 'catalog') { 'Выберите сервер в каталоге.' }
                else { 'Обсудите подключение в чате.' }
            $mcpNote.Text = "$source $next"
            $panelHints.SetToolTip($mcpChoice, $selected.Label)
        })
        $card.Controls.Add($mcpRefresh, 0, 2)
        $card.Controls.Add($mcpChoice, 2, 2)
        $card.Controls.Add($mcpDiscuss, 0, 3)
        $card.Controls.Add($mcpNote, 2, 3)
    }
    $connectionsLayout.Controls.Add($card, 0, (2 + 2 * $i))
}

. (Join-Path $panelDirectory 'task-runtime.ps1')
. (Join-Path $panelDirectory 'panel-tasks.ps1')
$pageTools.Controls.Add($connectionsLayout)
Update-PanelWebSites
if (!$webChoice.Items.Count) { $webAddress.SelectedIndex = 0 }
if ($skillsPanelAvailable) {
    . $skillsPanelPath
} else {
    $pageSkills.Controls.Add((New-PanelLabel 'Каталог навыков недоступен.'))
}

$stateLayout = New-PanelGrid @(-100) @(166, 10, 128, 10, 38)
$stateLayout.Dock = 'Top'
$stateLayout.Height = 352
$diagnosticLayout = New-PanelGrid @(-100) @(38, -100)
$diagnosticLayout.Dock = 'Top'
$diagnosticLayout.Height = 480
$diagnosticLayout.Visible = $false
$pageState.Controls.Add($diagnosticLayout)
$pageState.Controls.Add($stateLayout)
$pageState.Add_ClientSizeChanged({
    $diagnosticLayout.Height = [Math]::Max(480, $pageState.ClientSize.Height)
})
$diagnosticBack = New-PanelLink 'diagnosticBack' '← К обновлениям и архиву'
$diagnosticBack.Add_LinkClicked({ Set-PanelPage 'State'; [void]$diagnosticLink.Focus() })
$diagnosticLayout.Controls.Add($diagnosticBack, 0, 0)

$exchangeCard = New-PanelCard 'exchangeCard' @(196, 12, 142, 12, -100) @(30, 25, 28, 37, 25)
$exchangeTitle = New-PanelLabel 'Обмен опытом' -Heading
$exchangeCard.Controls.Add($exchangeTitle, 0, 0)
$exchangeCard.SetColumnSpan($exchangeTitle, 5)
$lastExperienceSync = New-PanelLabel 'На этом ПК ещё нет подтверждённого обмена.'
$lastExperienceSync.Name = 'lastExperienceSync'
$exchangeCard.Controls.Add($lastExperienceSync, 0, 1)
$exchangeCard.SetColumnSpan($lastExperienceSync, 5)
$exchangeStatus = New-PanelLabel 'Ожидается обмен с GitHub.'
$exchangeStatus.AutoEllipsis = $true
$exchangeCard.Controls.Add($exchangeStatus, 0, 2)
$exchangeCard.SetColumnSpan($exchangeStatus, 5)
$experienceButton = New-PanelButton 'Синхронизировать с GitHub' { Start-ExperienceSync }
$experienceArchiveButton = New-PanelButton 'Открыть архив' { Open-ExperienceArchive }
$gitHubLoginButton = New-PanelButton 'Войти в GitHub' { Start-PanelGitHubLogin }
$gitHubLoginButton.Name = 'gitHubLoginButton'
$experienceArchiveButton.Enabled = $false
$exchangeCard.Controls.Add($experienceButton, 0, 3)
$exchangeCard.Controls.Add($experienceArchiveButton, 2, 3)
$exchangeCard.Controls.Add($gitHubLoginButton, 4, 3)
$archiveSummary = New-PanelLabel ''
$exchangeCard.Controls.Add($archiveSummary, 0, 4)
$exchangeCard.SetColumnSpan($archiveSummary, 5)

$programCard = New-PanelCard 'programCard' @(196, 12, 180, -100) @(30, 38, 40)
$programTitle = New-PanelLabel 'Обновление пульта' -Heading
$programCard.Controls.Add($programTitle, 0, 0)
$programCard.SetColumnSpan($programTitle, 2)
$gatewayHelp = New-PanelLink 'gatewayHelp' 'После обновления плагина →'
$gatewayHelp.Add_LinkClicked({
    [void][Windows.Forms.MessageBox]::Show($form,
        "Запущенный шлюз Hermes может продолжать работу со старой версией плагина.`r`n`r`n" +
        "1. Завершите задачи и закройте чаты Hermes.`r`n" +
        "2. В терминале выполните hermes gateway stop и проверьте запрос подтверждения. Остановка временно прервёт работу мессенджеров.`r`n" +
        "3. Откройте новый чат. Если пользуетесь мессенджерами, снова запустите шлюз.",
        'Как применить обновление плагина', 'OK', 'Information')
})
$programCard.Controls.Add($gatewayHelp, 2, 0)
$programCard.SetColumnSpan($gatewayHelp, 2)
$programStatus = New-PanelLabel 'Ожидается проверка обновлений.'
$programStatus.AutoEllipsis = $true
$programCard.Controls.Add($programStatus, 0, 1)
$programCard.SetColumnSpan($programStatus, 4)
$updateButton = New-PanelButton 'Проверить обновления' { Start-PanelUpdate }
$updateButton.Enabled = $false
$restartButton = New-PanelButton 'Перезапустить пульт' { Restart-PanelAfterUpdate }
$restartButton.Visible = $false
$programCard.Controls.Add($updateButton, 0, 2)
$programCard.Controls.Add($restartButton, 2, 2)
$diagnosticLink = New-PanelLink 'diagnosticLink' 'Диагностика →'
$diagnosticLink.Add_LinkClicked({ & $panelNavigation.OpenDiagnostics; [void]$diagnosticBack.Focus() })
$stateLayout.Controls.Add($exchangeCard, 0, 0)
$stateLayout.Controls.Add($programCard, 0, 2)
$stateLayout.Controls.Add($diagnosticLink, 0, 4)

$clearProjects = New-PanelButton 'Очистить список проектов' {
    try {
        if (Test-Path -LiteralPath $settingsFile -PathType Leaf) {
            Remove-Item -LiteralPath $settingsFile -ErrorAction Stop
        }
        $projectPicker.Items.Clear()
        $projectPicker.Text = ''
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show($form, $_.Exception.Message, 'Hermes TIIT')
    }
}
$recentCard.Controls.Add($clearProjects, 0, 1)

$panelMessage = New-PanelLabel 'Ожидание проверки обновлений…'
$panelMessage.Name = 'panelMessage'
$panelMessage.Margin = [System.Windows.Forms.Padding]::new(10, 0, 8, 0)
$panelMessage.AutoEllipsis = $true
$experienceMessage = New-PanelLabel 'Ожидание синхронизации опыта…'
$experienceMessage.Name = 'experienceMessage'
$experienceMessage.Margin = [System.Windows.Forms.Padding]::new(8, 0, 10, 0)
$experienceMessage.AutoEllipsis = $true
$panelHints.SetToolTip($prepareButton, $prepareButton.AccessibleDescription)
$experienceMessage.Add_TextChanged({
    $exchangeStatus.Text = $experienceMessage.Text
    $panelHints.SetToolTip($exchangeStatus, $exchangeStatus.Text)
})
$panelHints.SetToolTip($workMessage, $workMessage.Text)
$workMessage.Add_TextChanged({ $panelHints.SetToolTip($workMessage, $workMessage.Text) })
$panelNavigation.Targets = @{
    Preparation = @{ Page = 'Settings'; Card = $prepareCard; Control = $prepareButton }
    Model = @{ Page = 'Settings'; Card = $modelConnectCard; Control = $modelWizard }
    Accounts = @{ Page = 'Settings'; Card = $accountsCard; Control = $connect }
    Sync = @{ Page = 'State'; Card = $exchangeCard; Control = $experienceButton }
    Update = @{ Page = 'State'; Card = $programCard; Control = $updateButton }
    Restart = @{ Page = 'State'; Card = $programCard; Control = $restartButton }
}
$messageGrid = New-PanelGrid @(-50, -50) @(-100)
$messageGrid.Name = 'globalMessageBar'
$messageGrid.Margin = [System.Windows.Forms.Padding]::new(0, 4, 0, 4)
$messageGrid.BackColor = [System.Drawing.Color]::FromArgb(228, 235, 244)
$messageGrid.Controls.Add($panelMessage, 0, 0)
$messageGrid.Controls.Add($experienceMessage, 1, 0)
$contentHost.Controls.Add($messageGrid, 0, 3)
$prepareState.Watch = New-Object System.Windows.Forms.Timer
$prepareState.Watch.Interval = 200
$prepareState.Watch.Add_Tick({
    $process = $prepareState.Process
    if (!$process -or !$process.HasExited -or !$prepareState.Output.IsCompleted -or !$prepareState.Errors.IsCompleted) { return }
    $prepareState.Watch.Stop()
    $response = $null
    try {
        $response = ConvertFrom-Json -InputObject $prepareState.Output.Result -ErrorAction Stop
        Initialize-TiitProcessEnvironment
        $panelEnvironment.HermesAvailable = $null -ne (Get-Command hermes -CommandType Application -ErrorAction SilentlyContinue)
        Show-PanelPreparationResult $response $process.ExitCode
    } catch {
        Set-PanelPreparationMessage 'Не удалось прочитать результат подготовки Hermes TIIT.'
    } finally {
        Finish-PanelPreparation
    }
    if ($response -and $response.ok -eq $true -and $response.ready -eq $true -and $accountState.Refresh) {
        & $accountState.Refresh
    } else {
        Request-PanelAccounts
    }
    if ($diagnosticLayout.Visible -and $updateState.StatusRefresh) { & $updateState.StatusRefresh 'Details' }
})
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
        $programStatus.Text = if ($updateState.RestartRequired) { 'Обновление установлено. Перезапустите пульт.' } else { $panelMessage.Text }
        $panelHints.SetToolTip($programStatus, $programStatus.Text)
        if ($updateState.StartupRun -or $experienceState.Queued) { Start-ExperienceSync -Automatic }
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
    $succeeded = $false
    try {
        $raw = $experienceState.Output.Result.Trim()
        $stderr = $experienceState.Errors.Result.Trim()
        if ($raw) { $response = ConvertFrom-Json -InputObject $raw -ErrorAction Stop }
        if ($process.ExitCode -eq 0 -and $response -and $response.ok) {
            $succeeded = $true
            $experienceState.LastSuccess = Get-Date
            $experienceButton.Text = 'Синхронизировать с GitHub'
            $detail = [string]$response.message
            if (!$detail) { $detail = 'Синхронизация завершена.' }
            $experienceMessage.Text = $detail
            $panelHints.SetToolTip($experienceMessage, $detail)
        } else {
            if ($response -and $response.message) { $detail = [string]$response.message }
            if ($stderr) { $detail = (@($detail, $stderr) | Where-Object { $_ }) -join "`r`n" }
            if (!$detail) { $detail = 'Не удалось синхронизировать опыт.' }
            $experienceMessage.Text = if ($stderr -match '(?m)^experience\.ps1: remote-auth\s*$') {
                'Войдите в GitHub, затем нажмите «Повторить обмен».'
            } else { ($detail -split '\r?\n', 2)[0] }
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
        if (!$succeeded) {
            $experienceButton.Text = 'Повторить обмен'
            $exchangeStatus.Text = $experienceMessage.Text
        }
        Set-PanelExperienceSchedule $succeeded
        if ($succeeded -and $skillsPanelAvailable) {
            $skillCatalogState.RefreshAfter = [DateTime]::MinValue
            Start-TiitSkillCatalog -Force
        }
        $experienceState.Running = $false
        $experienceState.Process = $null
        $experienceState.Output = $null
        $experienceState.Errors = $null
        $process.Dispose()
        $experienceButton.Enabled = !$updateState.Running
        if ($skillSyncButton) { $skillSyncButton.Enabled = $experienceButton.Enabled }
        Update-ExperienceArchiveControl
    }
})
$experienceState.RetryWatch = New-Object System.Windows.Forms.Timer
$experienceState.RetryWatch.Interval = 60000
$experienceState.RetryWatch.Add_Tick({ Invoke-PanelExperienceTick })
$experienceState.RetryWatch.Start()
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
$projectPicker.Add_TextChanged({
    Stop-PanelWork
    $workState.OfferRetry = $false
    $unattended.Checked = $false
    Set-PanelActionLink $workIssueLink '' ''
    Set-PanelActionLink $studyIssueLink '' ''
    $studyFeedback.Text = ''
    $studyComment.Clear()
})
$providerPicker.Add_SelectedIndexChanged({ if (!$accountState.FillingDefaults) { Stop-PanelWork; $workState.OfferRetry = $false } })
$modelId.Add_TextChanged({ if (!$accountState.FillingDefaults) { Stop-PanelWork; $workState.OfferRetry = $false }; Update-AccountControls })
Update-AccountControls
Add-PanelStatus
Set-PanelPage 'Project'
$form.ActiveControl = $projectPicker
foreach ($control in $form.Controls) { Watch-PanelInteraction $control }

if (!$panelEnvironment.HermesAvailable -and !(Test-Path -LiteralPath $prepareScriptPath -PathType Leaf)) {
    $form.Add_Shown({
        [void][System.Windows.Forms.MessageBox]::Show(
            $form,
            'Hermes CLI не найден. Установите Hermes Agent и перезапустите пульт.',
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
        if ($panelEnvironment.HermesAvailable) {
            Start-PanelUpdate -Startup
        } else {
            $panelMessage.Text = 'Hermes CLI не найден.'
            if ($updateState.StatusRefresh) { & $updateState.StatusRefresh }
            if (Test-Path -LiteralPath $prepareScriptPath -PathType Leaf) {
                Set-PanelPreparationMessage 'Нажмите «Подготовить Hermes TIIT», чтобы установить недостающий Hermes.'
            }
        }
    })
    [void]$form.ShowDialog()
} finally {
    try { Save-ModelChoice } catch { Write-Warning 'Не удалось сохранить последний выбор модели.' }
    $accountWatch.Stop()
    $accountWatch.Dispose()
    $accountListWatch.Stop()
    $accountListWatch.Dispose()
    $studyState.Watch.Stop()
    $studyState.Watch.Dispose()
    if ($studyState.Process) { $studyState.Process.Dispose() }
    $auditState.Watch.Stop()
    $auditState.Watch.Dispose()
    if ($auditState.Process) { $auditState.Process.Dispose() }
    $mcpState.Watch.Dispose()
    $maxWatch.Dispose()
    if ($mcpState.Process) { $mcpState.Process.Dispose() }
    foreach ($chat in $workState.Chats) { $chat.Dispose() }
    if ($accountList.Process) { $accountList.Process.Dispose() }
    $prepareState.Watch.Stop()
    $prepareState.Watch.Dispose()
    if ($prepareState.Process) { $prepareState.Process.Dispose() }
    if ($accountState.Flow) { $accountState.Flow.Dispose() }
    $modelHint.Dispose()
    $panelHints.Dispose()
    $form.Dispose()
    if ($brandBitmap) { $brandBitmap.Dispose() }
    if ($brandIcon) { $brandIcon.Dispose() }
}
