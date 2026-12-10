#requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$testRoot = Join-Path $env:TEMP ('hermes-tiit-panel-startup ' + [guid]::NewGuid().ToString('N') + ' Ж')
$localData = Join-Path $testRoot 'isolated local app data'
$fakeHome = Join-Path $testRoot 'fake user home'
$fakeBin = Join-Path $testRoot 'fake bin'
$logPath = Join-Path $testRoot 'thread-exception.log'
$scriptPath = Join-Path $testRoot 'panel isolated.ps1'
$process = $null

function Assert-True([bool]$Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}

try {
    foreach ($directory in @($testRoot, $localData, $fakeHome, $fakeBin)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    $source = [IO.File]::ReadAllText((Join-Path $repoRoot 'panel.ps1'), [Text.Encoding]::UTF8)
    $specialFolder = '[Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)'
    $isolatedFallback = "'{0}'" -f $localData.Replace("'", "''")
    if (!$source.Contains($specialFolder)) { throw 'Panel fallback expression changed; update the isolated test shim.' }
    $source = $source.Replace($specialFolder, $isolatedFallback)
    $source = $source.Replace("`$ErrorActionPreference = 'Stop'", "`$ErrorActionPreference = 'Stop'`r`nif (`$env:LOCALAPPDATA) { throw 'LOCALAPPDATA was not cleared in the isolated child.' }")

    $threadHandler = @'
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
$smokeState = @{ StartedAt = [DateTime]::UtcNow; Stage = 0 }
$smokeWatch = New-Object System.Windows.Forms.Timer
$smokeWatch.Interval = 100
$smokeWatch.Add_Tick({
    if (([DateTime]::UtcNow - $smokeState.StartedAt).TotalSeconds -ge 18) {
        $smokeWatch.Stop()
        $form.Close()
        return
    }
    if ($smokeState.Stage -eq 0) {
        $experienceStarted = Test-Path -LiteralPath (Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'experience.started')
        if ($experienceStarted -and !$updateState.Running) {
            Set-PanelPage 'Skills'
            $smokeState.Stage = 1
        }
        return
    }
    if (!$skillCatalogState.Loaded -or $skillCatalogState.Process) { return }
    if ($smokeState.Stage -eq 1) {
        if ($skillList -isnot [System.Windows.Forms.TreeView] -or $skillList.Nodes.Count -ne 2) {
            throw 'The catalogue did not render two category branches in a TreeView.'
        }
        $skillCategory.SelectedItem = 'Inventor'
        if ($skillList.Nodes.Count -ne 1 -or $skillList.SelectedNode.Tag.id -ne 'assembly' -or
            $skillSteps.Text -notmatch 'Check interference' -or !$skillSteps.ReadOnly -or $skillSteps.ScrollBars -ne 'Vertical') {
            throw 'The category filter or selected read-only details did not render.'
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
            $skillList.Nodes[0].Nodes.Count -ne 2 -or $skillUsageCost.Text -notmatch '0[.,]00 USD') {
            throw 'Refresh did not show the new skill and preserve the filter, selection and measured zero.'
        }
        $skillCatalogState.RefreshAfter = [DateTime]::MinValue
        $smokeState.Stage = 4
        return
    }
    if ($skillList.Nodes[0].Nodes.Count -ne 3) { return }
    if ($skillCategory.SelectedItem -ne 'Inventor' -or $skillList.SelectedNode.Tag.id -ne 'assembly') {
        throw 'Scheduled refresh did not preserve the filter and selection.'
    }
    [IO.File]::WriteAllText((Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'skills.checked'), 'pass')
    $smokeWatch.Stop()
    $form.Close()
})
$smokeWatch.Start()
'@
    $source = $source.Insert($showIndex, $catalogSmoke + "`r`n    ")
    [IO.File]::WriteAllText($scriptPath, $source, [Text.UTF8Encoding]::new($true))
    Copy-Item -LiteralPath (Join-Path $repoRoot 'panel-skills.ps1') -Destination $testRoot

    @'
param([string]$Section = 'All')
'SUMMARY','Login: synthetic','Memory: synthetic','Tools: synthetic','MCP: synthetic','Paths: synthetic'
'@ | Set-Content -LiteralPath (Join-Path $testRoot 'status.ps1') -Encoding UTF8
    @'
if ($env:LOCALAPPDATA -ne $env:HERMES_TIIT_PANEL_TEST_EXPECTED_LOCALAPPDATA) {
    [ordered]@{ok=$false;message='update LOCALAPPDATA mismatch'} | ConvertTo-Json -Compress
    exit 2
}
[IO.File]::WriteAllText((Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'update.started'), $env:LOCALAPPDATA)
[ordered]@{ok=$true;message='synthetic update'} | ConvertTo-Json -Compress
'@ | Set-Content -LiteralPath (Join-Path $testRoot 'update.ps1') -Encoding UTF8
    @'
if ($env:LOCALAPPDATA -ne $env:HERMES_TIIT_PANEL_TEST_EXPECTED_LOCALAPPDATA) {
    [ordered]@{ok=$false;message='experience LOCALAPPDATA mismatch'} | ConvertTo-Json -Compress
    exit 2
}
[IO.File]::WriteAllText((Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'experience.started'), $env:LOCALAPPDATA)
[ordered]@{ok=$true;message='synthetic experience'} | ConvertTo-Json -Compress
'@ | Set-Content -LiteralPath (Join-Path $testRoot 'experience.ps1') -Encoding UTF8
    $setupFixture = @'
param([string]$Action, [int]$Days)
if ($Action -ne 'Skills') { exit 2 }
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$requests = Join-Path $env:HERMES_TIIT_PANEL_TEST_ROOT 'skills.requests'
$count = if (Test-Path -LiteralPath $requests) { @(Get-Content -LiteralPath $requests).Count } else { 0 }
Add-Content -LiteralPath $requests -Value $Days
$skills = @(
    @{id='assembly'; title='Check the assembly'; category='Inventor'; scope='portable'; description='Review the fit.'; steps='Check interference in the assembly.'}
    @{id='layers'; title='Review the drawing layers'; category='AutoCAD'; scope='project'; description='Review the layers.'; steps='Compare with the project template.'}
)
$status = if ($Days -eq 30) { 'unknown' } else { 'included' }
$cost = if ($status -eq 'unknown') { $null } else { 0 }
if ($count -ge 2) {
    $skills += @{id='export'; title='Export STEP'; category='Inventor'; scope='portable'; description='Export a model.'; steps='Check the target version.'}
    $status = 'actual'
}
if ($count -ge 3) {
    $skills += @{id='report'; title='Write the report'; category='Inventor'; scope='portable'; description='Summarize the check.'; steps='Include verified changes.'}
}
@{skills=$skills;usage=@{days=$Days;input_tokens=280;output_tokens=20;cache_read_tokens=0;cache_write_tokens=$null;cost_usd=$cost;cost_status=$status}} |
    ConvertTo-Json -Depth 4 -Compress
'@
    [IO.File]::WriteAllText((Join-Path $testRoot 'setup.ps1'), $setupFixture, [Text.UTF8Encoding]::new($true))
    [IO.File]::WriteAllText((Join-Path $fakeBin 'hermes.cmd'), "@echo off`r`necho synthetic hermes`r`nexit /b 0`r`n", [Text.Encoding]::ASCII)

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
    $startInfo.EnvironmentVariables['USERPROFILE'] = $fakeHome
    $startInfo.EnvironmentVariables['HOME'] = $fakeHome
    $startInfo.EnvironmentVariables['HERMES_TIIT_PANEL_TEST_EXCEPTION_LOG'] = $logPath
    $startInfo.EnvironmentVariables['HERMES_TIIT_PANEL_TEST_ROOT'] = $testRoot
    $startInfo.EnvironmentVariables['HERMES_TIIT_PANEL_TEST_EXPECTED_LOCALAPPDATA'] = $localData
    $startInfo.EnvironmentVariables['PATH'] = $fakeBin + ';' + $env:PATH
    $process = [Diagnostics.Process]::Start($startInfo)
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    if (!$process.WaitForExit(20000)) {
        $markers = @('update.started', 'experience.started') | ForEach-Object {
            "$_=$(Test-Path -LiteralPath (Join-Path $testRoot $_) -PathType Leaf)"
        }
        $exceptionText = if (Test-Path -LiteralPath $logPath -PathType Leaf) { Get-Content -LiteralPath $logPath -Raw } else { 'none' }
        $process.Kill()
        throw ("The isolated WinForms panel did not close within 20 seconds. Markers: {0}. ThreadException: {1}. stderr: {2}" -f ($markers -join ', '), $exceptionText, $stderrTask.Result)
    }
    [Threading.Tasks.Task]::WaitAll(@($stdoutTask, $stderrTask), 5000) | Out-Null
    Assert-True ($process.ExitCode -eq 0) ("Panel exited with {0}. stdout: {1} stderr: {2}" -f $process.ExitCode, $stdoutTask.Result, $stderrTask.Result)
    if (Test-Path -LiteralPath $logPath -PathType Leaf) {
        throw ('WinForms ThreadException: ' + (Get-Content -LiteralPath $logPath -Raw))
    }
    foreach ($child in @('update', 'experience')) {
        $marker = Join-Path $testRoot ($child + '.started')
        Assert-True (Test-Path -LiteralPath $marker -PathType Leaf) "The startup UI did not launch the synthetic $child child process."
        $actualLocalData = [IO.File]::ReadAllText($marker)
        Assert-True ([string]::Equals($actualLocalData, $localData, [StringComparison]::OrdinalIgnoreCase)) "The $child child process did not receive the recovered LOCALAPPDATA. Expected '$localData'; actual '$actualLocalData'."
    }
    Assert-True (Test-Path -LiteralPath (Join-Path $testRoot 'skills.checked') -PathType Leaf) 'The skill catalogue never completed its checks.'
    Write-Output "Panel startup and skill catalogue passed with $($PSVersionTable.PSVersion) and LOCALAPPDATA unset."
} finally {
    if ($process -and !$process.HasExited) { $process.Kill() }
    if (Test-Path -LiteralPath $testRoot -PathType Container) {
        $tempRoot = [IO.Path]::GetFullPath($env:TEMP).TrimEnd('\') + '\'
        $resolvedTestRoot = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $testRoot).Path)
        if (!$resolvedTestRoot.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Refusing to remove a test directory outside TEMP: $resolvedTestRoot"
        }
        Remove-Item -LiteralPath $resolvedTestRoot -Recurse -Force
    }
}
