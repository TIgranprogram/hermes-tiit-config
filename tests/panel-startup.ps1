#requires -Version 5.1
[CmdletBinding()]
param([string]$PreviewDirectory)

$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$testRoot = Join-Path $env:TEMP ('hermes-tiit-panel-startup ' + [guid]::NewGuid().ToString('N') + ' Ж')
$localData = Join-Path $testRoot 'isolated local app data'
$fakeHome = Join-Path $testRoot 'fake user home'
$fakeBin = Join-Path $localData 'hermes\bin'
$fixtureHermes = Join-Path $fakeBin 'hermes.exe'
$logPath = Join-Path $testRoot 'thread-exception.log'
$scriptPath = Join-Path $testRoot 'panel isolated.ps1'
$process = $null

function Assert-True([bool]$Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}

function Test-McpPickerFallback {
    # Load just the dispatcher. No real Hermes process, profile or console prompt.
    $tree = [Management.Automation.Language.Parser]::ParseFile((Join-Path $repoRoot 'setup.ps1'), [ref]$null, [ref]$null)
    $libraryChat = $tree.Extent.Text -split 'elseif \(\$Action -eq ''LibraryChat''\) \{', 2
    Assert-True ($libraryChat.Count -eq 2) 'Missing library chat action.'
    $branch = ($libraryChat[1] -split '(?m)^    \} elseif', 2)[0]
    Assert-True ($branch -notmatch '--skills|--query|\$chatOptions[^\r\n]*\$SkillId' -and $branch -match 'внешние данные') 'An MCP package could be preloaded as instructions.'
    $dispatcher = $tree.Find({param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Open-TiitMcpCatalog'
    }, $false)
    . ([scriptblock]::Create($dispatcher.Extent.Text))
    $Pause = $false
    $calls = [Collections.Generic.List[string]]::new()
    function Invoke-HermesChecked([string[]]$Command, [string]$Failure, [switch]$Quiet) {
        $calls.Add(($Command -join ' '))
        if ($Quiet -and $Failure) { return $helpSample }
    }
    $helpSample = 'usage: hermes mcp {add,list,picker,remove}'
    Open-TiitMcpCatalog
    Assert-True (($calls -join '|') -ceq '-p tiit mcp --help|-p tiit mcp picker') 'Available MCP picker was not used.'
    $calls.Clear()
    $helpSample = 'usage: hermes mcp {add,list,remove}. The picker was removed.'
    $hint = (Open-TiitMcpCatalog 6>&1) -join ' '
    Assert-True (($calls -join '|') -ceq '-p tiit mcp --help' -and $hint -match 'mcp list' -and $hint -match 'mcp add --help') 'Unsafe MCP fallback.'
}
Test-McpPickerFallback

$transferSourcePath = Join-Path $repoRoot 'panel-transfer.ps1'
$transferSourceBytes = [IO.File]::ReadAllBytes($transferSourcePath)
$hasTransferBom = $transferSourceBytes.Length -ge 3 -and [BitConverter]::ToString($transferSourceBytes, 0, 3) -ceq 'EF-BB-BF'
Assert-True $hasTransferBom 'panel-transfer.ps1 must use UTF-8 with BOM for Windows PowerShell 5.1.'
$transferTokens = $null
$transferErrors = $null
$null = [Management.Automation.Language.Parser]::ParseFile($transferSourcePath, [ref]$transferTokens, [ref]$transferErrors)
Assert-True (!$transferErrors.Count) ("The original panel-transfer.ps1 cannot be parsed: " + ($transferErrors.Message -join ' | '))

try {
    foreach ($directory in @($testRoot, $localData, $fakeHome, $fakeBin, (Join-Path $fakeHome 'profiles\tiit\memories'))) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    $source = [IO.File]::ReadAllText((Join-Path $repoRoot 'panel.ps1'), [Text.Encoding]::UTF8)
    $specialFolder = '[Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)'
    $isolatedFallback = "'{0}'" -f $localData.Replace("'", "''")
    if (!$source.Contains($specialFolder)) { throw 'Panel fallback expression changed; update the isolated test shim.' }
    $source = $source.Replace($specialFolder, $isolatedFallback)
    $webCopy = '[Windows.Forms.Clipboard]::SetText($copyText)'
    Assert-True (!$source.Contains('Start-Process -FilePath $origin') -and $source.Contains($webCopy)) 'Missing browser or clipboard shim.'
    $source = $source.Replace($webCopy, '$smokeState.CopiedSite = $copyText')
    $maxScript = [IO.File]::ReadAllText((Join-Path $repoRoot 'max-browser.ps1'))
    # Concurrent smoke runs and live profile checks must never share a named mutex.
    $mutexPrefix = 'Local\HermesTIIT.Web.'
    Assert-True ($maxScript.Contains($mutexPrefix)) 'Missing browser lock shim.'
    $maxScript = $maxScript.Replace($mutexPrefix, ('Local\TiitSmoke.' + [guid]::NewGuid().ToString('N') + '.'))
    $launchMax = '$browserProcess = [Diagnostics.Process]::Start($launch)'
    Assert-True ($maxScript.Contains($launchMax)) 'Missing dedicated browser launch shim.'
    $maxScript = $maxScript.Replace($launchMax, '$smokeState.MaxLaunch = $launch; $browserProcess = New-Object Diagnostics.Process')
    $maxScript = $maxScript -replace '(?m)^    \$roots = .*$', '    $$roots = @($$base)'
    $maxScript = $maxScript -replace '(?m)^    \$browsers = Get-CimInstance .*$', '    $$browsers = $$smokeState.Browsers'
    $maxScript = $maxScript -replace '(?m)^        \$process = Get-Process .*$', '        $$process = $$instance'
    $maxScript = $maxScript.Replace('Show-TiitMaxWindow $process.MainWindowHandle', '$smokeState.FocusRequest = $process.MainWindowHandle')
    Assert-True (!$maxScript.Contains('Get-CimInstance') -and !$maxScript.Contains('Get-Process') -and $maxScript.Contains('$smokeState.FocusRequest =')) 'Missing browser isolation shim.'
    $fixturePlugin = Join-Path $testRoot 'plugins\tiit-learning'
    [void][IO.Directory]::CreateDirectory($fixturePlugin)
    Copy-Item -LiteralPath (Join-Path $repoRoot 'plugins\tiit-learning\max-status.ps1') -Destination $fixturePlugin
    $fakeChrome = Join-Path $localData 'Google\Chrome\Application'
    [void][IO.Directory]::CreateDirectory($fakeChrome)
    [IO.File]::WriteAllText((Join-Path $fakeChrome 'chrome.exe'), '')
    [IO.File]::WriteAllText((Join-Path $testRoot 'max-browser.ps1'), $maxScript, [Text.UTF8Encoding]::new($true))
    $folderDialog = "[TiitProjectFolderDialog]::Pick(`$form.Handle, `$selectedPath, 'Папка проекта', 'Выбрать папку')"
    if (!$source.Contains($folderDialog)) { throw 'Folder picker shim not found.' }
    $source = $source.Replace($folderDialog, '$smokeState.Pick')
    $projectProbe = '$project = Get-Item -LiteralPath $projectPath -ErrorAction SilentlyContinue'
    Assert-True ($source.Contains($projectProbe)) 'Project folder validation shim not found.'
    $source = $source.Replace($projectProbe, @'
if ($projectPath -ceq $smokeState.NetworkProject) {
    $project = [pscustomobject]@{ FullName = $projectPath; PSIsContainer = $true; PSProvider = @{ Name = 'FileSystem' } }
} else {
    $project = Get-Item -LiteralPath $projectPath -ErrorAction SilentlyContinue
}
'@)
    $source = $source.Replace("`$ErrorActionPreference = 'Stop'", "`$ErrorActionPreference = 'Stop'`r`nif (`$env:LOCALAPPDATA) { throw 'LOCALAPPDATA was not cleared in the isolated child.' }")

    $labelSmoke = @'
if ($dialog.Name -eq 'accountLabelDialog') {
    if (!$Rename) { return 'Команда QA' }
    $dialog.Opacity = 0.0
    $dialog.Add_Shown({
        if ($label.Text -ne 'Вымышленный рабочий') { throw 'Rename did not open with the label of the second account.' }
        $value = [IO.File]::ReadAllText((Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'rename.input'))
        if ($value -eq 'cancel') {
            $label.Text = 'Отменённое название'
            $cancel.PerformClick()
        } else {
            $label.Text = $value
            $continue.PerformClick()
        }
    })
}
'@
    $showLabel = 'if ($dialog.ShowDialog($Owner) -eq [Windows.Forms.DialogResult]::OK) {'
    $source = $source.Replace($showLabel, ($labelSmoke + "`r`n" + $showLabel))
    $removeSmoke = @'
if ($dialog.Name -eq 'accountRemovalDialog') {
    $dialog.Opacity = 0.0
    $dialog.Add_Shown({
        if ($dialog.AcceptButton -ne $cancel -or $dialog.CancelButton -ne $cancel -or
            $dialog.ActiveControl -ne $cancel -or $description.Text -notmatch '«Совпавшее имя QA».+профиля tiit' -or
            $description.Text -notmatch 'Остальные подключения сохранятся' -or
            $description.Text -notmatch 'закройте открытые чаты tiit') {
            throw 'Removal confirmation did not name the account, explain the impact and default to cancellation.'
        }
        $longText = $description.Text.Replace('Совпавшее имя QA', ('Ш' * 120))
        $textBounds = [Drawing.Size]::new($description.Width, [int]::MaxValue)
        $needed = [Windows.Forms.TextRenderer]::MeasureText($longText, $description.Font, $textBounds,
            [Windows.Forms.TextFormatFlags]'WordBreak, TextBoxControl')
        if ($needed.Height -gt $description.Height) { throw 'The removal confirmation clips a long account label.' }
        $choice = [IO.File]::ReadAllText((Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'remove.input'))
        if ($choice -eq 'cancel') { $dialog.AcceptButton.PerformClick() }
        else { $accept.PerformClick() }
    })
}
'@
    $showRemoval = 'try { return $dialog.ShowDialog($Owner) -eq [Windows.Forms.DialogResult]::OK }'
    $source = $source.Replace($showRemoval, ($removeSmoke + "`r`n" + $showRemoval))
    $dialogSmoke = @'
if ($dialog.Name -eq 'accountListDialog') {
    $dialog.Opacity = 0.0
    $removeInput = Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'remove.input'
    $removedPath = Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'removed-account'
    $removalMode = Test-Path -LiteralPath (Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'duplicate-removal-test')
    $renameSmoke = @{ Step = $(if ($removalMode) { 3 } else { 0 }) }
    $renameInput = Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'rename.input'
    $renamedPath = Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'renamed-account'
    $renameWatch = New-Object Windows.Forms.Timer
    $renameWatch.Interval = 100
    $renameWatch.Add_Tick({
        if ($liveAccounts.Process) { return }
        $renameWatch.Stop()
        try {
            switch ($renameSmoke.Step) {
                0 {
                    $bounds = $list.ClientRectangle
                    if ($bounds.Height -lt 100 -or
                        $list.Columns[0].Width + $list.Columns[1].Width -gt $bounds.Width -or
                        $rename.Width -lt $rename.GetPreferredSize([Drawing.Size]::Empty).Width -or
                        $remove.Width -lt $remove.GetPreferredSize([Drawing.Size]::Empty).Width -or
                        $apply.Right -gt $actions.ClientSize.Width -or $close.Right -gt $actions.ClientSize.Width) {
                        throw "Clipped account dialog. List $bounds, columns $($list.Columns[0].Width)/$($list.Columns[1].Width), rename $($rename.Width)/$($rename.GetPreferredSize([Drawing.Size]::Empty).Width), apply right $($apply.Right), close right $($close.Right), actions width $($actions.ClientSize.Width)."
                    }
                    if ($list.Items.Count -ne 3 -or $list.SelectedItems.Count -ne 1 -or
                        $list.SelectedItems[0].Text -ne 'Вымышленный личный' -or
                        $list.Items[2].SubItems[1].Text -notmatch 'общий профиль' -or
                        $note.Text -notmatch 'может выбрать другой') {
                        throw 'The account list is missing its names, confirmed default, inherited scope or fallback guidance.'
                    }
                    $list.Items[0].Selected = $false
                    $list.Items[2].Selected = $true
                    if ($apply.Enabled -or $rename.Enabled -or $remove.Enabled -or
                        $note.Text -notmatch 'Унаследованное подключение нельзя удалить') {
                        throw 'An inherited account was actionable or the removal restriction was missing.'
                    }
                    $list.Items[2].Selected = $false
                    $list.Items[1].Selected = $true
                    if (!$apply.Enabled -or !$rename.Enabled) { throw 'A local named account was not selectable.' }

                    [IO.File]::WriteAllText($renameInput, 'cancel')
                    $rename.PerformClick()
                    if ($liveAccounts.Process -or (Test-Path -LiteralPath $renamedPath) -or
                        $list.Items[1].Text -ne 'Вымышленный рабочий') {
                        throw 'Cancelling Rename changed the selected account.'
                    }

                    [IO.File]::WriteAllText($renameInput, 'Причина отказа')
                    $rename.PerformClick()
                    if (!$liveAccounts.Process -or $liveAccounts.Action -ne 'Rename' -or $rename.Enabled) {
                        throw 'Rename did not start a protected background operation.'
                    }
                    $renameSmoke.Step = 1
                    $renameWatch.Start()
                }
                1 {
                    if (Test-Path -LiteralPath $renamedPath) { throw 'The refused Rename wrote a new label.' }
                    if ($list.Items[1].Text -ne 'Вымышленный рабочий' -or
                        $note.Text -notmatch 'Hermes не подтвердил новое название') {
                        throw 'Rename refusal did not preserve the old label and show an error.'
                    }
                    [IO.File]::WriteAllText($renameInput, 'Команда  QA')
                    $rename.PerformClick()
                    if ($list.Items[1].Text -ne 'Вымышленный рабочий' -or $rename.Enabled) {
                        throw 'The new label appeared before the native response.'
                    }
                    $renameSmoke.Step = 2
                    $renameWatch.Start()
                }
                2 {
                    if ($list.Items[1].Text -ne 'Команда QA' -or $list.SelectedItems[0].Text -ne 'Команда QA' -or
                        $note.Text -notmatch 'Новое название аккаунта сохранено' -or
                        !$list.Items[0].Tag.preferred -or $list.Items[1].Tag.preferred -or
                        [IO.File]::ReadAllText($renamedPath) -ne 'Команда QA') {
                        throw 'Rename did not update the second row in the same list while preserving priority.'
                    }
                    $apply.PerformClick()
                }
                3 {
                    if ($list.Items[0].Text -ne $list.Items[1].Text -or $list.Items[1].Tag.id -ne 'codex-b' -or
                        $list.SelectedItems[0].Tag.id -ne 'codex-b' -or !$remove.Enabled) {
                        throw 'The second duplicate was not selected for removal.'
                    }
                    [IO.File]::WriteAllText($removeInput, 'cancel')
                    $remove.PerformClick()
                    if ($liveAccounts.Process -or (Test-Path -LiteralPath $removedPath) -or $list.Items.Count -ne 3) {
                        throw 'Cancelling Remove changed the list.'
                    }
                    [IO.File]::WriteAllText($removeInput, 'refuse')
                    $remove.PerformClick()
                    if (!$liveAccounts.Process -or $liveAccounts.Action -ne 'Remove' -or
                        $remove.Enabled -or $rename.Enabled -or $apply.Enabled) {
                        throw 'Remove did not start a protected background operation.'
                    }
                    $renameSmoke.Step = 4
                    $renameWatch.Start()
                }
                4 {
                    if ((Test-Path -LiteralPath $removedPath) -or $list.Items.Count -ne 3 -or
                        $note.Text -notmatch 'Подключение защищено тестовым условием') {
                        throw 'Remove refusal did not preserve the old list with a reason.'
                    }
                    [IO.File]::WriteAllText($removeInput, 'accept')
                    $remove.PerformClick()
                    if ($list.Items.Count -ne 3 -or $remove.Enabled) {
                        throw 'The selected row disappeared before native confirmation.'
                    }
                    $renameSmoke.Step = 5
                    $renameWatch.Start()
                }
                5 {
                    if ($list.Items.Count -ne 2 -or $list.Items[0].Tag.id -ne 'codex-a' -or
                        $list.Items[0].Text -ne 'Совпавшее имя QA' -or !$list.Items[0].Tag.preferred -or
                        $list.Items[1].Tag.id -ne 'codex-root' -or
                        [IO.File]::ReadAllText($removedPath) -ne 'openai-codex|codex-b|profile' -or
                        $note.Text -notmatch 'Подключение удалено, но его локальное название не удалось очистить' -or
                        $remove.Enabled -or $apply.Enabled) {
                        throw 'Removal did not refresh the open list and preserve the first duplicate.'
                    }
                    $close.PerformClick()
                }
            }
        } catch {
            [IO.File]::AppendAllText($env:HERMES_TIIT_PANEL_TEST_EXCEPTION_LOG, ($_ | Out-String))
            $dialog.Close()
        }
    }.GetNewClosure())
    $dialog.Add_FormClosed({
        $renameWatch.Stop()
        $renameWatch.Dispose()
    }.GetNewClosure())
    $dialog.Add_Shown({ $renameWatch.Start() }.GetNewClosure())
}
'@
    $source = $source.Replace('if ($dialog.ShowDialog($form) -eq [Windows.Forms.DialogResult]::OK) { $target = $dialog.Tag }',
        ($dialogSmoke + "`r`n" + 'if ($dialog.ShowDialog($form) -eq [Windows.Forms.DialogResult]::OK) { $target = $dialog.Tag }'))
    $confirmSignature = 'function Confirm-PanelChat([string]$Title, [string]$Message) {'
    $confirmationProbe = '    $smokeState.ConfirmationTitle = $Title; $smokeState.ConfirmationMessage = $Message; return $smokeState.Confirm'
    $source = $source.Replace($confirmSignature, ($confirmSignature + [Environment]::NewLine + $confirmationProbe))
    $source = $source.Replace('[Diagnostics.Process]::Start($auditInfo)',
        '(& { $auditInfo.WindowStyle = "Hidden"; [Diagnostics.Process]::Start($auditInfo) })')
    $loginFixture = @'
(& {
    if (!$loginInfo.UseShellExecute -or $loginInfo.Arguments -notmatch '(^|\s)-NoExit(\s|$)') {
        throw 'The GitHub login terminal was not configured for interactive use.'
    }
    $loginInfo.WindowStyle = 'Hidden'
    $loginInfo.Arguments = $loginInfo.Arguments -replace '(^|\s)-NoExit(?=\s|$)', ''
    $fixtureLoginProcess = [Diagnostics.Process]::Start($loginInfo)
    if (!$fixtureLoginProcess.WaitForExit(5000)) {
        $fixtureLoginProcess.Kill()
        [void]$fixtureLoginProcess.WaitForExit(5000)
        $fixtureLoginProcess.Dispose()
        throw 'The local GitHub login fixture did not exit.'
    }
    $fixtureLoginProcess
})
'@
    $source = $source.Replace('[Diagnostics.Process]::Start($loginInfo)', $loginFixture)
    $source = $source.Replace('Start-Process -FilePath $executable -ArgumentList $commandLine',
        'Start-Process -WindowStyle Hidden -FilePath $executable -ArgumentList $commandLine')
    $source = $source.Replace('[Diagnostics.Process]::Start($workInfo)', '(& { if (!$workInfo.UseShellExecute) { throw "Hidden console inherited" }; $workInfo.WindowStyle = "Hidden"; [Diagnostics.Process]::Start($workInfo) })')
    $source = $source.Replace('[void][System.Windows.Forms.MessageBox]::Show($form, $_.Exception.Message, ''Hermes TIIT'')',
        '[IO.File]::WriteAllText((Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT ''panel-action-error''), $_.Exception.Message)')
    $studyLaunchDiagnostics = @'
[IO.File]::WriteAllText((Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'study.launch'),
    (ConvertTo-Json -Compress -InputObject @{
        file = $studyStartInfo.FileName; arguments = $studyStartInfo.Arguments
        workingDirectory = $studyStartInfo.WorkingDirectory
    }))
$studyStartInfo.WindowStyle = 'Hidden'
# Exercise the command and working directory construction without contacting SMB.
if ($studyStartInfo.WorkingDirectory -ceq $smokeState.NetworkProject) {
    $studyStartInfo.WorkingDirectory = Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'Исходный проект [QA]'
}
'@
    $launchStudy = '$studyState.Process = [Diagnostics.Process]::Start($studyStartInfo)'
    $source = $source.Replace($launchStudy, ($studyLaunchDiagnostics + [Environment]::NewLine + $launchStudy))
    $studyExitDiagnostics = @'
[IO.File]::WriteAllText((Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'study.exit'), [string]$process.ExitCode)
'@
    $studyExitWatch = '    $studyState.Process = $null'
    $source = $source.Replace($studyExitWatch, ($studyExitDiagnostics + [Environment]::NewLine + $studyExitWatch))
    $threadHandler = @'
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

public static class TiitPanelBrandingProbe
{
    [DllImport("shell32.dll", ExactSpelling = true)]
    public static extern int GetCurrentProcessExplicitAppUserModelID(out IntPtr appId);

    [DllImport("user32.dll", ExactSpelling = true)]
    public static extern IntPtr SendMessageW(IntPtr window, uint message, UIntPtr wParam, IntPtr lParam);
}
"@
$appId = [IntPtr]::Zero
try {
    [Runtime.InteropServices.Marshal]::ThrowExceptionForHR(
        [TiitPanelBrandingProbe]::GetCurrentProcessExplicitAppUserModelID([ref]$appId))
    if ([Runtime.InteropServices.Marshal]::PtrToStringUni($appId) -cne 'TIIT.Hermes.Panel') {
        throw 'The panel process did not set its own AppUserModelID before creating the form.'
    }
} finally { [Runtime.InteropServices.Marshal]::FreeCoTaskMem($appId) }
[System.Windows.Forms.Application]::add_ThreadException({
    param($sender, $eventArgs)
    $stack = ''
    if ($eventArgs.Exception -is [System.Management.Automation.RuntimeException]) {
        $stack = $eventArgs.Exception.ErrorRecord.ScriptStackTrace
    }
    [IO.File]::AppendAllText($env:HERMES_TIIT_PANEL_TEST_EXCEPTION_LOG,
        ($eventArgs.Exception.ToString() + "`r`n" + $stack + "`r`n"))
})
'@
    $source = $source.Replace('Add-Type -AssemblyName System.Windows.Forms',
        "Add-Type -AssemblyName System.Windows.Forms`r`n$threadHandler")
    $source = $source.Replace('$form.Text =',
        '$form.Opacity = 0.0' + "`r`n" + '$form.ShowInTaskbar = $false' + "`r`n" + '$form.Text =')
    $showDialog = '[void]$form.ShowDialog()'
    $showIndex = $source.LastIndexOf($showDialog, [StringComparison]::Ordinal)
    if ($showIndex -lt 0) { throw 'Could not locate the panel message loop.' }
    $catalogSmoke = @'
$smokeState = @{
    PhaseClock = [Diagnostics.Stopwatch]::new()
    Stage = 0; Preparation = 0; Tools = 0; Accounts = 0; Study = 0
    LastPhase = ''; LastStatus = ''; TransferStep = 0; TransferAction = ''
    TransferClock = [Diagnostics.Stopwatch]::new(); TransferDialog = $null; Failed = $false
}
$smokeProgress = Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'panel.progress'
$smokeWatch = New-Object System.Windows.Forms.Timer
$smokeWatch.Interval = 100
$smokeWatch.Add_Tick({
    try {
        # One deadline per confirmed test step, rather than one for the entire startup sequence.
        $phase = '{0}/{1}/{2}/{3}/{4}/{5}/{6}' -f $smokeState.Stage, $smokeState.Preparation, $smokeState.Tools,
            $smokeState.Accounts, $smokeState.Study, $smokeState.Work, $smokeState.TransferStep
        if ($phase -cne $smokeState.LastPhase) {
            $smokeState.LastPhase = $phase
            $smokeState.PhaseClock.Restart()
        }
        $prepareProcess = $prepareState.Process
        $prepareStatus = if ($prepareProcess) {
            'exited={0}, stdout ready={1}, stderr ready={2}' -f $prepareProcess.HasExited,
                $prepareState.Output.IsCompleted, $prepareState.Errors.IsCompleted
        } else { 'idle' }
        $status = 'stage={0}; update running={1}, message={2}; experience running={3}, message={4}; catalogue running={5}, message={6}; preparation={7} ({8}), message={9}; tools={10}; accounts={11}; transfer={12} ({13})' -f
            $smokeState.Stage, $updateState.Running, $panelMessage.Text, $experienceState.Running, $experienceMessage.Text,
            [bool]$skillCatalogState.Process, $skillCatalogMessage.Text, $smokeState.Preparation, $prepareStatus,
            $prepareMessage.Text, $smokeState.Tools, $smokeState.Accounts, $smokeState.TransferStep, $smokeState.TransferAction
        $stepClock = if ($smokeState.Stage -eq 6 -and $smokeState.TransferDialog -and $smokeState.TransferStep) {
            $smokeState.TransferClock
        } else { $smokeState.PhaseClock }
        if ($smokeState.LastStatus -ne $status) {
            $progressLine = '[{0} ms into step] {1}{2}' -f $stepClock.ElapsedMilliseconds, $status, [Environment]::NewLine
            [IO.File]::AppendAllText($smokeProgress, $progressLine)
            $smokeState.LastStatus = $status
        }
        if ($stepClock.Elapsed.TotalSeconds -ge 30) { throw "Timed out waiting for $status" }
        Invoke-CatalogSmokeStep
    } catch {
        [IO.File]::AppendAllText($env:HERMES_TIIT_PANEL_TEST_EXCEPTION_LOG, ($_ | Out-String))
        $smokeWatch.Stop()
        $smokeState.Failed = $true
        if ($smokeState.TransferDialog) {
            if (!$transferState.Busy) { $smokeState.TransferDialog.Close() }
            return
        }
        if ($prepareState.Process) { [void]$prepareState.Process.WaitForExit(5000); Finish-PanelPreparation }
        if ($studyState.Process -and !$studyState.Process.WaitForExit(5000)) {
            $studyState.Process.Kill()
            [void]$studyState.Process.WaitForExit(5000)
        }
        $form.Close()
    }
})
function Invoke-CatalogSmokeStep {
    if ($smokeState.Stage -eq 0) {
        $experienceStarted = Test-Path -LiteralPath (Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'experience.started')
        if ($experienceStarted -and !$updateState.Running -and !$experienceState.Running -and !$accountState.Reading) {
            if ($smokeState.Tools -eq 0 -and $smokeState.Sync -eq 0 -and ($panelMessage.Text -ne 'synthetic update' -or $experienceMessage.Text -ne 'synthetic experience')) {
                throw 'The panel did not report both fixture processes as successful.'
            }
            if ($modelWizard.Text -ne 'Настроить модель…') { throw 'Unexpected model setup button label.' }
            if ($modelHint.GetToolTip($modelWizard) -notmatch 'терминале.*(?:\r?\n).+профиле tiit') {
                throw 'The model setup tooltip is missing its terminal and profile guidance.'
            }
            $requiredWidth = $modelWizard.GetPreferredSize([Drawing.Size]::Empty).Width
            if ($requiredWidth -gt $modelWizard.Width) {
                throw "Model setup needs $requiredWidth px but has $($modelWizard.Width) px."
            }
            if ($smokeState.Work -ne 'Done') { Test-WorkStart; return }
            if (!((Test-PanelUpdatesSmoke) -eq 'Done')) { return }
            if (!((Test-PanelPreparationSmoke) -eq 'Done')) { return }
            if ($smokeState.Study -eq 0) {
                if (!((Test-PanelToolsSmoke) -eq 'Done')) { return }
                if (!((Test-PanelAccountsSmoke) -eq 'Done')) { return }
            }
            if (!((Test-PanelStudySmoke) -eq 'Done')) { return }
            Invoke-TestLink $openSkillsLink
            if ($pageHeading.Text -ne 'Опыт' -or !$pageSkills.Visible -or $skillMode.SelectedIndex -ne 2) {
                throw 'The study page did not lead directly to the project history.'
            }
            $skillMode.SelectedIndex = 0
            $smokeState.Stage = 1
        }
        return
    }
    if ($smokeState.Stage -eq 5) {
        $auditRequest = Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'audit.request'
        if ($auditState.Process -or ![IO.File]::Exists($auditRequest)) { return }
        if ([IO.File]::ReadAllText($auditRequest).Trim() -cne 'openai-codex|gpt-6.3-astra||False|0|True' -or
            $panelMessage.Text -ne 'Сеанс проверки навыков завершён.' -or !$skillAuditButton.Enabled) {
            throw 'Audit changed the active model, received a project, ran unprotected or did not report completion.'
        }
        if (!$smokeState.Transfer) {
            Test-PanelTransferSmoke
            $smokeState.Transfer = 'checked'
        }
        $memorySection = $form.Controls.Find('statusSectionPicker', $true)[0]
        $memoryRows = $form.Controls.Find('statusDetails', $true)[0]
        if ($smokeState.Memory -eq 0) {
            $skillMemoryButton.PerformClick()
            $smokeState.Memory = 1
            return
        }
        if (!$memoryRows.Items.Count) { return }
        $memoryFolderLink = $form.Controls.Find('statusFoldermemories', $true)[0]
        if (!$memoryFolderLink.Enabled) { return }
        if (!$diagnosticLayout.Visible -or !$pageState.Visible -or $memorySection.SelectedItem -ne 'ПАМЯТЬ' -or
            $memoryRows.Items[0].Text -ne 'Встроенная память') {
            throw 'The memory button did not scroll to native memory status.'
        }
        [IO.File]::WriteAllText((Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'skills.checked'), 'pass')
        $smokeWatch.Stop()
        $form.Close()
        return
    }
    if (!$skillCatalogState.Loaded -or $skillCatalogState.Process) { return }
    if ($smokeState.Stage -eq 6) { return }
    if ($smokeState.Stage -eq 7) {
        if ($auditState.Process -or $skillList.Nodes['portable'].Nodes['Inventor'].Nodes.Count -ne 4) { return }
        $libraryRequest = Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'library.request'
        if ([IO.File]::ReadAllText($libraryRequest).Trim() -cne 'openai-codex|gpt-6.3-astra||False|0|True' -or
            $panelMessage.Text -ne 'Чат о навыках завершён.' -or !$skillLibraryChat.Enabled) {
            throw 'Library chat used a project or unprotected mode, or failed to refresh on exit.'
        }
        $smokeState.Stage = 4
        $smokeState.LibraryChat = 'checked'
    }
    if ($smokeState.Stage -eq 1) {
        if ($skillList -isnot [Windows.Forms.TreeView] -or $skillList.Nodes['project'].Nodes['abcdef012345'].Text -ne 'Проект QA' -or
            $skillList.Nodes['project'].Nodes['abcdef012345'].Nodes['Чертежи AutoCAD'].Nodes[0].Text -ne 'Проверка слоёв чертежа' -or
            $skillList.Nodes['other'].Nodes['AutoCAD'].Nodes[0].Tag.id -ne 'unknown' -or !$skillList.Nodes['portable']) {
            throw 'The catalogue did not distinguish project, portable and unbound skills.'
        }
        $skillProjectFilter.SelectedIndex = 1
        if ($skillList.Nodes['other'] -or !$skillList.Nodes['project'].Nodes['abcdef012345']) {
            throw 'The project filter kept unbound skills or removed the matching project.'
        }
        $skillProjectFilter.SelectedIndex = 0
        Save-TestPanelPreview 'Skills'
        $skillMode.SelectedIndex = 1
        $scriptNode = $skillList.Nodes['portable'].Nodes['Inventor'].Nodes[0]
        $skillList.SelectedNode = $scriptNode
        if ($scriptNode.Tag.path -ne 'scripts/check-assembly.ps1' -or $skillTitle.Text -notmatch 'Проверка сборки') {
            throw 'The scripts view did not show the saved relative path and owner.'
        }
        Test-SelectedSkillOpen $skillOpenFolder 'OpenSkillFolder' 'assembly'
        $skillMode.SelectedIndex = 0
        $skillCategory.SelectedItem = 'Inventor'
        if ($skillList.Nodes['project'].Nodes.Count -or $skillList.Nodes['other'].Nodes.Count -or
            $skillList.Nodes['portable'].Nodes['Inventor'].Nodes.Count -ne 1 -or $skillList.SelectedNode.Tag.id -ne 'assembly' -or
            $skillSteps.Text -match 'Проверьте пересечения|Проверено при изучении проекта' -or
            $skillTitle.Text -cne 'Проверка сборки' -or $skillSteps.Text -notmatch 'Сопоставляет ограничения' -or
            $skillSteps.Text -notmatch 'Идея для улучшения' -or $skillSteps.Text -notmatch '4591 симв.' -or
            !$skillSteps.ReadOnly -or $skillSteps.ScrollBars -ne 'Vertical') {
            throw 'The category filter or selected read-only details did not render.'
        }
        Test-SelectedSkillOpen $skillOpenFile 'OpenSkillFile' 'assembly'
        $skillCategory.SelectedIndex = 0
        $skillList.SelectedNode = $skillList.Nodes['project'].Nodes['abcdef012345'].Nodes['Чертежи AutoCAD'].Nodes[0]
        Test-SelectedSkillOpen $skillOpenFile 'OpenSkillFile' 'layers' -Missing
        $skillCategory.SelectedItem = 'Inventor'
        if ($env:HERMES_TIIT_PANEL_TEST_PREVIEW) {
            $savedSize = $form.Size
            try {
                $form.Size = [Drawing.Size]::new($savedSize.Width, [Math]::Max(640, $savedSize.Height))
                Save-TestPanelPreview 'SkillCard'
            } finally { $form.Size = $savedSize }
        }
        if ($skillUsageCost.Text -notmatch 'нет данных') { throw 'Unknown cost was not marked as unavailable.' }
        $skillDays.SelectedIndex = 0
        $smokeState.Stage = 2
        return
    }
    if ($smokeState.Stage -eq 2) {
        if ($skillUsageTitle.Text -notmatch '7 дней' -or $skillUsageCost.Text -notmatch 'включено в подписку') {
            throw 'Changing the period did not show the included subscription cost.'
        }
        $skillReload.PerformClick()
        $smokeState.Stage = 3
        return
    }
    if ($smokeState.Stage -eq 3) {
        if ($skillCategory.SelectedItem -ne 'Inventor' -or $skillList.SelectedNode.Tag.id -ne 'assembly' -or
            $skillList.Nodes['portable'].Nodes['Inventor'].Nodes.Count -ne 2 -or $skillUsageCost.Text -notmatch '0[.,]00 USD') {
            throw 'Refresh did not show the new skill and preserve the filter, selection and measured zero.'
        }
        $skillSyncButton.PerformClick()
        if (!$experienceState.Running -or $skillSyncButton.Enabled) { throw 'The catalogue sync shortcut did not start one background exchange.' }
        $smokeState.Stage = 4
        return
    }
    $expectedCount = if ($smokeState.LibraryChat) { 4 } else { 3 }
    if ($skillList.Nodes['portable'].Nodes['Inventor'].Nodes.Count -ne $expectedCount) { return }
    if ($skillCategory.SelectedItem -ne 'Inventor' -or $skillList.SelectedNode.Tag.id -ne 'assembly') {
        throw 'Scheduled refresh did not preserve the filter and selection.'
    }
    if (!$smokeState.History) {
        $form.Size = $form.MinimumSize
        $skillMode.SelectedIndex = 2
        if (!$studyHistoryCard.Visible -or $skillResults.Visible -or $skillCategory.Visible -or !$studyAgainButton.Enabled -or
            $studyAgainButton.GetPreferredSize([Drawing.Size]::Empty).Width -gt $studyAgainButton.Width -or
            $studyAgainButton.Right -gt $studyHistoryActions.ClientSize.Width -or
            !$studyModuleText.ReadOnly -or $studyModuleText.Text -notmatch 'Подтверждено 1 из 3' -or
            $studyModuleText.Text -notmatch 'Модуль Б — Заблокирован' -or $studyModuleText.Text -notmatch 'Модуль В — Изучено по коду' -or
            $studySessionText.Text -notmatch 'прочитан после записи' -or $studySessionText.Text -notmatch 'Создан навык' -or
            $studySessionText.Text -notmatch 'Синтаксис JavaScript — 2' -or $studySessionText.Text -notmatch 'состояние Git' -or
            $studySessionText.Text -notmatch 'Проверен только синтаксис' -or $studySessionText.Text -match 'Есть успешный запуск') {
            throw 'The study history failed to show module, read, write, and verification evidence at minimum size.'
        }
        Save-TestPanelPreview 'StudyHistory'
        $recent = $skillCatalogState.History.sessions[0]
        $originalChecks = $recent.checks
        $recent.checks = @()
        Show-TiitStudyHistory
        if ($studySessionText.Text -notmatch 'Проверки не зафиксированы') { throw 'Read-only work falsely claimed verification.' }
        $recent.checks = @(@{kind='test';count=2})
        $recent.files_changed = 3
        $recent.checks_since_edit = @()
        Show-TiitStudyHistory
        if ($studySessionText.Text -notmatch 'После правок нет подтверждённых проверок' -or $studySessionText.Text -notmatch 'Изменено файлов — 3') {
            throw 'Checks before file edits were presented as current.'
        }
        $recent.checks_since_edit = @('test')
        Show-TiitStudyHistory
        if ($studySessionText.Text -notmatch 'Есть успешный запуск тестов') { throw 'Missing successful test result.' }
        $recent.unconfirmed_checks = @(@{kind='test';count=1})
        Show-TiitStudyHistory
        if ($studySessionText.Text -notmatch 'Без подтверждения · Запуски тестов — 1' -or $studySessionText.Text -match 'Есть успешный запуск') {
            throw 'An inconclusive test run was presented as a complete pass.'
        }
        $recent.failed_checks = @(@{kind='test';count=1;output='private-synthetic-canary'})
        Show-TiitStudyHistory
        if ($studySessionText.Text -notmatch 'Были сбои' -or $studySessionText.Text -notmatch 'Сбой · Запуски тестов — 1' -or
            $studySessionText.Text -match 'private-synthetic-canary|Есть успешный запуск') {
            throw 'A failed validation was hidden or included private output.'
        }
        Save-TestPanelPreview 'SessionQuality'
        $recent.checks = $originalChecks
        $recent.files_changed = 0
        $recent.checks_since_edit = @('javascript-syntax')
        $recent.failed_checks = @()
        $recent.unconfirmed_checks = @()
        Show-TiitStudyHistory
        $studyAgainButton.PerformClick()
        if ($smokeState.ConfirmationTitle -ne 'Изучить проект заново' -or $studyState.Process) {
            throw 'A full re-study started without confirmation.'
        }
        $studyComment.Text = 'Черновик исследования из пульта'
        $smokeState.Confirm = $true
        $studyAgainButton.PerformClick()
        $smokeState.Confirm = $false
        if (!$studyState.Process -or $studyAgainButton.Enabled) { throw 'A confirmed full re-study did not start once.' }
        $smokeState.History = 'force'
        return
    }
    if ($smokeState.History -eq 'force') {
        if ($studyState.Process) { return }
        $forceMarker = Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'study.force'
        if (![IO.File]::Exists($forceMarker) -or [IO.File]::ReadAllText($forceMarker) -ne 'True' -or !$studyAgainButton.Enabled -or
            $panelMessage.Text -notmatch 'Рабочие проверки ещё предстоит провести' -or
            [IO.File]::ReadAllText((Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'study.comment')) -ne '') {
            throw 'The full re-study did not pass the explicit ForceStudy flag.'
        }
        $smokeState.History = 'checked'
        $smokeState.Stage = 6
        $studyAdviceButton.PerformClick()
        if (!(Test-Path -LiteralPath (Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'advice.checked'))) {
            throw 'The study advice dialog did not complete its fixture checks.'
        }
        $skillMode.SelectedIndex = 0
        $smokeState.Stage = 4
    }
    if (!$smokeState.LibraryChat) {
        foreach ($button in $skillReload,$skillSyncButton,$skillAuditButton,$skillLibraryChat) {
            if (!$button.Enabled -or $button.GetPreferredSize([Drawing.Size]::Empty).Width -gt $button.Width) {
                throw "Library action $($button.Name) is unavailable at minimum size."
            }
        }
        $unattended.Checked = $true
        $skillLibraryChat.PerformClick()
        if (!$auditState.Process -or $skillLibraryChat.Enabled -or $unattended.Checked -or $skillAuditButton.Enabled) {
            throw "Library chat launch state: running=$([bool]$auditState.Process) chatEnabled=$($skillLibraryChat.Enabled) auditEnabled=$($skillAuditButton.Enabled) yolo=$($unattended.Checked). $($panelMessage.Text)"
        }
        $smokeState.Stage = 7
        return
    }
    $skillAuditButton.PerformClick()
    if (!$auditState.Process -or $skillAuditButton.Enabled) { throw 'Skill audit did not start once using the active model.' }
    $skillAuditButton.PerformClick()
    $smokeState.Stage = 5
}
function Test-SelectedSkillOpen($Link, [string]$Action, [string]$SkillId, [switch]$Missing) {
    $before = $smokeState.Stage
    $smokeState.Stage = 6
    try {
        if ($Link.GetPreferredSize([Drawing.Size]::Empty).Width -gt $Link.Width) { throw "Clipped skill link $($Link.Name)." }
        Invoke-TestLink $Link
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while ($skillCatalogState.OpenProcess -and $clock.Elapsed.TotalSeconds -lt 10) {
            Start-Sleep -Milliseconds 30
            [Windows.Forms.Application]::DoEvents()
        }
        $marker = Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT "$Action-$SkillId"
        if ($skillCatalogState.OpenProcess -or ![IO.File]::Exists($marker) -or
            [IO.File]::ReadAllText($marker) -ne "$Action|$SkillId||False") { throw "The link did not pass the catalogue ID to $Action." }
        if ($Missing -and $skillCatalogMessage.Text -notmatch 'Перечитайте каталог') { throw 'The missing skill did not report the recovery action.' }
    } finally { $smokeState.Stage = $before }
}
function Test-PanelTransferSmoke {
    $previous = $smokeState.Stage
    $smokeState.Stage = 6
    try {
        Set-PanelPage 'Settings'
        $pageSettings.AutoScrollPosition = [Drawing.Point]::Empty
        foreach ($button in $profileTransferButton,$profileVaultButton) {
            if (!$button.Visible -or $button.GetPreferredSize([Drawing.Size]::Empty).Width -gt $button.Width) {
                throw "Transfer action $($button.Name) is clipped at minimum size."
            }
            $button.PerformClick()
        }
        foreach ($marker in 'export-skills','export-full','preview','import','grants','partial','vault-create','vault-update','vault-delete','vault-reveal','native-delete') {
            if (![IO.File]::Exists((Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT ('transfer-' + $marker)))) {
                throw "Missing transfer fixture operation $marker."
            }
        }
        Set-PanelPage 'Skills'
    } finally { $smokeState.Stage = $previous }
}
function Invoke-TestTransferDialog($Dialog) {
    $probe = @{Error=''}
    $confirmFixture = $smokeState
    $profileOperation = $transferState
    $formCapture = $env:HERMES_TIIT_PANEL_TEST_PREVIEW
    $find = { param([string]$Name) $Dialog.Controls.Find($Name, $true)[0] }.GetNewClosure()
    $target = $Dialog
    $timer = New-Object Windows.Forms.Timer
    $timer.Interval = 225
    $timer.Add_Tick({
        if ($profileOperation.Busy) { return }
        $timer.Stop()
        if ($confirmFixture.Failed) { $target.Close(); return }
        try {
            if ($target.Name -eq 'profileTransferDialog') {
                $modePicker = & $find 'transferMode'
                $operationPicker = & $find 'transferOperation'
                $archivePath = & $find 'transferPath'
                $pass = & $find 'transferPassword'
                $repeat = & $find 'transferRepeatPassword'
                $auth = & $find 'transferAuth'
                $vault = & $find 'transferVault'
                $grants = & $find 'transferRestoreGrants'
                if (!$grants -or $grants.Visible -or $grants.Checked) { throw 'Unexpected automatic access on export.' }
                $preview = & $find 'transferReview'
                $apply = & $find 'transferRestore'
                $status = & $find 'transferStatus'
                $browse = & $find 'transferBrowse'
                $summary = & $find 'transferSummary'
                if ($preview.Enabled -or $browse.Text -ne 'Куда сохранить…' -or $status.Text -notmatch 'Куда сохранить' -or
                    $summary.Text -notmatch 'Выберите папку') { throw 'No guidance for the missing export destination.' }
                if (!$pass.UseSystemPasswordChar -or !$repeat.UseSystemPasswordChar -or $pass.Enabled -or $auth.Enabled -or $vault.Enabled) {
                    throw 'Public archive mode requested a password or sensitive data.'
                }
                $archivePath.Text = 'C:\Demo\Навыки tiit.zip'
                $preview.PerformClick()
                if ($status.Text -notmatch 'ZIP сохранён' -or !$summary.Text.Contains($archivePath.Text)) { throw "Public archive export failed: $($status.Text)" }
                $modePicker.SelectedIndex = 1
                if ($preview.Enabled -or $status.Text -notmatch 'Придумайте пароль') { throw 'No guidance for missing export password.' }
                $pass.Text = 'Synthetic-Архив'
                if ($preview.Enabled -or $status.Text -notmatch 'Повтор пароля') { throw 'No guidance for missing password confirmation.' }
                $repeat.Text = 'wrong'
                $preview.PerformClick()
                if ($status.Text -notmatch 'не совпадают') { throw 'Mismatched archive passwords were accepted.' }
                $repeat.Text = 'Synthetic-Архив'
                $auth.Checked = $true
                $vault.Checked = $true
                $archivePath.Clear()
                if ($preview.Enabled -or $status.Text -notmatch 'Куда сохранить') { throw 'Export allowed without a filename.' }
                if ($formCapture) {
                    $bitmap = [Drawing.Bitmap]::new($target.Width, $target.Height)
                    try {
                        $target.DrawToBitmap($bitmap, [Drawing.Rectangle]::new([Drawing.Point]::Empty, $bitmap.Size))
                        $bitmap.Save((Join-Path $formCapture 'ProfileExport.png'), [Drawing.Imaging.ImageFormat]::Png)
                    } finally { $bitmap.Dispose() }
                }
                $archivePath.Text = 'C:\Demo\Профиль tiit.zip'
                if (!$auth.Checked -or !$vault.Checked -or !$preview.Enabled) { throw 'Choosing an export filename lost opt-ins.' }
                if ($vault.Text -notmatch 'пульта и Hermes') { throw 'The vault checkbox does not name both sources.' }
                $preview.PerformClick()
                if ($status.Text -notmatch 'Проверьте доступ' -or !$vault.Checked -or !$pass.Text) {
                    throw 'An inaccessible native vault must not produce a partial success or erase export inputs.'
                }
                $vault.Checked = $false
                $preview.PerformClick()
                if ($pass.Text -or $repeat.Text -or $status.Text -notmatch 'ZIP сохранён') { throw 'Protected archive export did not clear its inputs.' }
                $operationPicker.SelectedIndex = 1
                if ($browse.Text -ne 'Открыть ZIP…' -or $status.Text -notmatch 'Открыть ZIP') { throw 'No guidance for selecting a backup.' }
                $archivePath.Text = 'C:\Demo\Профиль tiit.zip'
                $pass.Text = 'wrong'
                $preview.PerformClick()
                if ($apply.Enabled -or $status.Text -notmatch 'Проверьте пароль') { throw 'An invalid password made restore available.' }
                $pass.Text = 'Synthetic-Архив'
                if ($apply.Enabled -or $grants.Visible -or $grants.Enabled) { throw 'Restore was available before preview.' }
                $preview.PerformClick()
                $summary = & $find 'transferSummary'
                if (!$apply.Enabled -or !$auth.Enabled -or !$vault.Enabled -or $auth.Checked -or $vault.Checked -or
                    $summary.Text -notmatch 'История чатов' -or $summary.Text -notmatch 'Авторизации доступны' -or
                    $summary.Text -notmatch 'Пароли пульта и Hermes') {
                    throw "The protected archive preview did not expose opt-ins or scope. $($status.Text)"
                }
                $apply.PerformClick()
                if ($confirmFixture.ConfirmationTitle -ne 'Восстановить профиль tiit') { throw 'Restore skipped confirmation.' }
                $auth.Checked = $true
                $vault.Checked = $true
                if (!$grants.Enabled -or !$grants.Visible -or $grants.Checked -or $grants.Text -notmatch '\(3\)') {
                    throw 'Login grants should be optional and counted after preview and vault selection.'
                }
                $grants.Checked = $true
                $vault.Checked = $false
                if ($grants.Checked -or $grants.Enabled) { throw 'A disabled password import retained grant consent.' }
                $vault.Checked = $true
                if ($grants.Checked) { throw 'Grant consent was reapplied without a click.' }
                if ($formCapture) {
                    # The masked field contains synthetic text only.
                    $bitmap = [Drawing.Bitmap]::new($target.Width, $target.Height)
                    try {
                        $target.DrawToBitmap($bitmap, [Drawing.Rectangle]::new([Drawing.Point]::Empty, $bitmap.Size))
                        $bitmap.Save((Join-Path $formCapture 'ProfileTransfer.png'), [Drawing.Imaging.ImageFormat]::Png)
                    } finally { $bitmap.Dispose() }
                }
                $confirmFixture.Confirm = $true
                $apply.PerformClick()
                $confirmFixture.Confirm = $false
                if ($status.Text -notmatch 'Профиль восстановлен' -or $pass.Text -or $apply.Enabled -or $summary.Text -notmatch 'разрешите вход') {
                    throw "Confirmed restore did not finish once or clear password. $($status.Text)"
                }
                if ($status.Text -notmatch 'без замены — 2' -or !$status.Visible -or
                    $summary.Text -notmatch '^Сохранены местные логины Hermes без замены — 2. Изменения этих записей из ZIP не применены' -or
                    $summary.GetCharIndexFromPosition([Drawing.Point]::Empty) -ne 0) {
                    throw 'A preserved local Hermes login was not reported above the scrollable import summary.'
                }
                if ($formCapture) {
                    $bitmap = [Drawing.Bitmap]::new($target.Width, $target.Height)
                    try {
                        $target.DrawToBitmap($bitmap, [Drawing.Rectangle]::new([Drawing.Point]::Empty, $bitmap.Size))
                        $bitmap.Save((Join-Path $formCapture 'PreservedLogins.png'), [Drawing.Imaging.ImageFormat]::Png)
                    } finally { $bitmap.Dispose() }
                }
                $archivePath.Text = 'C:\Demo\legacy.zip'
                $pass.Text = 'Synthetic-Архив'
                $preview.PerformClick()
                $vault.Checked = $true
                $explanation = & $find 'transferExplanation'
                if (!$apply.Enabled -or $grants.Visible -or $grants.Enabled -or !$explanation.Visible -or
                    $explanation.Text -notmatch 'нет разрешений' -or $summary.Text -notmatch 'нет разрешений') {
                    throw 'An old archive should restore passwords without granting access.'
                }
                foreach ($case in 'grants','partial') {
                    $archivePath.Text = 'C:\Demo\' + $case + '.zip'
                    $pass.Text = 'Synthetic-Архив'
                    $preview.PerformClick()
                    if (!$grants.Visible -or $grants.Enabled -or $grants.Checked) { throw 'Missing password opt-in guard.' }
                    $vault.Checked = $true
                    $grants.Checked = $true
                    if ($case -eq 'grants') {
                        $pass.Text = 'changed'
                        if ($grants.Checked -or $grants.Enabled -or $vault.Checked -or $apply.Enabled) { throw 'Changing archive password retained consent.' }
                        $pass.Text = 'Synthetic-Архив'
                        $preview.PerformClick()
                        $vault.Checked = $true
                        $grants.Checked = $true
                        $preview.PerformClick()
                        if (!$apply.Enabled -or $grants.Checked -or $vault.Checked) { throw 'Checking the ZIP again retained consent.' }
                        $vault.Checked = $true
                        $grants.Checked = $true
                        $apply.PerformClick()
                        if ($confirmFixture.ConfirmationMessage -notmatch 'Разрешений на вход из ZIP — 3' -or !$apply.Enabled) {
                            throw 'The confirmation did not explain how many site grants were selected.'
                        }
                        if ($formCapture) {
                            $bitmap = [Drawing.Bitmap]::new($target.Width, $target.Height)
                            try {
                                $target.DrawToBitmap($bitmap, [Drawing.Rectangle]::new([Drawing.Point]::Empty, $bitmap.Size))
                                $bitmap.Save((Join-Path $formCapture 'RestoreGrants.png'), [Drawing.Imaging.ImageFormat]::Png)
                            } finally { $bitmap.Dispose() }
                        }
                    }
                    $confirmFixture.Confirm = $true
                    $apply.PerformClick()
                    $confirmFixture.Confirm = $false
                    if ($apply.Enabled -or $pass.Text -or $grants.Checked -or $grants.Visible -or
                        $summary.Text -notmatch 'без замены — 2' -or $summary.Text -match 'разрешите вход') {
                        throw "Grant results or existing login details lost after import. $($status.Text)"
                    }
                    if ($case -eq 'partial') {
                        if ($status.Text -notmatch 'Не удалось восстановить разрешения — 1' -or
                            $summary.Text -notmatch 'Восстановлено — 1, уже действовало — 1, не удалось — 1') {
                            throw 'Partial failure did not distinguish restored data from incomplete permissions.'
                        }
                        if ($formCapture) {
                            $bitmap = [Drawing.Bitmap]::new($target.Width, $target.Height)
                            try {
                                $target.DrawToBitmap($bitmap, [Drawing.Rectangle]::new([Drawing.Point]::Empty, $bitmap.Size))
                                $bitmap.Save((Join-Path $formCapture 'GrantResults.png'), [Drawing.Imaging.ImageFormat]::Png)
                            } finally { $bitmap.Dispose() }
                        }
                    } elseif ($summary.Text -notmatch 'Восстановлено — 2, уже действовало — 1, не удалось — 0') {
                        throw 'The grant result does not show new and existing authorizations.'
                    }
                }
            } else {
                $list = & $find 'vaultList'
                $label = & $find 'vaultLabel'
                $user = & $find 'vaultUsername'
                $site = & $find 'vaultOrigin'
                $allow = & $find 'vaultAllowSite'
                $status = & $find 'vaultStatus'
                $secret = & $find 'vaultSecret'
                $save = & $find 'vaultSave'
                $show = & $find 'vaultReveal'
                $delete = & $find 'vaultRemove'
                if (!$secret.UseSystemPasswordChar -or $list.Items.Count -ne 0) { throw 'The vault did not start empty with a masked field.' }
                $label.Text = 'Тестовая запись'
                $secret.Text = 'Synthetic-vault'
                if ($site.Enabled -or $allow.Checked) { throw 'Site access was granted by default.' }
                $allow.Checked = $true
                $save.PerformClick()
                if ($status.Text -notmatch 'логин') { throw 'Site login accepted a missing username.' }
                $user.Text = 'demo@example.com'
                $site.Text = 'http://example.com/login'
                $save.PerformClick()
                if ($status.Text -notmatch 'HTTPS') { throw 'Site login accepted an insecure website.' }
                $site.Text = 'https://example.com/'
                $save.PerformClick()
                if ($confirmFixture.ConfirmationTitle -ne 'Разрешить вход на сайт' -or $list.Items.Count) { throw 'Saving a new binding skipped consent.' }
                $confirmFixture.Confirm = $true
                $save.PerformClick()
                $confirmFixture.Confirm = $false
                if ($list.Items.Count -ne 1 -or $secret.Text -or !$show.Enabled -or !$allow.Checked -or $site.Text -ne 'https://example.com') {
                    throw 'The vault failed to create a masked entry with explicit site consent.'
                }
                $site.Text = 'https://other.example.com'
                $confirmFixture.ConfirmationTitle = ''
                $save.PerformClick()
                if ($confirmFixture.ConfirmationTitle -ne 'Разрешить вход на сайт' -or $list.SelectedItem.origin -ne 'https://example.com') {
                    throw 'The vault changed origins without renewed consent.'
                }
                $site.Text = 'https://example.com'
                $label.Text = 'Тестовая запись после изменения'
                $save.PerformClick()
                if ($list.SelectedItem.label -ne $label.Text -or $secret.Text) { throw 'The vault did not update the label without resending the secret.' }
                if ($formCapture) {
                    $bitmap = [Drawing.Bitmap]::new($target.Width, $target.Height)
                    try {
                        $target.DrawToBitmap($bitmap, [Drawing.Rectangle]::new([Drawing.Point]::Empty, $bitmap.Size))
                        $bitmap.Save((Join-Path $formCapture 'ProfileVault.png'), [Drawing.Imaging.ImageFormat]::Png)
                    } finally { $bitmap.Dispose() }
                }
                $allow.Checked = $false
                $save.PerformClick()
                if ($site.Enabled -or $site.Text -or $list.SelectedItem.origin) { throw 'Revoking site access did not persist.' }
                $confirmFixture.Confirm = $true
                $show.PerformClick()
                if ($secret.Text -or $confirmFixture.ConfirmationTitle -ne 'Показать пароль или ключ') { throw 'Reveal was not isolated from the panel.' }
                $delete.PerformClick()
                $confirmFixture.Confirm = $false
                if ($list.Items.Count -ne 0 -or $delete.Enabled) { throw 'The vault did not delete the selected entry.' }
                $refresh = & $find 'vaultRefresh'
                $note = & $find 'vaultSources'
                $siteHelp = & $find 'vaultSiteHelp'
                $fixtureRoot = $env:HERMES_TIIT_PANEL_TEST_ROOT
                [IO.File]::WriteAllText((Join-Path $fixtureRoot 'unified-list'), 'synthetic')
                $refresh.PerformClick()
                if ($list.Items.Count -ne 2) { throw 'Missing native or imported login in unified vault.' }
                $list.SelectedIndex = 0
                if (!$list.SelectedItem.native_only -or !$list.GetItemText($list.SelectedItem).StartsWith('Hermes') -or
                    !$label.ReadOnly -or !$user.ReadOnly -or $site.Enabled -or $show.Enabled -or $save.Enabled -or
                    $secret.Enabled -or $allow.Enabled -or !$delete.Enabled -or $site.Text -ne 'https://login.example.com' -or
                    $siteHelp.Text -notmatch 'полный ZIP') { throw 'Native login not displayed as metadata only.' }
                $confirmFixture.ConfirmationTitle = ''
                $show.PerformClick()
                $save.PerformClick()
                if ($confirmFixture.ConfirmationTitle) { throw 'Native credentials exposed via manual actions.' }
                if ($formCapture) {
                    $bitmap = [Drawing.Bitmap]::new($target.Width, $target.Height)
                    try {
                        $target.DrawToBitmap($bitmap, [Drawing.Rectangle]::new([Drawing.Point]::Empty, $bitmap.Size))
                        $bitmap.Save((Join-Path $formCapture 'UnifiedVault.png'), [Drawing.Imaging.ImageFormat]::Png)
                    } finally { $bitmap.Dispose() }
                }
                $delete.PerformClick()
                if ($confirmFixture.ConfirmationTitle -ne 'Удалить логин из Hermes' -or $list.Items.Count -ne 2) {
                    throw 'Native deletion skipped owner consent.'
                }
                $confirmFixture.Confirm = $true
                $delete.PerformClick()
                $confirmFixture.Confirm = $false
                if ($list.Items.Count -ne 1) { throw 'Native login survived deletion or unrelated item disappeared.' }
                $list.SelectedIndex = 0
                if ($label.ReadOnly -or !$show.Enabled -or !$save.Enabled -or $allow.Checked -or !$allow.Enabled -or
                    $site.Enabled -or $site.Text -ne 'https://import.example.com' -or $siteHelp.Text -notmatch 'Вход отключён') {
                    throw 'Imported login was enabled or lost its website.'
                }
                $allow.Checked = $true
                $save.PerformClick()
                if ($confirmFixture.ConfirmationTitle -ne 'Разрешить вход на сайт') { throw 'Imported login skipped consent.' }
                [IO.File]::WriteAllText((Join-Path $fixtureRoot 'native-unavailable'), 'synthetic')
                $refresh.PerformClick()
                if ($note.Text -notmatch 'Логины Hermes недоступны' -or $list.Items.Count -ne 1 -or $allow.Checked) {
                    throw 'Partial list missing its warning or imported login.'
                }
            }
        } catch { $probe.Error = $_.Exception.Message }
        finally { $target.Close() }
    }.GetNewClosure())
    $smokeState.TransferDialog = $Dialog
    try {
        $timer.Start()
        [void]$Dialog.ShowDialog($form)
    } finally {
        $smokeState.TransferDialog = $null
        $timer.Dispose()
    }
    if ($smokeState.Failed) { throw 'The transfer dialog timed out during the smoke test.' }
    if ($probe.Error) { throw $probe.Error }
}
function Invoke-TestLink($Link) {
    if (!$Link.Visible -or !$Link.Enabled -or !$Link.TabStop) { throw "Unavailable link $($Link.Name)." }
    $method = $Link.GetType().GetMethod('OnLinkClicked', [Reflection.BindingFlags]'Instance, NonPublic')
    [void]$method.Invoke($Link, @([Windows.Forms.LinkLabelLinkClickedEventArgs]::new($Link.Links[0])))
}
function Save-TestPanelPreview([string]$Name) {
    if (!$env:HERMES_TIIT_PANEL_TEST_PREVIEW) { return }
    $bitmap = [Drawing.Bitmap]::new($form.Width, $form.Height)
    try {
        $form.DrawToBitmap($bitmap, [Drawing.Rectangle]::new([Drawing.Point]::Empty, $bitmap.Size))
        $bitmap.Save((Join-Path $env:HERMES_TIIT_PANEL_TEST_PREVIEW ($Name + '.png')), [Drawing.Imaging.ImageFormat]::Png)
    } finally { $bitmap.Dispose() }
}
function Assert-TestPanelDestination([string]$Destination, $Link = $workIssueLink) {
    if ($Link.Tag.Destination -ne $Destination) { throw "Expected a link to $Destination, got $($Link.Tag.Destination)." }
    $reason = $Link.Tag.Reason
    Invoke-TestLink $Link
    $target = $panelNavigation.Targets[$Destination]
    if (!$target.Card.Visible -or $target.Card.BackColor.ToArgb() -eq [Drawing.Color]::White.ToArgb() -or
        !$navigationReason.Visible -or $navigationReason.Text -ne $reason -or $form.AcceptButton) {
        throw "Link did not reach and highlight $Destination with its reason."
    }
    $visible = $pages[$target.Page].RectangleToScreen($pages[$target.Page].ClientRectangle)
    if (!$visible.IntersectsWith($target.Card.RectangleToScreen($target.Card.ClientRectangle))) {
        throw "The target card $Destination was not scrolled into view."
    }
    if ($Destination -eq 'Model') { Save-TestPanelPreview 'Settings' }
    Set-PanelPage 'Project'
}
function Test-WorkStart {
    if ($accountList.Process) { return }
    $root = $env:HERMES_TIIT_PANEL_TEST_ROOT
    $requests = Join-Path $root 'work.requests'
    if ($smokeState.Work -eq 'Startup') {
        if ($chatButton.Text -eq 'Отменить запуск') { return }
        if ($workMessage.Text -notmatch 'Чат запущен') { throw "Startup click failed: $($workMessage.Text), state=$($accountList.Result.state)" }
        if (!$chatButton.Enabled -or !(Test-Path -LiteralPath $requests)) { return }
        if ([IO.File]::ReadAllText($requests).Trim() -cne 'nous|saved-model|False|0|True|Работа [QA]') { throw 'Wrong startup chat.' }
        Remove-Item -LiteralPath $requests
        $form.Size = $form.MinimumSize
        if (!$chatButton.Visible -or $chatButton.Text -ne 'Открыть чат' -or
            $chatButton.GetPreferredSize([Drawing.Size]::Empty).Width -gt $chatButton.Width -or
            !$pageProject.RectangleToScreen($pageProject.ClientRectangle).Contains($chatButton.RectangleToScreen($chatButton.ClientRectangle))) {
            throw 'Start work is missing or clipped on the initial project page.'
        }
        if ($prepareCard.Visible -or $modelConnectCard.Visible -or $accountsCard.Visible -or $form.AcceptButton -ne $chatButton) {
            throw 'The default action is wrong or persistent settings are visible in the project view.'
        }
        Save-TestPanelPreview 'Project'
        $updateState.RestartRequired = $true
        $restartButton.Visible = $true
        $chatButton.PerformClick()
        Assert-TestPanelDestination 'Restart'
        $updateState.RestartRequired = $false
        $restartButton.Visible = $false
        $projectPicker.Text = Join-Path $root 'gone'
        $chatButton.PerformClick()
        if ($workMessage.Text -notmatch 'папка проекта недоступна') { throw 'Missing project was accepted.' }
        $projectPicker.Text = Join-Path $root 'Работа [QA]'
        $accountState.Auth.nous = 'Unknown'
        $chatButton.PerformClick()
        if (!$workState.OfferRetry) { throw 'Unknown login had no safe retry.' }
        Assert-TestPanelDestination 'Accounts'
        $accountState.Auth.nous = 'Saved'
        $modelId.Text = ''
        $chatButton.PerformClick()
        Assert-TestPanelDestination 'Model'
        $modelId.Text = 'fixture-local-model'
        $accountState.Auth.nous = 'SignedOut'
        $chatButton.PerformClick()
        Assert-TestPanelDestination 'Accounts'
        $accountState.Auth.nous = 'Saved'
        $accountList.Result.state = 'missing_profile'
        $chatButton.PerformClick()
        Assert-TestPanelDestination 'Preparation'
        $accountList.Result.state = 'saved'
        $accountList.Result.guest = $true
        $studyButton.PerformClick()
        Assert-TestPanelDestination 'Accounts' $studyIssueLink
        $chatButton.PerformClick()
        Assert-TestPanelDestination 'Accounts'
        Request-PanelAccounts
        $chatButton.PerformClick()
        if (!$accountList.Process -or $chatButton.Text -ne 'Отменить запуск' -or $workMessage.Text -notmatch 'Проверяю') {
            throw 'The daily request did not wait for account lookup with a visible cancel action.'
        }
        $chatButton.PerformClick()
        if ($chatButton.Text -ne 'Открыть чат' -or $workMessage.Text -notmatch 'отменён') { throw 'Cancel failed.' }
        $chatButton.PerformClick()
        Set-PanelPage 'Tools'
        if ($chatButton.Text -ne 'Открыть чат') { throw 'A hidden start request survived navigation.' }
        Set-PanelPage 'Project'
        $chatButton.PerformClick()
        $projectPicker.Text = $root
        if ($chatButton.Text -ne 'Открыть чат') { throw 'Changing folders did not cancel the pending chat.' }
        $projectPicker.Text = Join-Path $root 'Работа [QA]'
        $chatButton.PerformClick()
        $modelId.Text = 'another-model'
        if ($chatButton.Text -ne 'Открыть чат') { throw 'Changing models did not cancel the pending chat.' }
        $modelId.Text = 'fixture-local-model'
        $chatButton.PerformClick()
        $workState.TimeoutSeconds = 0
        $smokeState.Work = 'Timeout'
        return
    }
    if ($smokeState.Work -eq 'Timeout') {
        if ($workState.Clock) { return }
        if (!$workState.OfferRetry -or (Test-Path -LiteralPath $requests)) { throw 'Expired chat was not discarded.' }
        $workState.TimeoutSeconds = 60
        Set-PanelPage 'Tools'
        Set-PanelPage 'Project'
        $unattended.Checked = $true
        $chatButton.PerformClick()
        if ($smokeState.ConfirmationTitle -ne 'Запуск без подтверждений' -or $unattended.Checked -or
            $workMessage.Text -notmatch 'отменён' -or (Test-Path -LiteralPath $requests)) {
            throw 'Declining this mode opened a chat or retained the selection.'
        }
        $unattended.Checked = $true
        $smokeState.Confirm = $true
        $chatButton.PerformClick()
        $smokeState.Confirm = $false
        if ($unattended.Checked -or $workMessage.Text -notmatch 'Чат запущен без подтверждений' -or $env:HERMES_YOLO_MODE -ne '1') {
            throw 'The explicit one-time mode did not launch or modified the parent environment.'
        }
        $smokeState.Work = 'Yolo'
        return
    }
    if ($smokeState.Work -eq 'Yolo') {
        if (!$chatButton.Enabled -or !(Test-Path -LiteralPath $requests)) { return }
        $chatButton.PerformClick()
        if ($workMessage.Text -notmatch 'Чат запущен с подтверждениями' -or $env:HERMES_YOLO_MODE -ne '1') {
            throw 'The ordinary chat after YOLO did not restore protected mode.'
        }
        $smokeState.Work = 'Started'
        return
    }
    if (!$chatButton.Enabled -or @([IO.File]::ReadAllLines($requests)).Count -lt 2) { return }
    $expected = 'nous|fixture-local-model|True|0|True|Работа [QA]|nous|fixture-local-model|False|0|True|Работа [QA]'
    if (([IO.File]::ReadAllLines($requests) -join '|') -cne $expected -or
        (Test-Path -LiteralPath (Join-Path $root 'prepare.requests')) -or (Test-Path -LiteralPath (Join-Path $root 'tool.requests'))) {
        throw 'Chat was repeated or changed settings, or passed unsafe arguments.'
    }
    $settings = Get-Content -LiteralPath $settingsFile -Raw | ConvertFrom-Json
    if ($settings.paths[0] -ne $projectPicker.Text) { throw 'The selected project was not saved.' }
    $smokeState.Work = 'Done'
}
function Test-PanelBrandingSmoke {
    if (!$brandIcon -or $form.Icon -ne $brandIcon -or !$brandBitmap -or $logo.Image -ne $brandBitmap) {
        throw 'Packaged branding is missing from the panel.'
    }

    if ($brandBitmap.Width -ne 48 -or $brandBitmap.Height -ne 48) {
        throw 'The sidebar logo must use the 48px frame from the packaged ICO.'
    }
    $root = $env:HERMES_TIIT_PANEL_TEST_ROOT
    $logoPixels = [IO.File]::ReadAllBytes((Join-Path $root 'branding-48.bgra'))
    for ($y = 0; $y -lt 48; $y++) {
        for ($x = 0; $x -lt 48; $x++) {
            $expected = [BitConverter]::ToInt32($logoPixels, ($y * 48 + $x) * 4)
            if ($brandBitmap.GetPixel($x, $y).ToArgb() -ne $expected) {
                throw "Sidebar logo pixel differs from the independently decoded ICO at ($x, $y)."
            }
        }
    }

    # WM_GETICON returns the icon handles that Windows reads for the caption and taskbar.
    $small = [TiitPanelBrandingProbe]::SendMessageW($form.Handle, 0x007f, [UIntPtr]::Zero, [IntPtr]::Zero)
    $large = [TiitPanelBrandingProbe]::SendMessageW($form.Handle, 0x007f, [UIntPtr]::new(1), [IntPtr]::Zero)
    if ($small -eq [IntPtr]::Zero -or $small -eq $large -or $large -ne $brandIcon.Handle) {
        throw 'The window did not publish distinct small and large Hermes TIIT icons.'
    }
    foreach ($handle in @($small, $large)) {
        $windowIcon = [Drawing.Icon]::FromHandle($handle)
        try {
            $width = $windowIcon.Width
            $expectedPath = Join-Path $root "branding-$width.bgra"
            if (![IO.File]::Exists($expectedPath)) { continue }
            $mid = [int]($width / 2)
            $expectedPixels = [IO.File]::ReadAllBytes($expectedPath)
            $expected = [BitConverter]::ToInt32($expectedPixels, ($mid * $width + $mid) * 4)
            $rendered = [Drawing.Bitmap]::new($width, $windowIcon.Height)
            try {
                $graphics = [Drawing.Graphics]::FromImage($rendered)
                try {
                    $graphics.DrawIconUnstretched($windowIcon, [Drawing.Rectangle]::new([Drawing.Point]::Empty, $windowIcon.Size))
                } finally { $graphics.Dispose() }
                if ($rendered.GetPixel($mid, $mid).ToArgb() -ne $expected) {
                    throw "Native ${width}px window icon does not match the packaged branding."
                }
            } finally { $rendered.Dispose() }
        } finally { $windowIcon.Dispose() }
    }
}
function Test-PanelPreparationSmoke {
    if ($accountList.Process) { return }
    switch ($smokeState.Preparation) {
        0 {
            Set-PanelPage 'Settings'
            $form.Size = $form.MinimumSize
            Test-PanelBrandingSmoke
            $headingWidth = [Windows.Forms.TextRenderer]::MeasureText($heading.Text, $heading.Font).Width
            if ($logo.Width -lt 36 -or $logo.Bounds.IntersectsWith($heading.Bounds) -or $headingWidth -gt $heading.Width) {
                throw "Brand does not fit at minimum size. Logo $($logo.Bounds), heading $($heading.Bounds) needs ${headingWidth}px."
            }
            $unlockedIcon = [IO.File]::Open($brandIconPath, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
            $unlockedIcon.Dispose()
            if ($prepareButton.Text -ne 'Подготовить Hermes TIIT' -or
                $prepareButton.GetPreferredSize([Drawing.Size]::Empty).Width -gt $prepareButton.Width -or
                $modelHint.GetToolTip($unattended) -notmatch 'следующем чате' -or $unattended.Checked) {
                throw 'Preparation or YOLO guidance does not fit the default project view.'
            }
            $prepareButton.PerformClick()
            if (!$prepareState.Process -or $prepareButton.Enabled -or $chatButton.Enabled -or $studyButton.Enabled -or
                $updateButton.Enabled -or $experienceButton.Enabled -or $modelWizard.Enabled -or $saveModel.Enabled) {
                throw 'Preparation did not start asynchronously or did not disable conflicting actions.'
            }
            $prepareButton.PerformClick()
            Start-PanelUpdate
            Start-ExperienceSync
            if ($updateState.Running -or $experienceState.Running) { throw 'A background action started during preparation.' }
            $form.Close()
            if ($form.IsDisposed -or !$prepareState.Process -or $prepareMessage.Text -notmatch 'можно свернуть') {
                throw 'Closing the panel interrupted the active preparation.'
            }
            $smokeState.Preparation = 1
        }
        1 {
            if ($prepareState.Process) { return }
            if (!$prepareButton.Enabled -or !$chatButton.Enabled -or !$modelWizard.Enabled -or
                $prepareMessage.Text -notmatch 'Войти в браузере' -or $providerPicker.SelectedItem.Value -ne 'openai-codex' -or
                !$connect.Enabled -or $accountState.Flow -or $unattended.Checked) {
                throw 'Preparation did not offer the right browser login and restore controls safely.'
            }
            Invoke-TestLink $prepareIssueLink
            Set-PanelPage 'Settings'
            $pageSettings.ScrollControlIntoView($prepareButton)
            $providerPicker.SelectedIndex = 0
            $providerPicker.Tag = $true
            $modelId.Text = 'fixture-local-model'
            $prepareButton.PerformClick()
            $smokeState.Preparation = 2
        }
        2 {
            if ($prepareState.Process) { return }
            if ($providerPicker.SelectedItem.Value -ne 'nous' -or $modelId.Text -ne 'fixture-local-model' -or
                $prepareMessage.Text -notmatch 'ChatGPT / Codex.*Войти в браузере') {
                throw 'Preparation replaced the locally selected provider or model instead of naming the login step.'
            }
            $prepareButton.PerformClick()
            $smokeState.Preparation = 3
        }
        3 {
            if ($prepareState.Process) { return }
            if ($prepareMessage.Text -notmatch 'Настроить модель' -or !$modelWizard.Enabled) {
                throw 'Preparation did not offer the model configuration action.'
            }
            $prepareButton.PerformClick()
            $smokeState.Preparation = 4
        }
        4 {
            if ($prepareState.Process) { return }
            if ($prepareMessage.Text -notmatch 'Вход в GitHub.*повторите подготовку') {
                throw 'Preparation did not surface the GitHub sign-in shortcut.'
            }
            $prepareButton.PerformClick()
            $smokeState.Preparation = 5
        }
        5 {
            if ($prepareState.Process) { return }
            $requests = Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'prepare.requests'
            if ($prepareMessage.Text -notmatch 'Hermes TIIT готов' -or !$prepareButton.Enabled -or
                @(Get-Content -LiteralPath $requests).Count -ne 5 -or $panelHints.GetToolTip($prepareMessage) -match 'stderr-canary') {
                throw 'Readiness was not restored cleanly or a duplicate preparation was launched.'
            }
            return 'Done'
        }
    }
}
function Test-PanelUpdatesSmoke {
    $root = $env:HERMES_TIIT_PANEL_TEST_ROOT
    $requests = Join-Path $root 'experience.requests'
    $offline = Join-Path $root 'experience.offline'
    $remoteAuth = Join-Path $root 'experience.remote-auth'
    $loginRequest = Join-Path $root 'github-login.request'
    if ($experienceState.Running) { return }
    switch ($smokeState.Sync) {
        0 {
            Set-PanelPage 'State'
            Save-TestPanelPreview 'Updates'
            if ($pageHeading.Text -ne 'Обновления и архив' -or !$stateLayout.Visible -or $diagnosticLayout.Visible -or
                [IO.File]::Exists((Join-Path $root 'status-Memory')) -or
                $lastExperienceSync.Text -notmatch 'Последний подтверждённый обмен' -or
                !$experienceArchiveButton.Enabled -or $experienceState.NextPull -lt [DateTime]::UtcNow.AddMinutes(14) -or
                $navStateButton.GetPreferredSize([Drawing.Size]::Empty).Width -gt $navStateButton.Width) {
                throw "Updates layout: $($pageHeading.Text), page=$($stateLayout.Visible), diagnostics=$($diagnosticLayout.Visible), memory job=$([IO.File]::Exists((Join-Path $root 'status-Memory'))), exchange=$($lastExperienceSync.Text), archive=$($experienceArchiveButton.Enabled), deadline=$($experienceState.NextPull), nav size=$($navStateButton.GetPreferredSize([Drawing.Size]::Empty).Width)/$($navStateButton.Width)."
            }
            $gitHubLoginButton.PerformClick()
            if (!$pageSettings.Visible -or $panelNavigation.Highlight -ne $prepareCard -or
                $navigationReason.Text -notmatch 'после установки Hermes TIIT' -or [IO.File]::Exists($loginRequest)) {
                throw 'The uninstalled login shortcut did not lead to preparation.'
            }
            Set-PanelPage 'State'
            $experienceState.NextPull = [DateTime]::MinValue
            $experienceState.RetryAfter = [DateTime]::MinValue
            [void][IO.Directory]::CreateDirectory((Split-Path $experienceState.PausePath -Parent))
            [IO.File]::WriteAllText($experienceState.PausePath, 'Hermes TIIT: automatic experience sync paused after clean installation (v1).')
            Invoke-PanelExperienceTick
            if ($experienceState.Running -or @(Get-Content -LiteralPath $requests).Count -ne 1) { throw 'Periodic sync ignored the pause.' }
            Remove-Item -LiteralPath $experienceState.PausePath
            [IO.File]::WriteAllText($offline, '1')
            Invoke-PanelExperienceTick
            $started = $experienceState.Process
            Invoke-PanelExperienceTick
            if (!$started -or $experienceState.Process -ne $started) { throw 'Periodic sync was not started once.' }
            $smokeState.Sync = 1
        }
        1 {
            if (@(Get-Content -LiteralPath $requests).Count -ne 2 -or !$experienceState.RetryDue -or
                $experienceState.RetryDelaySeconds -ne 120 -or $exchangeStatus.Text -ne 'synthetic offline' -or
                $experienceButton.Text -ne 'Повторить обмен') { throw 'Offline pull did not set backoff and feedback.' }
            Invoke-PanelExperienceTick
            if ($experienceState.Running) { throw 'The retry ran before the backoff deadline.' }
            Remove-Item -LiteralPath $offline
            $experienceState.RetryAfter = [DateTime]::MinValue
            Invoke-PanelExperienceTick
            if (!$experienceState.Running) { throw 'An offline pull had no retry.' }
            $smokeState.Sync = 2
        }
        2 {
            if ($experienceState.RetryDue -or $experienceState.NextPull -lt [DateTime]::UtcNow.AddMinutes(14) -or
                $experienceState.RetryDelaySeconds -ne 60 -or @(Get-Content -LiteralPath $requests).Count -ne 3) {
                throw 'Successful pull did not restore the normal interval.'
            }
            $updateButton.PerformClick()
            if (!$updateState.Running) { throw 'A manual update did not start.' }
            $smokeState.Sync = 3
        }
        3 {
            if ($updateState.Running -or $accountState.Reading) { return }
            if (@(Get-Content -LiteralPath $requests).Count -ne 3) { throw 'A manual program update also exchanged experience.' }
            $installedRoot = Join-Path $env:LOCALAPPDATA 'Programs\Hermes-TIIT'
            [void][IO.Directory]::CreateDirectory($installedRoot)
            Copy-Item -LiteralPath (Join-Path $root 'github-login-fixture.ps1') -Destination (Join-Path $installedRoot 'Launch.ps1')
            [IO.File]::WriteAllText((Join-Path $installedRoot 'launch.json'), '{}')
            [IO.File]::WriteAllText($remoteAuth, '1')
            $experienceButton.PerformClick()
            $smokeState.Sync = 4
        }
        4 {
            if ($exchangeStatus.Text -cne 'Войдите в GitHub, затем нажмите «Повторить обмен».' -or
                $experienceButton.Text -cne 'Повторить обмен') {
                throw 'A missing GitHub login did not surface the actual retry path.'
            }
            Remove-Item -LiteralPath $remoteAuth
            $gitHubLoginButton.PerformClick()
            $smokeState.Sync = 5
        }
        5 {
            if (![IO.File]::Exists($loginRequest)) { return }
            if ([IO.File]::ReadAllText($loginRequest) -cne 'True' -or $experienceMessage.Text -notmatch 'Завершите вход в GitHub') {
                throw 'The installed launcher did not get the GitHubLogin switch.'
            }
            Invoke-TestLink $diagnosticLink
            if (!$diagnosticLayout.Visible -or $stateLayout.Visible) { throw 'Diagnostics did not open on demand.' }
            Invoke-TestLink $diagnosticBack
            if ($diagnosticLayout.Visible -or !$stateLayout.Visible) { throw 'Diagnostics did not return to updates.' }
            $smokeState.Sync = 6
            return 'Done'
        }
        6 { return 'Done' }
    }
}
function Test-PanelMaxStatus {
    $smokeState.MaxLaunch = $null
    $expected = Join-Path $env:LOCALAPPDATA 'Hermes-TIIT'
    $webAddress.Text = 'https://web.max.ru'
    $webAdd.PerformClick()
    if ($maxStateDirectory -cne $expected -or !$maxWatch.Enabled -or !$webOpen.Enabled -or
        $webStatus.Text -notmatch 'Проверки ещё нет' -or $smokeState.MaxLaunch -or $webChoice.Items.Count -ne 1 -or $webBackground.Checked) {
        throw "Unexpected initial MAX state. $($webStatus.Text)"
    }
    [void][IO.Directory]::CreateDirectory($expected)
    $receipt = Join-Path $expected 'max-status.json'
    $tick = $maxWatch.GetType().GetMethod('OnTick', [Reflection.BindingFlags]'Instance, NonPublic')
    $now = [DateTime]::UtcNow
    $prior = $now.AddSeconds(-90).ToString('o')
    [IO.File]::WriteAllText($receipt, (ConvertTo-Json -Compress -InputObject @{status='active';checked=$prior}))
    $tick.Invoke($maxWatch, @([EventArgs]::Empty))
    if ($webStatus.Text -notmatch 'вход подтверждён') { throw "Missing fresh MAX status. $($webStatus.Text)" }
    $webOpen.PerformClick()
    $profile = Join-Path $expected 'MaxBrowser'
    $launch = $smokeState.MaxLaunch
    $command = '--user-data-dir="' + $profile + '" --no-first-run --no-default-browser-check --new-window https://web.max.ru/'
    if (!$launch -or $launch.Arguments -cne $command -or $launch.UseShellExecute -or $launch.FileName -cne
        (Join-Path $env:LOCALAPPDATA 'Google\Chrome\Application\chrome.exe') -or ![IO.Directory]::Exists($profile) -or
        $webStatus.Text -notmatch 'устарела' -or $webChoice.Items.Count -ne 1) {
        throw "Dedicated browser launch failed or reused the old session status. Started=$([bool]$launch) profile=$([IO.Directory]::Exists($profile)) $($webStatus.Text) $($webNote.Text)"
    }
    $smokeState.MaxLaunch = $null
    $dedicated = [pscustomobject]@{CommandLine=('chrome.exe ' + $command);MainWindowHandle=[IntPtr]123;StartTime=[DateTime]::Now}
    $dedicated | Add-Member -MemberType ScriptMethod -Name Dispose -Value {}
    $normal = [pscustomobject]@{CommandLine='chrome.exe https://web.max.ru/';MainWindowHandle=[IntPtr]555}
    $smokeState.Browsers = @($normal,$dedicated)
    $webOpen.PerformClick()
    if ($smokeState.MaxLaunch -or $smokeState.FocusRequest -ne [IntPtr]123) { throw 'Repeated open created a duplicate or focused a regular window.' }
    $smokeState.FocusRequest = $null
    $dedicated.MainWindowHandle = [IntPtr]::Zero
    $webOpen.PerformClick()
    if ($smokeState.MaxLaunch -or $smokeState.FocusRequest) { throw 'Dedicated browser startup was interrupted.' }
    $dedicated.CommandLine += ' --headless=new'
    $dedicated.MainWindowHandle = [IntPtr]123
    $webOpen.PerformClick()
    if ($smokeState.MaxLaunch -or $smokeState.FocusRequest -or $webNote.Text -notmatch 'занят') { throw 'Background browser interrupted.' }
    $smokeState.Browsers = @($normal)
    $webCopy.PerformClick()
    if ($smokeState.CopiedSite -cne 'Проверь вход в MAX' -or $webProcedure.Text -notmatch 'max-web-session-check') { throw 'Wrong MAX request.' }
    [IO.File]::WriteAllText($browserModesFile,'[]')
    Update-PanelWebSites
    if ($webBackground.Checked -or $webChoice.Items.Count -ne 1) { throw 'Legacy MAX profile granted background access or did not merge.' }
    $click = $webBackground.GetType().GetMethod('OnClick', [Reflection.BindingFlags]'Instance, NonPublic')
    $click.Invoke($webBackground, @([EventArgs]::Empty))
    if (!$webBackground.Checked -or (Read-PanelBrowserModes)['web.max.ru'] -ne 'background') { throw 'User consent was not persisted.' }
    $outcomes = @{active='вход подтверждён';login='Требуется вход';missing='не найдена';ambiguous='Неоднозначный';unknown='Не удалось определить'
        available='Сайт доступен';unavailable='Сайт недоступен';busy='Профиль занят';disabled='Проверка отключена'}
    foreach ($state in $outcomes.Keys) {
        $stamp = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.ffffffZ')
        $json = ConvertTo-Json -Compress -InputObject @{status=$state;checked=$stamp;source='background'}
        [IO.File]::WriteAllText($receipt, $json)
        $tick.Invoke($maxWatch, @([EventArgs]::Empty))
        if ($webStatus.Text -notmatch $outcomes[$state] -or $webStatus.Text -notmatch 'Фон' -or [IO.File]::ReadAllText($receipt) -cne $json -or $smokeState.MaxLaunch) {
            throw "Incorrect MAX state for $state. $($webStatus.Text)"
        }
        if ($state -eq 'active') { Save-TestPanelPreview 'MaxStatus' }
    }
    foreach ($date in $now.AddMinutes(-6).ToString('o'),$now.AddHours(2).ToString('o'),'invalid') {
        [IO.File]::WriteAllText($receipt, (ConvertTo-Json -Compress -InputObject @{status='active';checked=$date}))
        $tick.Invoke($maxWatch, @([EventArgs]::Empty))
        if ($webStatus.Text -notmatch 'устарела|недоступен') { throw 'Stale or invalid MAX result was trusted.' }
    }
    [IO.File]::WriteAllText($receipt, '{"status":"synthetic-secret","checked":"bad"}')
    $tick.Invoke($maxWatch, @([EventArgs]::Empty))
    if ($webStatus.Text -match 'synthetic-secret|подтверждён') { throw 'Untrusted MAX status displayed.' }
    [IO.File]::Delete($receipt)
    $tick.Invoke($maxWatch, @([EventArgs]::Empty))
    if ($webStatus.Text -notmatch 'Проверки ещё нет') { throw 'Old result retained after removing MAX status.' }
    $webAddress.Text = 'https://web.max.ru'
    $webAdd.PerformClick()
    $webOpen.PerformClick()
    if ($webMark.Enabled -or $smokeState.OpenedSite -or $smokeState.MaxLaunch.Arguments -cne $command) {
        throw 'Legacy MAX entry accepted a manual mark or bypassed the dedicated profile.'
    }
    $webDelete.PerformClick()
    Update-PanelWebSites
    if ((Read-PanelBrowserModes)['web.max.ru'] -cne 'removed') { throw 'MAX was silently restored after deletion.' }
    if ($webChoice.Items.Count -or ![IO.Directory]::Exists($profile)) { throw 'Removing the site affected the browser profile.' }
}
function Test-PanelSiteConsent {
    $click = $webBackground.GetType().GetMethod('OnClick', [Reflection.BindingFlags]'Instance, NonPublic')
    $statusFolder = Join-Path $maxStateDirectory 'WebStatus'
    [void][IO.Directory]::CreateDirectory($statusFolder)
    foreach ($domain in 'web.telegram.org','web.whatsapp.com','mail.yandex.ru') {
        $webAddress.Text = 'https://' + $domain
        $webAdd.PerformClick()
        if ($webBackground.Checked -or !$webBackground.Enabled -or $webCopy.Enabled -or !$webOpen.Enabled) { throw "Unexpected permissions for $domain." }
        $webOpen.PerformClick()
        $profile = Join-Path $maxStateDirectory "WebProfiles\$domain"
        if (![IO.Directory]::Exists($profile) -or !$smokeState.MaxLaunch.Arguments.Contains($profile)) { throw 'No dedicated site profile.' }
        $click.Invoke($webBackground, @([EventArgs]::Empty))
        $webCopy.PerformClick()
        if ($smokeState.CopiedSite -cne "Проверь вход на $domain" -or (Read-PanelBrowserModes)[$domain] -ne 'background' -or
            $webProcedure.Text -notlike ('*web-' + $domain.Replace('.','-') + '-check')) { throw 'Invalid service-specific instruction.' }
        $receipt = Join-Path $statusFolder "$domain.json"
        [IO.File]::WriteAllText($receipt, (ConvertTo-Json -Compress -InputObject @{status='login';checked=[DateTime]::UtcNow.ToString('o');source='background'}))
        Update-PanelWebStatus
        if ($webStatus.Text -notmatch 'Фон.*Требуется вход') { throw "Expected background status. $($webStatus.Text)" }
        if ($domain -eq 'web.telegram.org') { Save-TestPanelPreview 'Telegram' }
        $webToggle.PerformClick()
        if ($webOpen.Enabled -or $webCopy.Enabled -or $webBackground.Enabled -or (Read-PanelBrowserModes)[$domain] -ne 'disabled') {
            throw 'Disabling the selected site did not revoke consent.'
        }
        $webToggle.PerformClick()
        if ($webBackground.Checked -or (Read-PanelBrowserModes)[$domain] -ne 'manual') { throw 'Background permission restored without consent.' }
        $click.Invoke($webBackground, @([EventArgs]::Empty))
        $click.Invoke($webBackground, @([EventArgs]::Empty))
        if ((Read-PanelBrowserModes)[$domain] -ne 'manual') { throw 'Checkbox did not revoke consent.' }
    }
    if ($webChoice.Items.Count -ne 3) { throw 'Duplicate or missing service.' }
    $webChoice.SelectedIndex = 0
    $webDelete.PerformClick()
    if ((Read-PanelBrowserModes).ContainsKey('web.telegram.org') -or $webChoice.Items.Count -ne 2) { throw 'Deleting one configuration affected other sites.' }
    $registry = [IO.File]::ReadAllText($browserModesFile)
    [IO.File]::WriteAllText($browserModesFile,'[{"host":"fixture.invalid","mode":"background"}]')
    Update-PanelWebSites
    if ($webBackground.Enabled -or $webOpen.Enabled -or $webNote.Text -notmatch 'недоступны') { throw 'Invalid registry accepted.' }
    [IO.File]::WriteAllText($browserModesFile,$registry)
    Update-PanelWebSites
    $webDelete.PerformClick()
    $webDelete.PerformClick()
}
function Test-ManualIntranetSites {
    $before = [IO.File]::ReadAllText($webSitesFile)
    $modes = [IO.File]::ReadAllText($browserModesFile)
    $old = '[{"origin":"https://qa.local","verified":"2026-12-01T12:01:02Z"},{"origin":"https://qa.lan","verified":""},{"origin":"https://qa.internal","verified":""},{"origin":"https://web.max.ru","verified":""}]'
    [IO.File]::WriteAllText($webSitesFile,$old)
    [IO.File]::WriteAllText($browserModesFile,'[{"host":"web.max.ru","mode":"background"}]')
    $smokeState.MaxLaunch = $null
    Update-PanelWebSites
    if ($webChoice.Items.Count -ne 4 -or $smokeState.MaxLaunch) { throw 'Old intranet sites hid MAX or started a browser.' }
    foreach ($index in 0..2) {
        $webChoice.SelectedIndex = $index
        $domain = $webChoice.SelectedItem.domain
        if (!$webOpen.Enabled -or !$webMark.Enabled -or $webBackground.Enabled -or $webBackground.Checked -or $webProcedure.Text) {
            throw 'An intranet site was offered automatic checks or lost manual access.'
        }
        if (!$index -and $webStatus.Text -notmatch 'Вы отметили вход') { throw 'Legacy manual login mark missing.' }
        $webOpen.PerformClick()
        $profile = Join-Path $maxStateDirectory "WebProfiles\$domain"
        if ((Read-PanelBrowserModes)[$domain] -cne 'manual' -or !$smokeState.MaxLaunch.Arguments.Contains($profile)) {
            throw 'Manual intranet launch bypassed its isolated profile.'
        }
    }
    $webChoice.SelectedIndex = 3
    if (!$webBackground.Checked -or $webChoice.SelectedItem.domain -cne 'web.max.ru' -or [IO.File]::ReadAllText($webSitesFile) -cne $old) {
        throw 'Manual intranet support changed MAX consent or rewrote old records.'
    }
    [IO.File]::WriteAllText($browserModesFile,'[{"host":"qa.local","mode":"background"}]')
    Update-PanelWebSites
    if ($webBackground.Enabled -or $webChoice.Items.Count) { throw 'Intranet background check accepted.' }
    [IO.File]::WriteAllText($webSitesFile,$before)
    [IO.File]::WriteAllText($browserModesFile,$modes)
    Update-PanelWebSites
}
function Test-PanelWebSites {
    $expected = Join-Path $env:LOCALAPPDATA 'Hermes-TIIT\web-sites.json'
    if ($webSitesFile -cne $expected -or $webChoice.Items.Count -or $webOpen.Enabled) { throw 'Nonempty initial website state.' }
    foreach ($url in 'http://fixture.invalid','https://a:b@fixture.invalid','https://fixture.invalid/?key=x',
        'https://con.example','https://lpt2.local','https://localhost','https://127.0.0.1','https://[::1]','https://fixture.localhost',
        'https://fixture.invalid#secret','https://fixture.invalid/path','https://fixture.invalid:443','file:///users') {
        $webAddress.Text = $url
        $webAdd.PerformClick()
        if ($webChoice.Items.Count -or [IO.File]::Exists($expected)) { throw 'An unsafe site was saved.' }
    }
    $webAddress.Text = 'HTTPS://Fixture.invalid/'
    $webAdd.PerformClick()
    if (!$webOpen.Enabled -or $webChoice.Items.Count -ne 1 -or $smokeState.OpenedSite) { throw "Failed to add site. $($webNote.Text)" }
    $webOpen.PerformClick()
    $webCopy.PerformClick()
    if ($smokeState.MaxLaunch.Arguments -notlike '*WebProfiles\fixture.invalid" *https://fixture.invalid/' -or
        $webBackground.Enabled -or $smokeState.CopiedSite -cne 'https://fixture.invalid') {
        throw 'Invalid browser or clipboard target.'
    }
    $webMark.PerformClick()
    $json = [IO.File]::ReadAllText($expected)
    if ($json -cnotmatch '^\[\{"origin":"https://fixture\.invalid","verified":"[0-9T:.Z-]+"\}\]$' -or
        $webStatus.Text -notmatch 'Сеанс мог завершиться') { throw "Unexpected web data shape. $json $($webNote.Text)" }
    Update-PanelWebSites
    $webAddress.Text = 'https://fixture.invalid'
    $webAdd.PerformClick()
    if ($webChoice.Items.Count -ne 1 -or $webMark.Text -ne 'Снять отметку') { throw 'Duplicate site or lost mark.' }
    Save-TestPanelPreview 'WebSites'
    $pageTools.AutoScrollPosition = [Drawing.Point]::Empty
    $webMark.PerformClick()
    if ($webChoice.SelectedItem.verified -or !$webOpen.Enabled) { throw 'Cannot remove login mark.' }
    $webDelete.PerformClick()
    if ($webOpen.Enabled -or $webChoice.Items.Count -or [IO.File]::ReadAllText($expected) -ne '[]') { throw 'Cannot delete site.' }
    [IO.File]::WriteAllText($expected, '[{"origin":"https://fixture.invalid?token=synthetic","verified":""}]')
    Update-PanelWebSites
    if ($webChoice.Items.Count -or $webNote.Text -match 'synthetic' -or $webOpen.Enabled) { throw 'Unsafe persisted origin accepted.' }
    [IO.File]::WriteAllText($expected, '[]')
    Update-PanelWebSites
    $junction = Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'site-junction'
    $target = Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'site-target'
    [void][IO.Directory]::CreateDirectory($target)
    $targetFile = Join-Path $target 'web-sites.json'
    $external = '[{"origin":"https://foreign.invalid","verified":""}]'
    [IO.File]::WriteAllText($targetFile, $external)
    New-Item -ItemType Junction -Path $junction -Target $target -ErrorAction Stop | Out-Null
    try {
        $webSitesFile = Join-Path $junction 'web-sites.json'
        $accepted = $true
        try { $null = Read-PanelWebSites } catch { $accepted = $false }
        if ($accepted) { throw 'Website reader followed a directory junction.' }
        $webAddress.Text = 'https://valid.invalid'
        Update-PanelWebSites 'Add'
        if ($webChoice.Items.Count -or [IO.File]::ReadAllText($targetFile) -cne $external) { throw 'Website junction was read or modified.' }
    } finally {
        $webSitesFile = $expected
        [IO.Directory]::Delete($junction)
    }
    $webAddress.Text = ''
    Update-PanelWebSites
}
function Test-PanelToolsSmoke {
    $root = $env:HERMES_TIIT_PANEL_TEST_ROOT
    if ($smokeState.Tools -eq 0) {
        Set-PanelPage 'Tools'
        if ($pageHeading.Text -ne 'Подключения' -or $pageTools.Controls.Find('toolPicker', $true).Count) {
            throw 'The connections page still exposes individual tool toggles.'
        }
        foreach ($action in 'Gateway', 'Mcp', 'Tools') {
            $button = $pageTools.Controls.Find($action + 'ConnectionButton', $true)[0]
            if (!$button.Visible -or $button.GetPreferredSize([Drawing.Size]::Empty).Width -gt $button.Width) {
                throw "The connection shortcut $action is missing or clipped."
            }
            $button.PerformClick()
        }
        foreach ($button in $mcpRefresh,$mcpDiscuss) {
            if (!$button.Visible -or $button.GetPreferredSize([Drawing.Size]::Empty).Width -gt $button.Width) {
                throw 'MCP controls were clipped.'
            }
        }
        if ($mcpChoice.Enabled -or $mcpDiscuss.Enabled -or $mcpState.Process) { throw 'Unexpected automatic MCP operation.' }
        Show-PanelMcpList @{items=@(@{kind='catalog';id='https://fixture.invalid/?secret';configured=$false})}
        if ($mcpChoice.Items.Count -or $mcpNote.Text -match 'secret') { throw 'Unsafe MCP metadata was displayed.' }
        Show-PanelMcpList @{items=@()}
        if ($mcpDiscuss.Enabled -or $mcpNote.Text -notmatch 'пока нет') { throw 'No empty MCP state.' }
        $mcpRefresh.PerformClick()
        if (!$mcpState.Process -or $mcpRefresh.Enabled) { throw 'MCP read did not start in background.' }
        $smokeState.Tools = 1
        return
    }
    if ($smokeState.Tools -eq 1) {
        if ($mcpState.Process) { return }
        if ($mcpChoice.Items.Count -ne 3 -or $mcpDiscuss.Enabled -or $mcpNote.Text -notmatch 'Связь не проверена') {
            throw "Configured MCP server misrepresented. $($mcpNote.Text)"
        }
        $mcpChoice.SelectedIndex = 1
        if (!$mcpDiscuss.Enabled -or $mcpNote.Text -notmatch 'Выберите сервер в каталоге') { throw 'Missing catalogue guidance.' }
        $mcpChoice.SelectedIndex = 2
        if (!$mcpDiscuss.Enabled -or $mcpNote.Text -notmatch 'Локальный пакет') { throw 'Missing local MCP package guidance.' }
        $pageTools.AutoScrollPosition = [Drawing.Point]::new(0, 380)
        Save-TestPanelPreview 'Connections'
        $pageTools.AutoScrollPosition = [Drawing.Point]::Empty
        Test-PanelWebSites
        Test-PanelMaxStatus
        Test-PanelSiteConsent
        Test-ManualIntranetSites
        $mcpDiscuss.PerformClick()
        if (!$auditState.Process -or $mcpNote.Text -notmatch 'tiit-mcp-fixture-b') { throw "MCP chat failed to start. $($panelMessage.Text)" }
        $smokeState.Tools = 2
        return
    }
    if ($smokeState.Tools -eq 2) {
        if ($auditState.Process) { return }
        if ([IO.File]::ReadAllText((Join-Path $root 'mcp-chat.request')) -cne 'tiit-mcp-fixture-b|False|0|True') {
            throw 'Wrong identifier or launch mode for the MCP library chat.'
        }
        $smokeState.Tools = 3
    }
    foreach ($action in 'Gateway', 'Mcp', 'Tools') {
        $request = Join-Path $root ('connection-' + $action)
        if (![IO.File]::Exists($request)) { return }
        if ([IO.File]::ReadAllText($request).Trim() -cne 'True|False') { throw "Wrong launch for $action." }
    }
    return 'Done'
}
function Test-PanelAccountsSmoke {
    if ($accountList.Process -or $accountState.Flow -or $accountState.Reading) { return }
    $fixture = $env:HERMES_TIIT_PANEL_TEST_ROOT
    $preferRequest = Join-Path $fixture 'preferred-account'
    $connectRequest = Join-Path $fixture 'connect.request'
    $badMetadata = Join-Path $fixture 'bad-metadata'
    switch ($smokeState.Accounts) {
        0 {
            Set-PanelPage 'Settings'
            $providerPicker.SelectedIndex = 1
            $smokeState.Accounts = 1
        }
        1 {
            $form.Size = $form.MinimumSize
            $pageSettings.ScrollControlIntoView($showAccounts)
            if ($accountSummary.Text -notmatch '^Основной: Вымышленный личный' -or !$showAccounts.Enabled -or
                $showAccounts.GetPreferredSize([Drawing.Size]::Empty).Width -gt $showAccounts.Width -or
                !($pageSettings.RectangleToScreen($pageSettings.ClientRectangle).Contains($showAccounts.RectangleToScreen($showAccounts.ClientRectangle)))) {
                throw "Account summary/button is missing or clipped at minimum size. Summary: $($accountSummary.Text). Enabled: $($showAccounts.Enabled). Button: $($showAccounts.Width) of $($showAccounts.GetPreferredSize([Drawing.Size]::Empty).Width). Bounds: $($showAccounts.RectangleToScreen($showAccounts.ClientRectangle)) in $($pageProject.RectangleToScreen($pageProject.ClientRectangle))."
            }
            $smokeWatch.Stop()
            try { $showAccounts.PerformClick() } finally { $smokeWatch.Start() }
            if (!$accountList.Process -or $accountList.Action -ne 'Prefer' -or $showAccounts.Enabled -or $providerPicker.Enabled) {
                throw 'Changing the primary account did not start a protected background operation.'
            }
            if ($accountList.Result.accounts[0].preferred -ne $true -or $accountSummary.Text -notmatch '^Сохраняю выбор') {
                throw 'A preference was displayed before native confirmation.'
            }
            $smokeState.Accounts = 2
        }
        2 {
            if ($accountSummary.Text -notmatch '^Основной: Команда QA' -or
                (Get-Content -LiteralPath $preferRequest -Raw).Trim() -ne 'openai-codex|codex-b|profile' -or
                $connect.Text -ne 'Добавить аккаунт…') {
                throw 'Confirmed priority or browser-add action did not match the native fixture.'
            }
            if ($accountMessage.Text -notmatch 'Новый чат начнёт с аккаунта «Команда QA»') {
                throw 'The successful prompt did not identify the account used for the next chat.'
            }
            [IO.File]::WriteAllText((Join-Path $fixture 'duplicate-removal-test'), '1')
            Request-PanelAccounts
            $smokeState.Accounts = 9
        }
        9 {
            $smokeWatch.Stop()
            try { $showAccounts.PerformClick() } finally { $smokeWatch.Start() }
            if ($accountSummary.Text -notmatch '^Основной: Совпавшее имя QA' -or
                $accountList.Result.accounts[0].id -ne 'codex-a' -or
                $accountList.Result.accounts.id -contains 'codex-b') {
                throw 'The card did not show the actual state after removal.'
            }
            Request-PanelAccounts
            $smokeState.Accounts = 10
        }
        10 {
            if ($accountList.Result.accounts.id -contains 'codex-b' -or $accountList.Result.accounts[0].id -ne 'codex-a') {
                throw 'A new process did not read the surviving first account.'
            }
            [IO.File]::WriteAllText((Join-Path $fixture 'missing-accounts-test'), '1')
            Request-PanelAccounts
            $smokeState.Accounts = 11
        }
        11 {
            if ($accountSummary.Text -ne 'Подключений нет' -or $showAccounts.Enabled -or
                $connect.Text -ne 'Войти в браузере' -or !$connect.Enabled) {
                throw 'The card did not correctly reflect a confirmed empty list.'
            }
            Remove-Item -LiteralPath (Join-Path $fixture 'missing-accounts-test')
            Request-PanelAccounts
            $smokeState.Accounts = 12
        }
        12 {
            $connect.PerformClick()
            $smokeState.Accounts = 3
        }
        3 {
            if (!(Test-Path -LiteralPath $connectRequest) -or
                (Get-Content -LiteralPath $connectRequest -Raw -Encoding UTF8).Trim() -ne 'openai-codex|Команда QA') {
                throw 'The chosen account label did not reach the native Connect action.'
            }
            [IO.File]::WriteAllText($badMetadata, '1')
            Request-PanelAccounts
            $smokeState.Accounts = 4
        }
        4 {
            if ($accountList.Result.state -ne 'unknown' -or $connect.Enabled -or $showAccounts.Enabled) {
                throw 'Invalid metadata did not remove stale account controls.'
            }
            Remove-Item -LiteralPath $badMetadata
            Request-PanelAccounts
            $smokeState.Accounts = 5
        }
        5 {
            if ($accountSummary.Text -notmatch '^Основной: Совпавшее имя QA') { throw 'Account metadata did not recover.' }
            Request-PanelAccounts
            if (!$accountList.Process -or $accountList.Request -ne 'openai-codex') { throw 'No Codex request available to test a stale response.' }
            $providerPicker.SelectedIndex = 0
            if ($accountSummary.Text -match 'Вымышленный') { throw 'Codex accounts were shown under Nous.' }
            $smokeState.Accounts = 6
        }
        6 {
            if ($accountList.Result.provider -ne 'nous' -or $connect.Text -ne 'Войти в браузере' -or
                $accountSummary.Text -notmatch 'Вход Nous Portal' -or $accountList.Result.canPrefer) {
                throw 'Nous was exposed as a multi-account provider.'
            }
            [IO.File]::WriteAllText((Join-Path $fixture 'custom-provider'), '1')
            $providerPicker.Tag = $false
            $accountState.SelectionChecked = $false
            & $accountState.Refresh
            $smokeState.Accounts = 7
        }
        7 {
            if ($providerPicker.SelectedItem.Value -ne 'qwen-oauth' -or $modelId.Text -ne 'qwen-native' -or $connect.Enabled) {
                throw 'A saved model from an unlisted provider was not preserved.'
            }
            Set-PanelPage 'Project'
            $projectPicker.Text = $fixture
            $experienceState.Running = $true
            $chatButton.PerformClick()
            if (!$workState.OfferRetry) { throw 'Unknown native provider had no explicit retry.' }
            $smokeState.Confirm = $true
            $chatButton.PerformClick()
            $smokeState.Confirm = $false
            $experienceState.Running = $false
            if ($workState.Clock -or $workMessage.Text -notmatch 'Чат запущен с подтверждениями') {
                throw 'Fallback waited on optional sync or left another chat queued.'
            }
            $smokeState.Accounts = 8
        }
        8 {
            $chatRequest = Join-Path $fixture 'chat.request'
            if (!(Test-Path -LiteralPath $chatRequest) -or !$chatButton.Enabled) { return }
            if ((Get-Content -LiteralPath $chatRequest -Raw).Trim() -ne 'native' -or
                (Test-Path -LiteralPath (Join-Path $env:LOCALAPPDATA 'Hermes-TIIT-Panel\account-choice.json'))) {
                throw 'A chat received overrides or account settings were copied to the panel.'
            }
            return 'Done'
        }
    }
}
function Test-PanelStudySmoke {
    if ($accountList.Process -or $accountState.Flow -or $accountState.Reading) { return }
    $fixture = $env:HERMES_TIIT_PANEL_TEST_ROOT
    $projectFolder = Join-Path $fixture 'Исходный проект [QA]'
    $studyRequest = Join-Path $fixture 'study.request'
    $actionError = Join-Path $fixture 'panel-action-error'
    $expectedComment = "Проверьте `"чертёж`" и 'спецификацию'`r`nСтрока 2: & | % ! ^ < > \ [x] $"
    $studyCommentPath = Join-Path $fixture 'study.comment'
    switch ($smokeState.Study) {
        0 {
            $pageProject.ScrollControlIntoView($studyButton)
            if (!$studyButton.Enabled -or $studyButton.Text -ne 'Изучить проект' -or
                $studyButton.GetPreferredSize([Drawing.Size]::Empty).Width -gt $studyButton.Width -or
                $studyButton.Right -gt $studyCard.ClientSize.Width -or $form.AcceptButton -ne $chatButton -or
                $openSkillsLink.GetPreferredSize([Drawing.Size]::Empty).Width -gt $openSkillsLink.Width) {
                throw 'The study shortcut is unavailable, clipped or replaces the ordinary chat default.'
            }
            if (!$studyComment.Visible -or !$studyComment.Multiline -or !$studyComment.AcceptsReturn -or
                $studyComment.MaxLength -ne 4000 -or $studyComment.Height -lt (2 * $studyComment.Font.Height)) {
                throw 'The optional task field is unavailable, clipped or cannot accept multiple lines.'
            }
            $projectPicker.Text = ''
            $studyButton.PerformClick()
            if ($studyState.Process -or $studyFeedback.Text -ne 'Сначала выберите папку проекта.') {
                throw 'Study started with an empty project path.'
            }
            $projectPicker.Text = Join-Path $fixture 'Отсутствующая папка'
            $studyButton.PerformClick()
            if ($studyState.Process -or $studyFeedback.Text -ne 'Выбранная папка проекта недоступна.') {
                throw 'Study started with a missing project path.'
            }
            [void][IO.Directory]::CreateDirectory($projectFolder)
            [IO.File]::WriteAllText((Join-Path $projectFolder 'study-fixture.marker'), [guid]::NewGuid().ToString())
            $providerPicker.SelectedIndex = 1
            foreach ($astra in 'gpt-6.3-astra', 'gpt-6.2-astra', 'gpt-6-astra', 'gpt-6-astra-900k') {
                if (!$modelId.Items.Contains($astra)) { throw "Codex model suggestions are missing $astra." }
            }
            $modelId.SelectedItem = 'gpt-6.3-astra'
            if ($modelId.Text -cne 'gpt-6.3-astra' -or $modelId.DropDownStyle -ne 'DropDown' -or
                $modelHint.GetToolTip($modelId) -notmatch 'зависит от аккаунта') {
                throw 'The Astra selection, editable model field or account availability guidance is missing.'
            }
            $smokeState.Study = 1
        }
        1 {
            $projectPicker.Text = $projectFolder
            $studyComment.Text = 'Черновик предыдущего проекта'
            $projectPicker.Text = $fixture
            if ($studyComment.Text) { throw 'Changing the project kept the previous draft.' }
            # Use two spellings of the same directory even when TEMP has no short-name alias.
            $projectPicker.Text = $projectFolder + '\.'
            $studyComment.Text = $expectedComment
            $unattended.Checked = $true
            $skillCatalogState.RefreshAfter = [DateTime]::UtcNow.AddMinutes(10)
            [IO.File]::WriteAllText($actionError, '')
            $env:TIIT_STUDY_COMMENT = 'parent-synthetic-sentinel'
            $studyButton.PerformClick()
            if ($env:TIIT_STUDY_COMMENT -cne 'parent-synthetic-sentinel') {
                throw 'The study launch failed to restore the parent environment.'
            }
            Remove-Item Env:TIIT_STUDY_COMMENT
            if (!$studyState.Process -or $studyButton.Enabled -or !$chatButton.Enabled -or $unattended.Checked) {
                throw "Study launch: process $([bool]$studyState.Process), study $($studyButton.Enabled), chat $($chatButton.Enabled), unattended $($unattended.Checked), action error $($studyFeedback.Text)."
            }
            $smokeState.Study = 2
        }
        2 {
            if ($studyState.Process) { return }
            $expectedArgument = (Get-Item -LiteralPath $projectFolder).FullName
            if (!(Test-Path -LiteralPath $studyRequest) -or
                ![string]::Equals([IO.File]::ReadAllText($studyRequest), $expectedArgument, [StringComparison]::OrdinalIgnoreCase) -or
                !$studyButton.Enabled -or $panelMessage.Text -ne 'Сеанс изучения завершён.' -or
                $skillCatalogState.RefreshAfter -ne [DateTime]::MinValue) {
                $diagnostics = foreach ($name in 'study.launch', 'study.child', 'study.exit') {
                    $path = Join-Path $fixture $name
                    $value = if (Test-Path -LiteralPath $path) { [IO.File]::ReadAllText($path) } else { 'not recorded' }
                    "$name=$value"
                }
                throw "Study launch did not preserve the path or invalidate the skill catalogue on completion. $($diagnostics -join '; ')"
            }
            if ([IO.File]::ReadAllText((Join-Path $fixture 'study.force')) -ne 'False') {
                throw 'The ordinary study shortcut requested a full re-study.'
            }
            if ([IO.File]::ReadAllText($studyCommentPath) -cne $expectedComment) {
                throw 'The explicit study did not receive the exact multiline task.'
            }
            if ($studyComment.Text -cne $expectedComment) {
                throw 'Resolving the selected folder to its full path cleared the draft.'
            }
            $launch = [IO.File]::ReadAllText((Join-Path $fixture 'study.launch')) | ConvertFrom-Json
            if ($launch.arguments -like '*чертёж*' -or [IO.File]::ReadAllText($settingsFile) -like '*чертёж*') {
                throw 'The task appeared in process arguments or saved settings.'
            }
            $studyComment.Text = '   '
            $studyButton.PerformClick()
            if (!$studyState.Process -or $env:TIIT_STUDY_COMMENT) { throw 'Blank study failed to start, or leaked into the panel environment.' }
            $smokeState.Study = 3
        }
        3 {
            if ($studyState.Process) { return }
            if ([IO.File]::ReadAllText($studyCommentPath) -ne '' -or $panelMessage.Text -ne 'Сеанс изучения завершён.') {
                throw 'A blank task changed the ordinary study.'
            }
            $projectPicker.Text = ''
            $smokeState.Pick = $smokeState.NetworkProject
            $pickProjectButton.PerformClick()
            $saved = [IO.File]::ReadAllText($settingsFile) | ConvertFrom-Json
            if ($projectPicker.Text -cne $smokeState.NetworkProject -or $saved.paths[0] -cne $smokeState.NetworkProject) {
                throw 'The folder picker or recent projects altered the UNC path.'
            }
            $projectPicker.Text = ''
            $projectPicker.Text = $smokeState.NetworkProject
            $studyButton.PerformClick()
            if (!$studyState.Process) { throw 'A manually entered UNC project did not launch study.' }
            $smokeState.Study = 4
        }
        4 {
            if ($studyState.Process) { return }
            $launch = [IO.File]::ReadAllText((Join-Path $fixture 'study.launch')) | ConvertFrom-Json
            if ($launch.workingDirectory -cne $smokeState.NetworkProject -or
                [IO.File]::ReadAllText($studyRequest) -cne $smokeState.NetworkProject -or
                $panelMessage.Text -ne 'Сеанс изучения завершён.') {
                throw 'The study working directory or child project argument lost the UNC path.'
            }
            $projectPicker.Text = $projectFolder
            $unattended.Checked = $false
            return 'Done'
        }
    }
}
$form.Add_Shown({
    [IO.File]::WriteAllText($smokeProgress, ('shown' + [Environment]::NewLine))
    $smokeState.Work = 'Startup'
    $smokeState.Sync = 0
    $smokeState.Memory = 0
    $smokeState.NetworkProject = '\\tiit-test.invalid\Проекты\Сетевой проект [QA]'
    $env:HERMES_YOLO_MODE = '1'
    $smokeWatch.Start()
    $chatButton.PerformClick()
    if ($chatButton.Text -ne 'Открыть чат' -or $projectPicker.Text) { throw 'Folder cancellation left a pending launch.' }
    $smokeState.Pick = [IO.Directory]::CreateDirectory((Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'Работа [QA]')).FullName
    $chatButton.PerformClick()
    if (!$updateState.Running -or $chatButton.Text -ne 'Отменить запуск') { throw 'Startup request was not queued.' }
})
'@
    $source = $source.Insert($showIndex, $catalogSmoke + "`r`n    ")
    [IO.File]::WriteAllText($scriptPath, $source, [Text.UTF8Encoding]::new($true))
    foreach ($taskScript in 'task-runtime.ps1','panel-tasks.ps1') { Copy-Item -LiteralPath (Join-Path $repoRoot $taskScript) -Destination $testRoot }
    $skillsFixture = [IO.File]::ReadAllText((Join-Path $repoRoot 'panel-skills.ps1'))
    $adviceProbe = @'
    $dialogFixture = @{ Stage=0; Failure='' }
    $adviceProbeTimer = New-Object Windows.Forms.Timer
    $adviceProbeTimer.Interval = 225
    $smoke = $smokeState
    $adviceProbeTimer.Add_Tick({
        try {
            switch ($dialogFixture.Stage) {
                0 {
                    if ($list.Items.Count -ne 2 -or $list.SelectedItem.Label -notmatch 'Первый совет' -or
                        $values['alternative'].Text -notmatch 'Компромисс' -or !$body.AutoScroll -or !$remove.Enabled -or !$removeAll.Enabled) {
                        throw 'The advice list did not show two selectable cards and their contents.'
                    }
                    $list.SelectedIndex = 1
                    if ($values['goal'].Text -notmatch 'Второй совет') { throw 'The selected advice body was not shown.' }
                    if (!$headings['goal'].Font.Bold -or $headings['goal'].ForeColor.ToArgb() -eq $values['goal'].ForeColor.ToArgb()) {
                        throw 'The advice heading did not have its distinct font and colour.'
                    }
                    if ($env:HERMES_TIIT_PANEL_TEST_PREVIEW) {
                        $bitmap = [Drawing.Bitmap]::new($dialog.Width, $dialog.Height)
                        try {
                            $dialog.DrawToBitmap($bitmap, [Drawing.Rectangle]::new([Drawing.Point]::Empty, $bitmap.Size))
                            $bitmap.Save((Join-Path $env:HERMES_TIIT_PANEL_TEST_PREVIEW 'StudyAdvice.png'), [Drawing.Imaging.ImageFormat]::Png)
                        } finally { $bitmap.Dispose() }
                    }
                    $remove.PerformClick()
                    if ($state.Process -or $smoke.ConfirmationTitle -ne 'Удалить совет') { throw 'Advice deletion skipped confirmation.' }
                    $refresh.PerformClick()
                    if (!$state.Process) { throw 'Advice refresh did not invoke the catalogue.' }
                    $dialogFixture.Stage = 1
                }
                1 {
                    if ($state.Process) { return }
                    if ($list.Items.Count -ne 2 -or $list.SelectedIndex -ne 1) { throw 'Refreshing advice lost the selection.' }
                    $smoke.Confirm = $true
                    $remove.PerformClick()
                    $smoke.Confirm = $false
                    if (!$state.Process) { throw 'Confirmed advice deletion did not start.' }
                    $dialogFixture.Stage = 2
                }
                2 {
                    if ($state.Process) { return }
                    if ($list.Items.Count -ne 1 -or $values['goal'].Text -notmatch 'Первый совет') { throw 'Single advice deletion was not reflected.' }
                    $smoke.Confirm = $true
                    $removeAll.PerformClick()
                    $smoke.Confirm = $false
                    if (!$state.Process -or $smoke.ConfirmationTitle -ne 'Удалить все советы') { throw 'Delete all advice skipped confirmation.' }
                    $dialogFixture.Stage = 3
                }
                3 {
                    if ($state.Process) { return }
                    if ($list.Items.Count -ne 0 -or $remove.Enabled -or $removeAll.Enabled -or $status.Text -notmatch 'пока нет советов') {
                        throw 'The advice dialog did not display its empty state.'
                    }
                    $dialog.Close()
                }
            }
        } catch {
            $dialogFixture.Failure = $_.Exception.Message
            $dialog.Close()
        }
    }.GetNewClosure())
    $adviceProbeTimer.Start()
    try { [void]$dialog.ShowDialog($form) } finally { $adviceProbeTimer.Dispose() }
    if ($dialogFixture.Failure) { throw $dialogFixture.Failure }
    [IO.File]::WriteAllText((Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'advice.checked'), 'pass')
'@
    $skillsFixture = $skillsFixture.Replace('[void]$dialog.ShowDialog($form)', $adviceProbe)
    [IO.File]::WriteAllText((Join-Path $testRoot 'panel-skills.ps1'), $skillsFixture, [Text.UTF8Encoding]::new($true))
    $transferFixture = [IO.File]::ReadAllText($transferSourcePath)
    $transferStart = @'
        if (!$info.RedirectStandardInput -or !$info.CreateNoWindow -or $info.UseShellExecute -or
            $info.Arguments -match 'Synthetic-|C:\\Demo' -or $info.Arguments -notmatch '--profile') {
            throw 'A secret or an archive path would be sent outside the stdin channel.'
        }
        if ($Request.action -eq 'import') {
            $chatCount = $workState.Chats.Count
            Start-PanelAction 'Chat'
            Start-ExperienceSync
            if ($workState.Chats.Count -ne $chatCount -or $experienceState.Running) {
                throw 'An import allowed a chat or a profile sync to start.'
            }
        }
        $fixturePath = Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'profile-transfer-fixture.ps1'
        $info.Arguments = ConvertTo-PanelCommandLine @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',$fixturePath)
        $process = [Diagnostics.Process]::Start($info)
'@
    # The modal sequence launches a profile lookup and worker for each request.
    # Keep the existing per-step deadline on each request, including the lookup.
    $transferLookup = '$runtime = Invoke-TiitRuntimeProcess (Get-PanelPowerShellPath)'
    Assert-True ($transferFixture.Contains($transferLookup)) 'Missing transfer lookup shim.'
    $transferProgress = @'
if ($smokeState.Failed) { throw 'The smoke test already failed.' }
        $smokeState.TransferStep++
        $smokeState.TransferAction = $Request.action
        $smokeState.TransferClock.Restart()
'@
    $transferPump = '[Windows.Forms.Application]::DoEvents()'
    Assert-True ($transferFixture.Contains($transferPump)) 'Missing transfer message pump shim.'
    $stopTransferWorker = @'
            if ($smokeState.Failed) {
                if (!$process.HasExited) { $process.Kill() }
                throw 'The transfer worker timed out during the smoke test.'
            }
'@
    $transferFixture = $transferFixture.Replace($transferLookup, ($transferProgress + "`r`n        " + $transferLookup)).
        Replace($transferPump, ($transferPump + "`r`n" + $stopTransferWorker)).
        Replace('$process = [Diagnostics.Process]::Start($info)', $transferStart).
        Replace('[void]$dialog.ShowDialog($form)', 'Invoke-TestTransferDialog $dialog')
    [IO.File]::WriteAllText((Join-Path $testRoot 'panel-transfer.ps1'), $transferFixture, [Text.UTF8Encoding]::new($true))
    [IO.File]::WriteAllText((Join-Path $testRoot 'profile-transfer.py'), '# fixture placeholder')
    $transferWorker = @'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$root = $env:HERMES_TIIT_PANEL_TEST_ROOT
$reader = [IO.StreamReader]::new([Console]::OpenStandardInput(), [Text.UTF8Encoding]::new($false))
try { $request = ConvertFrom-Json -InputObject $reader.ReadToEnd() -ErrorAction Stop }
finally { $reader.Dispose() }
$marker = $request.action
$db = Join-Path $root 'vault-fixture.json'
$id = 'a' * 32
$reply = @{ok=$true}
if ($request.action -ne 'import' -and $request.PSObject.Properties['restore_grants']) { exit 11 }
switch ($request.action) {
    'export' {
        $marker = 'export-' + $request.mode
        if ($request.mode -eq 'full' -and $request.include_vault) { '{"ok":false,"error":"vault_unavailable"}'; exit 1 }
        if ($request.mode -eq 'skills' -and ($request.password -or $request.include_auth -or $request.include_vault)) { exit 2 }
        if ($request.mode -eq 'full' -and ($request.password -cne 'Synthetic-Архив' -or !$request.include_auth -or $request.include_vault)) { exit 2 }
    }
    'preview' {
        if ($request.password -ceq 'wrong') { '{"ok":false,"error":"authentication"}'; exit 1 }
        if ($request.password -cne 'Synthetic-Архив' -or $request.include_auth -or $request.include_vault) { exit 3 }
        $reply += @{archive_id='demo-archive-id';groups=@('skills','settings','history','memory','advice','auth','vault')
            files=8;bytes=18000;mode='full';includes_auth=$true;includes_vault=$true}
        if ($request.path -notlike '*legacy.zip') { $reply.grant_count = 3 }
    }
    'import' {
        if (!$request.confirm -or $request.archive_id -cne 'demo-archive-id' -or $request.password -cne 'Synthetic-Архив' -or
            !$request.include_vault) { exit 4 }
        $case = [IO.Path]::GetFileNameWithoutExtension($request.path)
        if ($case -in 'grants','partial') {
            if ($request.restore_grants -isnot [bool] -or !$request.restore_grants -or $request.include_auth) { exit 12 }
            $marker = $case
            $reply.grants_failed = [int]($case -eq 'partial')
            $reply.grants_existing = 1
            $reply.grants_restored = 2 - $reply.grants_failed
        } elseif (!$request.include_auth -or $request.PSObject.Properties['restore_grants']) { exit 13 }
        $reply.backup = 'synthetic-backup'
        $reply.native_preserved = 2
    }
    'vault-list' {
        $reply.entries = @()
        if ([IO.File]::Exists($db)) { $reply.entries += (ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($db))) }
        if ([IO.File]::Exists((Join-Path $root 'unified-list'))) {
            if (![IO.File]::Exists((Join-Path $root 'transfer-native-delete'))) {
                $reply.entries += @{id=('b' * 32);label='Почта';username='demo@example.com';native_only=$true;origin='https://login.example.com'}
            }
            $reply.entries += @{id=('c' * 32);label='Кабинет';username='demo@example.com';origin='';saved_origin='https://import.example.com'}
            $reply.native_unavailable = [IO.File]::Exists((Join-Path $root 'native-unavailable'))
        }
    }
    'vault-create' {
        if ($request.secret -cne 'Synthetic-vault' -or $request.label -cne 'Тестовая запись' -or $request.origin -cne 'https://example.com') { exit 5 }
        $reply.entry = @{id=$id;label=$request.label;username=$request.username;notes=$request.notes;origin=$request.origin}
        [IO.File]::WriteAllText($db, (ConvertTo-Json -Compress -InputObject $reply.entry))
    }
    'vault-update' {
        if ($request.id -cne $id -or $request.secret -or $request.label -cne 'Тестовая запись после изменения') { exit 6 }
        $reply.entry = @{id=$id;label=$request.label;username=$request.username;notes=$request.notes;origin=$request.origin}
        [IO.File]::WriteAllText($db, (ConvertTo-Json -Compress -InputObject $reply.entry))
    }
    'vault-reveal' { if ($request.id -cne $id -or $request.secret) { exit 7 } }
    'vault-delete' {
        if ($request.id -ceq ('b' * 32)) { $marker = 'native-delete' }
        elseif ($request.id -ceq $id) { [IO.File]::Delete($db) }
        else { exit 8 }
    }
    default { exit 9 }
}
[IO.File]::WriteAllText((Join-Path $root ('transfer-' + $marker)), 'pass')
ConvertTo-Json -Depth 5 -Compress -InputObject $reply
'@
    [IO.File]::WriteAllText((Join-Path $testRoot 'profile-transfer-fixture.ps1'), $transferWorker, [Text.UTF8Encoding]::new($true))
    Copy-Item -LiteralPath (Join-Path $repoRoot 'runtime.ps1') -Destination $testRoot
    [void][IO.Directory]::CreateDirectory((Join-Path $testRoot 'assets'))
    Copy-Item -LiteralPath (Join-Path $repoRoot 'assets\Hermes-TIIT.ico') -Destination (Join-Path $testRoot 'assets')
    # Decode reference pixels in the runner. Loading WPF in the WinForms child changes its DPI metrics.
    Add-Type -AssemblyName PresentationCore
    $ico = [IO.File]::OpenRead((Join-Path $testRoot 'assets\Hermes-TIIT.ico'))
    try {
        $decoder = [Windows.Media.Imaging.IconBitmapDecoder]::new($ico, 'PreservePixelFormat', 'OnLoad')
        foreach ($frame in $decoder.Frames) {
            $bgra = [Windows.Media.Imaging.FormatConvertedBitmap]::new($frame, [Windows.Media.PixelFormats]::Bgra32, $null, 0)
            $stride = $frame.PixelWidth * 4
            $pixels = [byte[]]::new($stride * $frame.PixelHeight)
            $bgra.CopyPixels($pixels, $stride, 0)
            [IO.File]::WriteAllBytes((Join-Path $testRoot "branding-$($frame.PixelWidth).bgra"), $pixels)
        }
    } finally { $ico.Dispose() }

    @'
param([switch]$GitHubLogin)
[IO.File]::WriteAllText((Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'github-login.request'), [string][bool]$GitHubLogin)
exit 0
'@ | Set-Content -LiteralPath (Join-Path $testRoot 'github-login-fixture.ps1') -Encoding UTF8

    @'
param([string]$Section = 'All')
if ($Section -eq 'AuthNous') { 'Saved'; return }
if ($Section -eq 'AuthCodex') { 'Saved'; return }
if ($Section -eq 'Memory') {
    [IO.File]::WriteAllText((Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'status-Memory'), '1')
    'ПАМЯТЬ'; 'Встроенная память: Включена'; return
}
if ($Section -eq 'Paths') { Join-Path $env:HERMES_HOME 'profiles\tiit'; return }
if ($Section -eq 'ModelSelection' -and (Test-Path -LiteralPath (Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'custom-provider'))) {
    [pscustomobject]@{ Provider = 'qwen-oauth'; Model = 'qwen-native'; CanInitialize = $false }
    return
}
if ($Section -eq 'ModelSelection') { [pscustomobject]@{ Provider = 'nous'; Model = 'saved-model'; CanInitialize = $false }; return }
'SUMMARY','Login: synthetic','Memory: synthetic','Tools: synthetic','MCP: synthetic','Paths: synthetic'
'@ | Set-Content -LiteralPath (Join-Path $testRoot 'status.ps1') -Encoding UTF8
    @'
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class TiitFixturePath
{
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern uint GetLongPathNameW(string path, StringBuilder buffer, uint length);

    public static string LongName(string path)
    {
        if (String.IsNullOrEmpty(path)) return null;
        var buffer = new StringBuilder(32768);
        uint length = GetLongPathNameW(path, buffer, (uint)buffer.Capacity);
        if (length == 0 || length >= buffer.Capacity) return null;
        return buffer.ToString();
    }
}
"@

function Get-TiitFixtureHermesFailure {
    $expected = $env:HERMES_TIIT_PANEL_TEST_EXPECTED_HERMES
    $actual = (Get-Command hermes -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    $expectedFull = [TiitFixturePath]::LongName($expected)
    $actualFull = [TiitFixturePath]::LongName($actual)
    if (!$expectedFull -or !$actualFull -or ![string]::Equals($expectedFull, $actualFull, [StringComparison]::OrdinalIgnoreCase)) {
        return "Hermes path mismatch. Expected [$expected], resolved [$actual]. PATH [$env:Path]."
    }
}
'@ | Set-Content -LiteralPath (Join-Path $testRoot 'fixture-hermes-path.ps1') -Encoding UTF8
    @'
param([string]$Action, [string]$Provider, [string]$AccountId, [string]$AccountScope, [string]$AccountLabel)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$root = $env:HERMES_TIIT_PANEL_TEST_ROOT
$preferredPath = Join-Path $root 'preferred-account'
$renamedPath = Join-Path $root 'renamed-account'
$removedPath = Join-Path $root 'removed-account'
if (Test-Path -LiteralPath (Join-Path $root 'bad-metadata')) { 'invalid response'; exit 0 }
$preferred = if (Test-Path -LiteralPath $preferredPath) { 'codex-b' } else { 'codex-a' }
if ($Action -eq 'Prefer') {
    if ($Provider -ne 'openai-codex' -or $AccountId -ne 'codex-b' -or $AccountScope -ne 'profile') { exit 11 }
    Start-Sleep -Milliseconds 500
    [IO.File]::WriteAllText($preferredPath, "$Provider|$AccountId|$AccountScope")
    $preferred = $AccountId
}
$result = @{ provider=$Provider; state='saved'; ok=$true; canAdd=$false; canPrefer=$false; selectionMode='none'; accounts=@() }
if ($Action -eq 'Rename') {
    if ($Provider -ne 'openai-codex' -or $AccountId -ne 'codex-b' -or $AccountScope -ne 'profile') { exit 11 }
    Start-Sleep -Milliseconds 500
    if ($AccountLabel -eq 'Причина отказа') {
        $result.ok = $false
        $result | ConvertTo-Json -Compress -Depth 4
        exit 1
    }
    if ($AccountLabel -cne 'Команда QA') { exit 11 }
    [IO.File]::WriteAllText($renamedPath, $AccountLabel)
}
if ($Action -eq 'Remove') {
    if ($Provider -ne 'openai-codex' -or $AccountId -ne 'codex-b' -or $AccountScope -ne 'profile' -or
        (Test-Path -LiteralPath $removedPath)) { exit 11 }
    Start-Sleep -Milliseconds 500
    if ([IO.File]::ReadAllText((Join-Path $root 'remove.input')) -eq 'refuse') {
        $result.ok = $false
        $result.message = 'Подключение защищено тестовым условием.'
        $result | ConvertTo-Json -Compress -Depth 4
        exit 1
    }
    [IO.File]::WriteAllText($removedPath, "$Provider|$AccountId|$AccountScope")
}
if ($Provider -eq 'openai-codex') {
    $result.canAdd=$true
    if (Test-Path -LiteralPath (Join-Path $root 'missing-accounts-test')) {
        $result.state='missing'
        $result | ConvertTo-Json -Compress -Depth 4
        exit 0
    }
    $removed = Test-Path -LiteralPath $removedPath
    if ($removed) { $preferred = 'codex-a' }
    $result.canPrefer=!$removed
    $result.selectionMode='preferred'
    $result.message = if ($Action -eq 'Remove') { 'Подключение удалено, но его локальное название не удалось очистить.' }
    else { 'При ошибке или лимите Hermes может выбрать другой аккаунт.' }
    $labels = @{ 'codex-a'='Вымышленный личный'; 'codex-b'='Вымышленный рабочий'; 'codex-root'='Вымышленный общий' }
    if (Test-Path -LiteralPath $renamedPath) { $labels['codex-b'] = [IO.File]::ReadAllText($renamedPath) }
    if (Test-Path -LiteralPath (Join-Path $root 'duplicate-removal-test')) {
        $labels['codex-a'] = $labels['codex-b'] = 'Совпавшее имя QA'
    }
    foreach ($id in 'codex-a', 'codex-b', 'codex-root') {
        if ($removed -and $id -eq 'codex-b') { continue }
        $scope = if ($id -eq 'codex-root') { 'root' } else { 'profile' }
        $result.accounts += @{
            provider=$Provider; id=$id; label=$labels[$id]; scope=$scope; state='saved'
            canPrefer=$scope -eq 'profile' -and !$removed; preferred=$id -eq $preferred; canRename=$scope -eq 'profile'
            canRemove=$id -eq 'codex-b'; removeReason=$(if ($scope -eq 'root') { 'Унаследованное подключение нельзя удалить.' })
        }
    }
} elseif ($Provider -eq 'nous') {
    if ($Action -eq 'List') { $result.state='unsupported'; $result | ConvertTo-Json -Compress; exit 0 }
    if ($Action -ne 'Status') { exit 3 }
    $result.guest=$false
    $result.accounts += @{
        provider=$Provider; id='singleton'; label='Вход Nous Portal'; scope='profile'; state='saved'
        canPrefer=$false; preferred=$false
    }
}
$result | ConvertTo-Json -Compress -Depth 4
'@ | Set-Content -LiteralPath (Join-Path $testRoot 'accounts.ps1') -Encoding UTF8
    @'
if ($env:LOCALAPPDATA -ne $env:HERMES_TIIT_PANEL_TEST_EXPECTED_LOCALAPPDATA) {
    [ordered]@{ok=$false;message='update LOCALAPPDATA mismatch'} | ConvertTo-Json -Compress
    exit 2
}
. (Join-Path $PSScriptRoot 'fixture-hermes-path.ps1')
$failure = Get-TiitFixtureHermesFailure
if ($failure) {
    [ordered]@{ok=$false;message="Update did not inherit the fixture Hermes. $failure"} | ConvertTo-Json -Compress
    exit 3
}
[IO.File]::WriteAllText((Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'update.started'), $env:LOCALAPPDATA)
[ordered]@{ok=$true;message='synthetic update'} | ConvertTo-Json -Compress
'@ | Set-Content -LiteralPath (Join-Path $testRoot 'update.ps1') -Encoding UTF8
    @'
if ($env:LOCALAPPDATA -ne $env:HERMES_TIIT_PANEL_TEST_EXPECTED_LOCALAPPDATA) {
    [ordered]@{ok=$false;message='experience LOCALAPPDATA mismatch'} | ConvertTo-Json -Compress
    exit 2
}
. (Join-Path $PSScriptRoot 'fixture-hermes-path.ps1')
$failure = Get-TiitFixtureHermesFailure
if ($failure) {
    [ordered]@{ok=$false;message="Experience did not inherit the fixture Hermes. $failure"} | ConvertTo-Json -Compress
    exit 3
}
$root = $env:HERMES_TIIT_PANEL_TEST_ROOT
[IO.File]::WriteAllText((Join-Path $root 'experience.started'), $env:LOCALAPPDATA)
Add-Content -LiteralPath (Join-Path $root 'experience.requests') -Value 'start'
if ([IO.File]::Exists((Join-Path $root 'experience.offline'))) {
    [ordered]@{ok=$false;message='synthetic offline'} | ConvertTo-Json -Compress
    exit 1
}
if ([IO.File]::Exists((Join-Path $root 'experience.remote-auth'))) {
    [Console]::Error.WriteLine('experience.ps1: remote-auth')
    [ordered]@{ok=$false;message='Git Credential Manager'} | ConvertTo-Json -Compress
    exit 1
}
$store = Join-Path $env:LOCALAPPDATA 'Hermes-TIIT-Panel\experience'
[void][IO.Directory]::CreateDirectory((Join-Path $store 'repo\archives'))
[void][IO.Directory]::CreateDirectory((Join-Path $store 'state'))
[IO.File]::WriteAllText((Join-Path $store 'state\baseline.json'), '{}')
[ordered]@{ok=$true;message='synthetic experience'} | ConvertTo-Json -Compress
'@ | Set-Content -LiteralPath (Join-Path $testRoot 'experience.ps1') -Encoding UTF8
    $setupFixture = @'
param([string]$Action, [int]$Days, [string]$Tool, [switch]$Pause, [switch]$Yolo, [switch]$ForceStudy,
    [string]$Provider, [string]$ModelId, [string]$AccountLabel, [string]$ProjectDirectory, [string]$AdviceId, [string]$SkillId)
if ($Action -eq 'TransferProfileInfo') {
    $engine = if ($PSVersionTable.PSEdition -eq 'Core') { Join-Path $PSHOME 'pwsh.exe' } else { Join-Path $PSHOME 'powershell.exe' }
    $metadata = @{ok=$true;profile=(Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'Профиль tiit')
        python=$engine;mode='legacy';directory=$env:HERMES_TIIT_PANEL_TEST_ROOT}
    $json = ConvertTo-Json -Compress -InputObject $metadata
    [regex]::Replace($json, '[^\x20-\x7e]', { param($match); '\u{0:x4}' -f [int][char]$match.Value })
    exit 0
}
if ($Action -eq 'McpLibrary') {
    if ($Pause -or $Yolo -or $SkillId -or $ProjectDirectory) { exit 20 }
    '{"items":[{"id":"configured-a","kind":"configured","configured":true},{"id":"fixture-a","kind":"catalog","configured":false},{"id":"fixture-b","kind":"local","configured":false}]}'
    exit 0
}
if ($Action -eq 'LibraryChat' -and $SkillId) {
    [IO.File]::WriteAllText((Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'mcp-chat.request'), "$SkillId|$Yolo|$env:HERMES_YOLO_MODE|$Pause")
    exit 0
}
if ($Action -in 'AuditSkills', 'LibraryChat') {
    $request = if ($Action -eq 'LibraryChat') { 'library.request' } else { 'audit.request' }
    $path = Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT $request
    [IO.File]::AppendAllText($path, "$Provider|$ModelId|$ProjectDirectory|$Yolo|$env:HERMES_YOLO_MODE|$Pause`n")
    Start-Sleep -Milliseconds 350
    exit 0
}
if ($Action -in 'OpenSkillFolder', 'OpenSkillFile') {
    $path = Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT "$Action-$SkillId"
    [IO.File]::WriteAllText($path, "$Action|$SkillId|$ProjectDirectory|$Pause")
    if ($SkillId -ceq 'layers') { exit 1 }
    exit 0
}
if ($Action -eq 'Connect') {
    [IO.File]::WriteAllText((Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'connect.request'), "$Provider|$AccountLabel", [Text.UTF8Encoding]::new($false))
    exit 0
}
if ($Action -eq 'Chat') {
    if ($env:TIIT_STUDY_COMMENT) { exit 15 }
    if ($Provider -eq 'nous') {
        $folder = [IO.Path]::GetFileName([IO.Directory]::GetCurrentDirectory())
        [IO.File]::AppendAllText((Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'work.requests'), "$Provider|$ModelId|$Yolo|$env:HERMES_YOLO_MODE|$Pause|$folder`n")
        exit 0
    }
    if ($Provider -or $ModelId -or $AccountLabel -or $Yolo) { exit 5 }
    $chatMarker = Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'chat.request'
    [IO.File]::WriteAllText("$chatMarker.tmp", 'native')
    [IO.File]::Move("$chatMarker.tmp", $chatMarker)
    exit 0
}
if ($Action -eq 'StudyProject') {
    [IO.File]::WriteAllText((Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'study.comment'), [string]$env:TIIT_STUDY_COMMENT)
    $expected = Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'Исходный проект [QA]'
    $cwd = [IO.Directory]::GetCurrentDirectory()
    $markerName = 'study-fixture.marker'
    $expectedMarker = [IO.File]::ReadAllText((Join-Path $expected $markerName))
    $syntheticNetworkProject = '\\tiit-test.invalid\Проекты\Сетевой проект [QA]'
    $argumentIsAbsolute = ([IO.Path]::GetPathRoot($ProjectDirectory)).Length -gt 2
    # The Windows runner may give us the same directory through a short-name TEMP alias.
    $cwdMarker = Join-Path $cwd $markerName
    $cwdMatches = [IO.File]::Exists($cwdMarker) -and [IO.File]::ReadAllText($cwdMarker) -ceq $expectedMarker
    $argumentMatches = $false
    if ($ProjectDirectory -ceq $syntheticNetworkProject) {
        $argumentMatches = $true
    } elseif ($argumentIsAbsolute) {
        $argumentMarker = Join-Path $ProjectDirectory $markerName
        $argumentMatches = [IO.File]::Exists($argumentMarker) -and [IO.File]::ReadAllText($argumentMarker) -ceq $expectedMarker
    }
    [IO.File]::WriteAllText((Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'study.child'),
        (ConvertTo-Json -Compress -InputObject @{
            expectedPath = $expected; currentDirectory = $cwd; projectDirectory = $ProjectDirectory
            argumentIsAbsolute = $argumentIsAbsolute; argumentMatches = $argumentMatches; cwdMatches = $cwdMatches
            provider = $Provider; modelId = $ModelId; yolo = [bool]$Yolo; pause = [bool]$Pause
        }))
    if (!$cwdMatches -or !$argumentMatches -or $Provider -cne 'openai-codex' -or $ModelId -cne 'gpt-6.3-astra' -or $Yolo -or !$Pause) { exit 14 }
    Start-Sleep -Milliseconds 500
    [IO.File]::WriteAllText((Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'study.request'), $ProjectDirectory)
    [IO.File]::WriteAllText((Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'study.force'), [string][bool]$ForceStudy)
    if ($ForceStudy) { exit 3 }
    exit 0
}
if ($Action -in 'Gateway', 'Mcp', 'Tools') {
    $request = Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT ('connection-' + $Action)
    [IO.File]::WriteAllText("$request.tmp", "$Pause|$Yolo")
    [IO.File]::Move("$request.tmp", $request)
    exit 0
}
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$first = 'a' * 32
$second = 'b' * 32
$adviceDeleted = Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'advice.deleted'
$expectedProject = Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'Исходный проект [QA]'
$advice = @{ ok=$true; cards=@() }
if ($ProjectDirectory -and [IO.Path]::GetFileName($ProjectDirectory) -eq [IO.Path]::GetFileName($expectedProject)) {
    $deleted = if (Test-Path -LiteralPath $adviceDeleted) { @(Get-Content -LiteralPath $adviceDeleted) } else { @() }
    if ($Action -eq 'DeleteStudyAdvice') {
        if ($AdviceId -notin $first,$second,'all') { exit 3 }
        Add-Content -LiteralPath $adviceDeleted -Value $AdviceId
        $deleted = @($deleted) + $AdviceId
    }
    if ('all' -notin $deleted -and $first -notin $deleted) {
        $advice.cards += @{id=$first;created='2026-12-13T12:13:00Z';goal='Первый совет';value='Возможная ценность';alternative='Компромисс QA';next='Проверка QA'}
    }
    if ('all' -notin $deleted -and $second -notin $deleted) {
        $advice.cards += @{id=$second;created='2026-12-13T10:00:00Z'
            goal='Второй совет. Упростить повторную проверку сборки после изменения параметров, уделив внимание базовым ограничениям и совместимости компонентов.'
            value='До следующего прогона можно проверить зависимости по карте проекта и подготовить данные для повторяемой проверки.'
            alternative='Начать с небольшого образца. Такой подход быстрее обнаружит ошибки сценария, но не покрывает сложные сборки.'
            next='Выбрать две сборки с разными ограничениями и заранее описать ожидаемый результат.'}
    }
} elseif ($Action -eq 'DeleteStudyAdvice') { exit 4 }
if ($Action -eq 'DeleteStudyAdvice') { $advice | ConvertTo-Json -Depth 5 -Compress; exit 0 }
if ($Action -ne 'Skills') { exit 2 }
$requests = Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'skills.requests'
$count = if (Test-Path -LiteralPath $requests) { @(Get-Content -LiteralPath $requests).Count } else { 0 }
Add-Content -LiteralPath $requests -Value $Days
$skills = @(
    @{id='assembly'; name='assembly'; title='Assembly check'; category='Inventor'; scope='portable'; scripts=@('scripts/check-assembly.ps1'); instruction_chars=4591
        card=@{title='Проверка сборки';when='После изменения детали';action='Сопоставляет ограничения';result='Список отклонений';idea='Добавить второй образец'}
        description='Проверка посадки.'; steps='Проверьте пересечения в сборке.'}
    @{id='layers'; title='Review the drawing layers'; category='AutoCAD'; display_category='Чертежи AutoCAD'; scope='project'
        project_id='abcdef012345'; scripts=@(); card=@{title='Проверка слоёв чертежа';action='Сопоставляет оформление с образцом'}
        description='Review the layers.'; steps='Compare with the project template.'}
    @{id='unknown'; title='Review the fixture'; category='AutoCAD'; scope='project'; scripts=@(); description='An unbound example.'; steps='Inspect the fixture.'}
)
if (Test-Path -LiteralPath (Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'study.request')) {
    $skills[0].steps += ' Проверено при изучении проекта.'
}
$status = if ($Days -eq 30) { 'unknown' } else { 'included' }
$cost = if ($status -eq 'unknown') { $null } else { 0 }
if ($count -ge 2) {
    $skills += @{id='export'; title='Export STEP'; category='Inventor'; scope='portable'; description='Export a model.'; steps='Check the target version.'}
    $status = 'actual'
}
if ($count -ge 3) {
    $skills += @{id='report'; title='Write the report'; category='Inventor'; scope='portable'; description='Summarize the check.'; steps='Include verified changes.'}
}
if (Test-Path -LiteralPath (Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'library.request')) {
    $skills += @{id='library-review'; title='Подбор навыка'; category='Inventor'; scope='portable'; card=@{title='Подбор навыка';action='Находит подходящий сценарий'}}
}
$progress = @{status='available'; source='map'; modules=@(
    @{id='module-a'; title='Модуль А'; status='confirmed'}
    @{id='module-b'; title='Модуль Б'; status='blocked'}
    @{id='module-c'; title='Модуль В'; status='reviewed'}
)}
$history = @{status='available';sessions=@(
    @{started_utc='2026-12-13T12:13:00Z'; file_reads=13; git_status_reads=1
        skill_reads=@(@{title='Проверка сборки';after_write=$true;supporting_file=$false})
        writes=@(@{title='Проверка сборки';action='created'})
        files_changed=0;checks_since_edit=@('javascript-syntax');failed_checks=@();unconfirmed_checks=@()
        checks=@(@{kind='javascript-syntax';count=2})}
    @{started_utc='2026-12-10T10:13:00Z'; checks=@(@{kind='test';count=1})}
)}
@{skills=$skills;project_id='abcdef012345';project_names=@{abcdef012345='Проект QA'};usage=@{days=$Days;input_tokens=280;output_tokens=20;cache_read_tokens=0;cache_write_tokens=$null;cost_usd=$cost;cost_status=$status};
    history=$history;study_progress=$progress;advice=$advice} | ConvertTo-Json -Depth 8 -Compress
'@
    [IO.File]::WriteAllText((Join-Path $testRoot 'setup.ps1'), $setupFixture, [Text.UTF8Encoding]::new($true))
    @'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$requests = Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'prepare.requests'
$number = if (Test-Path -LiteralPath $requests) { @(Get-Content -LiteralPath $requests).Count } else { 0 }
Add-Content -LiteralPath $requests -Value 'start'
Start-Sleep -Milliseconds 500
[Console]::Error.WriteLine('stderr-canary')
$result = @{ok=$true;ready=$false;message='fixture output';provider='openai-codex';checks=@()}
switch ($number) {
    { $_ -in 0, 1 } { $result.state='needs_auth'; $result.nextAction='Connect' }
    2 { $result.state='needs_model'; $result.nextAction='Model' }
    3 { $result.state='sync_pending'; $result.nextAction='Sync'; $result.checks=@(@{id='github_auth';status='pending';message='GitHub authentication pending'}) }
    4 { $result.state='ready'; $result.nextAction='None'; $result.ready=$true }
    default { exit 8 }
}
$result | ConvertTo-Json -Compress -Depth 4
'@ | Set-Content -LiteralPath (Join-Path $testRoot 'prepare.ps1') -Encoding UTF8
    Copy-Item -LiteralPath (Join-Path $env:SystemRoot 'System32\where.exe') -Destination $fixtureHermes

    $engine = if ($PSVersionTable.PSEdition -eq 'Core') { Join-Path $PSHOME 'pwsh.exe' } else { Join-Path $PSHOME 'powershell.exe' }
    if (!(Test-Path -LiteralPath $engine -PathType Leaf)) { throw "PowerShell executable not found: $engine" }
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $engine
    $startInfo.Arguments = '-STA -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}"' -f $scriptPath
    $startInfo.WorkingDirectory = $testRoot
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.EnvironmentVariables.Remove('LOCALAPPDATA')
    $startInfo.EnvironmentVariables.Remove('TIIT_STUDY_COMMENT')
    $startInfo.EnvironmentVariables['USERPROFILE'] = $fakeHome
    $startInfo.EnvironmentVariables['HOME'] = $fakeHome
    $startInfo.EnvironmentVariables['HERMES_HOME'] = $fakeHome
    $startInfo.EnvironmentVariables['HERMES_TIIT_PANEL_TEST_EXCEPTION_LOG'] = $logPath
    $startInfo.EnvironmentVariables['HERMES_TIIT_PANEL_TEST_ROOT'] = $testRoot
    if ($PreviewDirectory) {
        [void][IO.Directory]::CreateDirectory($PreviewDirectory)
        $startInfo.EnvironmentVariables['HERMES_TIIT_PANEL_TEST_PREVIEW'] = [IO.Path]::GetFullPath($PreviewDirectory)
    }
    $startInfo.EnvironmentVariables['HERMES_TIIT_PANEL_TEST_EXPECTED_LOCALAPPDATA'] = $localData
    $startInfo.EnvironmentVariables['HERMES_TIIT_PANEL_TEST_EXPECTED_HERMES'] = $fixtureHermes
    $startInfo.EnvironmentVariables['PATH'] = Join-Path $env:SystemRoot 'System32'
    $process = [Diagnostics.Process]::Start($startInfo)
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    $exitTimeoutSeconds = 180
    $forcedClose = !$process.WaitForExit($exitTimeoutSeconds * 1000)
    if ($forcedClose) { $process.Kill() }
    [void][Threading.Tasks.Task]::WaitAll(@($stdoutTask, $stderrTask), 5000)
    $stdout = if ($stdoutTask.Status -eq 'RanToCompletion') { $stdoutTask.Result } else { 'stdout stream still open or failed' }
    $stderr = if ($stderrTask.Status -eq 'RanToCompletion') { $stderrTask.Result } else { 'stderr stream still open or failed' }
    if ($forcedClose -or $process.ExitCode -ne 0 -or (Test-Path -LiteralPath $logPath -PathType Leaf)) {
        $markers = @('update.started', 'experience.started') | ForEach-Object {
            "$_=$(Test-Path -LiteralPath (Join-Path $testRoot $_) -PathType Leaf)"
        }
        $exceptionText = if (Test-Path -LiteralPath $logPath -PathType Leaf) { Get-Content -LiteralPath $logPath -Raw -Encoding UTF8 } else { 'none' }
        $progressPath = Join-Path $testRoot 'panel.progress'
        $progress = if (Test-Path -LiteralPath $progressPath -PathType Leaf) { Get-Content -LiteralPath $progressPath -Raw -Encoding UTF8 } else { 'panel was never shown' }
        $outcome = if ($forcedClose) { "Panel did not close within $exitTimeoutSeconds seconds" } else { "Panel exit code $($process.ExitCode)" }
        throw ("{0}. Markers: {1}. Progress: {2}. ThreadException: {3}. stdout: {4}. stderr: {5}" -f
            $outcome, ($markers -join ', '), $progress, $exceptionText, $stdout, $stderr)
    }
    foreach ($child in @('update', 'experience')) {
        $marker = Join-Path $testRoot ($child + '.started')
        Assert-True (Test-Path -LiteralPath $marker -PathType Leaf) "The startup UI did not launch the synthetic $child child process."
        $actualLocalData = [IO.File]::ReadAllText($marker)
        Assert-True ([string]::Equals($actualLocalData, $localData, [StringComparison]::OrdinalIgnoreCase)) "The $child child process did not receive the recovered LOCALAPPDATA. Expected '$localData'; actual '$actualLocalData'."
    }
    Assert-True (Test-Path -LiteralPath (Join-Path $testRoot 'skills.checked') -PathType Leaf) 'The skill catalogue never completed its checks.'
    $requestSequence = @(Get-Content -LiteralPath (Join-Path $testRoot 'skills.requests') | Select-Object -First 4) -join ','
    Assert-True ($requestSequence -eq '30,7,7,7') "Unexpected catalogue request sequence: $requestSequence"
    Assert-True (@([IO.File]::ReadAllLines((Join-Path $testRoot 'work.requests'))).Count -eq 2) 'The two explicit chat requests were not preserved.'
    Write-Output "Panel startup, branding, daily chat, preparation, accounts, tool settings and the skill catalogue passed with $($PSVersionTable.PSVersion) and LOCALAPPDATA unset."
} finally {
    if ($process -and !$process.HasExited) { $process.Kill() }
    if (Test-Path -LiteralPath $testRoot -PathType Container) {
        $tempRoot = [IO.Path]::GetFullPath($env:TEMP).TrimEnd('\') + '\'
        $resolvedTestRoot = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $testRoot).Path)
        if (!$resolvedTestRoot.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Refusing to remove a test directory outside TEMP: $resolvedTestRoot"
        }
        for ($attempt = 1; $attempt -le 12; $attempt++) {
            try { Remove-Item -LiteralPath $resolvedTestRoot -Recurse -Force -ErrorAction Stop; break }
            catch [IO.IOException] {
                if ($attempt -eq 12) { Write-Warning 'The isolated panel fixture is still held by a child process.'; break }
                Start-Sleep -Milliseconds 250
            }
        }
    }
}
