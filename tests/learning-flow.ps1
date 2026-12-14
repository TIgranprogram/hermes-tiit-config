#requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $repoRoot 'prepare.ps1')
. (Join-Path $repoRoot 'runtime.ps1')
$temporaryRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
$testRoot = Join-Path $temporaryRoot ('hermes-tiit-learning-' + [guid]::NewGuid().ToString('N'))
$distribution = Join-Path $testRoot 'fixture distribution'
$fakeBin = Join-Path $testRoot 'fixture bin'
$project = Join-Path $testRoot 'fixture проект с пробелами'
$studyProject = Join-Path $testRoot 'fixture проект [с пробелами]'
$engine = (Get-Process -Id $PID).Path
$utf8 = [Text.UTF8Encoding]::new($true)
$python = (Get-TiitSystemPythonCandidates | Select-Object -First 1).Executable
if (!$python) { $python = Get-TiitHermesPython (Get-TiitHermesInstallDirectory) }
if (!$python) { throw 'A Python runtime is required for the isolated learning fixture.' }
$fixturePath = "$fakeBin;$(Split-Path -Parent $python);$env:PATH"

function Assert-True([bool]$Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}

function Assert-UncStudyTransport {
    $tokens = $null
    $parseErrors = $null
    $setupAst = [System.Management.Automation.Language.Parser]::ParseFile(
        (Join-Path $repoRoot 'setup.ps1'), [ref]$tokens, [ref]$parseErrors)
    Assert-True ($parseErrors.Count -eq 0) 'Could not parse setup.ps1 for the isolated UNC fixture.'
    $resolver = $setupAst.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -eq 'Resolve-TiitStudyDirectory'
    }, $true)
    Assert-True ($null -ne $resolver) 'Could not find the study directory resolver.'
    . ([scriptblock]::Create($resolver.Extent.Text))

    $unc = '\\fixture-host\Проект [файлы] & документы\'
    function Get-Item {
        param([string]$LiteralPath, [switch]$Force, [string]$ErrorAction)
        Assert-True ($LiteralPath -ceq $unc -and $Force -and $ErrorAction -eq 'Stop') 'Unexpected folder lookup.'
        [pscustomobject]@{ PSProvider = @{ Name = 'FileSystem' }; PSIsContainer = $true; FullName = $unc }
    }
    function Get-ChildItem {
        param([string]$LiteralPath, [switch]$Force, [string]$ErrorAction)
        Assert-True ($LiteralPath -ceq $unc -and $Force -and $ErrorAction -eq 'Stop') 'Unexpected folder enumeration.'
        'README.md'
    }

    $resolved = Resolve-TiitStudyDirectory $unc
    $argvProbe = 'import sys; print(sys.argv[1].encode().hex())'
    $native = & $python -I -B -c $argvProbe $resolved
    $expected = ([BitConverter]::ToString([Text.Encoding]::UTF8.GetBytes($unc.TrimEnd('\')))).Replace('-', '').ToLowerInvariant()
    Assert-True ($LASTEXITCODE -eq 0 -and $native -ceq $expected) 'The selected UNC path was changed before reaching Python.'
    $runtimeResult = Invoke-TiitRuntimeProcess $python @('-I', '-B', '-c', $argvProbe, $unc)
    $raw = ([BitConverter]::ToString([Text.Encoding]::UTF8.GetBytes($unc))).Replace('-', '').ToLowerInvariant()
    Assert-True ($runtimeResult.ExitCode -eq 0 -and $runtimeResult.Stdout.Trim() -ceq $raw) 'runtime.ps1 changed the UNC path.'
}

Assert-UncStudyTransport

function Invoke-ChatFixture([string]$Mode, [string]$ProviderId = 'openai-codex', [string]$Action = 'Chat',
    [switch]$ReuseProfile, [switch]$Yolo) {
    $state = Join-Path $testRoot $Mode
    $profile = Join-Path $state 'profile'
    $workspace = if ($Action -eq 'StudyProject') { $studyProject } else { $project }
    [IO.File]::WriteAllText((Join-Path $workspace 'README.md'), 'Synthetic project fixture', $utf8)
    $skills = Join-Path $profile 'skills'
    $local = Join-Path $skills 'local-fixture'
    if ($ReuseProfile) {
        foreach ($marker in 'before-chat.started', 'after-chat.queued', 'chat-start.json', 'chat-completed', 'hermes-trace', 'hermes-errors') {
            $markerPath = Join-Path $state $marker
            if (Test-Path -LiteralPath $markerPath) { Remove-Item -LiteralPath $markerPath }
        }
    } else {
        foreach ($directory in @($state, $profile, $skills, $local)) {
            New-Item -ItemType Directory -Path $directory -Force | Out-Null
        }
        [IO.File]::WriteAllText((Join-Path $profile 'distribution.yaml'), 'name: tiit')
        [IO.File]::WriteAllText((Join-Path $local 'SKILL.md'), "---`nname: local-fixture`ntitle: Проверка макета`ndescription: Проверка единиц`nscope: portable`n---`n## Действия`n`n- Сверить единицы измерения", $utf8)
        [IO.File]::WriteAllText((Join-Path $skills '.usage.json'), '{"local-fixture":{"created_by":"agent"}}')
    }

    $startInfo = New-Object Diagnostics.ProcessStartInfo
    $startInfo.FileName = $engine
    if ($Action -in 'StudyProject', 'AuditSkills', 'LibraryChat') {
        $startInfo.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Action {1} -ProjectDirectory "{2}" -Provider {3} -ModelId fixture-model -Yolo' -f (Join-Path $distribution 'setup.ps1'), $Action, $workspace, $ProviderId
    } else {
        $startInfo.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Action Chat -Provider {1} -ModelId fixture-model' -f (Join-Path $distribution 'setup.ps1'), $ProviderId
        if ($Yolo) { $startInfo.Arguments += ' -Yolo' }
    }
    $startInfo.WorkingDirectory = $workspace
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.EnvironmentVariables['PATH'] = $fixturePath
    $startInfo.EnvironmentVariables['TEMP'] = $state
    $startInfo.EnvironmentVariables['TMP'] = $state
    $startInfo.EnvironmentVariables['LOCALAPPDATA'] = $state
    $startInfo.EnvironmentVariables['HERMES_YOLO_MODE'] = '1'
    if ($Action -eq 'LibraryChat') { $startInfo.EnvironmentVariables['TIIT_LEARNING_OFF'] = 'fixture-inherited' }
    $startInfo.EnvironmentVariables['TIIT_LEARNING_TEST_ENGINE'] = $engine
    $startInfo.EnvironmentVariables['TIIT_LEARNING_TEST_DISTRIBUTION'] = $distribution
    $startInfo.EnvironmentVariables['TIIT_LEARNING_TEST_STATE'] = $state
    $startInfo.EnvironmentVariables['TIIT_LEARNING_TEST_MODE'] = $Mode
    $startInfo.EnvironmentVariables['TIIT_LEARNING_TEST_PROVIDER'] = $ProviderId
    $studyComment = "Проверь `"путь`" и строки`nфайл: a&b"
    $startInfo.EnvironmentVariables['TIIT_STUDY_COMMENT'] = $studyComment
    if ($Action -eq 'StudyProject') {
        $startInfo.EnvironmentVariables['TIIT_LEARNING_TEST_PROJECT_ID'] = & $python -I -B -X utf8 (Join-Path $distribution 'skill-catalog.py') --project-id-only --project-directory $workspace
    }
    $process = [Diagnostics.Process]::Start($startInfo)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (!$process.WaitForExit(25000)) {
            $process.Kill()
            throw "$Mode chat fixture exceeded 25 seconds."
        }
        $trace = foreach ($name in 'hermes-trace', 'hermes-errors') {
            $tracePath = Join-Path $state $name
            if (Test-Path -LiteralPath $tracePath) { [IO.File]::ReadAllText($tracePath) }
        }
        $expectedExit = if ($Mode -eq 'study-incomplete') { 2 } else { 0 }
        Assert-True ($process.ExitCode -eq $expectedExit) ("$Mode chat failed ({0}): {1} {2}`n{3}" -f $process.ExitCode, $stdout.Result, $stderr.Result, ($trace -join "`n"))
    } finally {
        $process.Dispose()
    }
    $snapshotPath = Join-Path $state 'chat-start.json'
    $expectSync = $Action -ne 'AuditSkills'
    $expectBefore = $Action -in 'Chat', 'StudyProject'
    Assert-True ((Test-Path -LiteralPath (Join-Path $state 'before-chat.started') -PathType Leaf) -eq $expectBefore) "${Mode}: unexpected startup sync state."
    Assert-True (Test-Path -LiteralPath $snapshotPath -PathType Leaf) "${Mode}: Hermes did not start."
    $snapshot = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($snapshotPath))
    Assert-True ($snapshot.local -and $snapshot.requested -eq $expectBefore -and $snapshot.correctFolder -and $snapshot.correctModel) "${Mode}: local profile, startup sync request, workspace or model did not reach Hermes. $($snapshot | ConvertTo-Json -Compress)"
    Assert-True ($snapshot.correctStudy -and $snapshot.oneShot -eq ($Action -eq 'StudyProject') -and $snapshot.yolo -eq [bool]$Yolo) "${Mode}: unexpected prompt transport or chat flags."
    if ($Action -eq 'Chat') {
        Assert-True ($snapshot.yoloEnvironment -ceq '0') "${Mode}: chat without -Yolo inherited the caller's approval bypass."
    }
    Assert-True ($snapshot.imported -eq ($expectBefore -and $Mode -ne 'offline')) "${Mode}: skill visibility at Hermes startup did not match sync outcome."
    if ($Mode -eq 'repeat-chat') {
        $expectedPrevious = if ($ReuseProfile) { 'Ambiguity check saved in a prior session' } else { '' }
        Assert-True ($snapshot.previousSession -ceq $expectedPrevious) "${Mode}: unexpected persisted skill contents at the next launch."
    }
    if ($snapshot.queryPath) {
        Assert-True (!(Test-Path -LiteralPath $snapshot.queryPath)) "${Mode}: rendered query-file remained after Hermes exited."
    }
    if ($Action -eq 'StudyProject') {
        $studyCommentPath = Join-Path $state 'study-comment-received'
        Assert-True ((Test-Path -LiteralPath $studyCommentPath) -and [IO.File]::ReadAllText($studyCommentPath) -ceq $studyComment) 'StudyProject did not pass the exact comment to its helper.'
        $projectId = $startInfo.EnvironmentVariables['TIIT_LEARNING_TEST_PROJECT_ID']
        $status = & $python -I -B -X utf8 (Join-Path $distribution 'project-study.py') --status --profile $profile --project-directory $workspace --project-id $projectId
        $progress = ConvertFrom-Json -InputObject ($status -join '')
        $expected = if ($Mode -eq 'study-incomplete') { 'incomplete' } else { 'confirmed' }
        Assert-True ($progress.modules.Count -eq 1 -and $progress.modules[0].status -eq $expected) "${Mode}: unexpected study progress."
    }
    Assert-True (!$snapshot.commentLeaked) "${Mode}: study comment leaked to Hermes."
    if (!$expectSync) {
        Assert-True (!(Test-Path -LiteralPath (Join-Path $state 'sync-called'))) 'Audit tried to sync the library.'
        Assert-True (!(Test-Path -LiteralPath ([IO.Path]::GetDirectoryName($snapshot.queryPath)))) 'Audit workspace remained after Hermes exited.'
        return
    }

    $queued = Join-Path $state 'after-chat.queued'
    $wait = [Diagnostics.Stopwatch]::StartNew()
    while (!(Test-Path -LiteralPath $queued -PathType Leaf) -and $wait.Elapsed.TotalSeconds -lt 8) {
        Start-Sleep -Milliseconds 50
    }
    Assert-True (Test-Path -LiteralPath $queued -PathType Leaf) "${Mode}: no post-exit sync request."
    $queue = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($queued))
    Assert-True ($queue.order -eq 'after Hermes') "${Mode}: post-exit sync was requested before Hermes completed."
    if ($Action -eq 'LibraryChat') {
        Assert-True ($queue.learningOff -ceq 'fixture-inherited' -and $queue.yolo -ceq '1') 'Library chat flags leaked into post-exit sync.'
    }
    if ($Action -eq 'Chat') {
        Assert-True ($queue.yolo -ceq '1') 'Chat approval settings leaked into post-exit sync.'
    }
    # The detached process still holds its working directory until it exits,
    # even after publishing the marker used for the ordering assertion.
    $worker = Get-Process -Id $queue.process -ErrorAction SilentlyContinue
    if ($worker) {
        try {
            Assert-True ($worker.WaitForExit(8000)) "${Mode}: fixture sync worker did not exit."
        } finally {
            $worker.Dispose()
        }
    }
}

function Invoke-StudyInputFailure([string]$Name, [string]$ProjectDirectory, [string]$ExpectedError) {
    $state = Join-Path $testRoot $Name
    [void][IO.Directory]::CreateDirectory($state)
    $startInfo = New-Object Diagnostics.ProcessStartInfo
    $startInfo.FileName = $engine
    $startInfo.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Action StudyProject -ProjectDirectory "{1}"' -f (Join-Path $distribution 'setup.ps1'), $ProjectDirectory
    $startInfo.WorkingDirectory = $project
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.EnvironmentVariables['PATH'] = "$fakeBin;$env:PATH"
    $startInfo.EnvironmentVariables['TIIT_LEARNING_TEST_ENGINE'] = $engine
    $startInfo.EnvironmentVariables['TIIT_LEARNING_TEST_DISTRIBUTION'] = $distribution
    $startInfo.EnvironmentVariables['TIIT_LEARNING_TEST_STATE'] = $state
    $startInfo.EnvironmentVariables['TIIT_LEARNING_TEST_MODE'] = $Name
    # setup.ps1 writes both redirected streams in UTF-8 regardless of the parent console code page.
    $startInfo.StandardOutputEncoding = $utf8
    $startInfo.StandardErrorEncoding = $utf8
    $process = [Diagnostics.Process]::Start($startInfo)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (!$process.WaitForExit(15000)) {
            $process.Kill()
            throw "$Name invalid project fixture exceeded 15 seconds."
        }
        Assert-True ($process.ExitCode -eq 1) "$Name returned exit $($process.ExitCode) instead of 1."
        $actualError = $stderr.Result.TrimEnd("`r", "`n")
        Assert-True ($actualError -ceq $ExpectedError) "${Name}: expected '$ExpectedError', got '$actualError'. stdout: $($stdout.Result)"
    } finally { $process.Dispose() }
    Assert-True (!(Test-Path -LiteralPath (Join-Path $state 'unexpected-hermes'))) "$Name invoked Hermes despite an invalid project folder."
    Assert-True (!(Test-Path -LiteralPath (Join-Path $state 'sync-called'))) "$Name invoked sync for an invalid project folder."
    Assert-True (!(Test-Path -LiteralPath (Join-Path $state 'before-chat.started'))) "$Name started sync for an invalid project folder."
    Assert-True (!(Test-Path -LiteralPath (Join-Path $state 'after-chat.queued'))) "$Name queued sync for an invalid project folder."
    Assert-True (!(Test-Path -LiteralPath (Join-Path $state 'chat-start.json'))) "$Name started project analysis for an invalid project folder."
    Assert-True (!(Test-Path -LiteralPath (Join-Path $state 'profile'))) "$Name prepared the profile before rejecting the project folder."
}

function Invoke-AccountFixture([string]$Mode, [string]$Script, [string[]]$Options, [int]$ExpectedCode) {
    $state = Join-Path $testRoot $Mode
    $profile = Join-Path $state 'profile'
    [void][IO.Directory]::CreateDirectory($profile)
    [IO.File]::WriteAllText((Join-Path $profile 'distribution.yaml'), 'name: tiit')
    $environment = @{
        Path = $fixturePath
        LOCALAPPDATA = $state
        TIIT_LEARNING_TEST_ENGINE = $engine
        TIIT_LEARNING_TEST_DISTRIBUTION = $distribution
        TIIT_LEARNING_TEST_STATE = $state
        TIIT_LEARNING_TEST_MODE = $Mode
    }
    $result = Invoke-TiitPrepareScript $engine (Join-Path $distribution $Script) 25 $environment $Options
    Assert-True ($result.Code -eq $ExpectedCode) "$Mode returned exit $($result.Code). $($result.ErrorText)"
    Assert-True (!(Test-Path -LiteralPath (Join-Path $state 'unexpected-hermes'))) "$Mode ran an unexpected Hermes command."
    [pscustomobject]@{ Directory = $state; Text = $result.Text; ErrorText = $result.ErrorText }
}

function Invoke-SkillOpenFixture([string]$Mode, [string]$Action, [string]$Id, [string]$Viewer = '') {
    $state = Join-Path $testRoot $Mode
    $profile = Join-Path $state 'profile'
    $skills = Join-Path $profile 'skills'
    $folder = Join-Path $skills 'workflow\portable-fixture'
    if ($Mode -eq 'skill hidden') { $folder = Join-Path $skills 'project-start' }
    $junction = $null
    if ($Mode -eq 'skill junction') {
        $outside = Join-Path $state 'outside fixture'
        $folder = Join-Path $outside 'portable-fixture'
        [void][IO.Directory]::CreateDirectory($folder)
        [void][IO.Directory]::CreateDirectory($skills)
        $junction = Join-Path $skills 'workflow'
        New-Item -ItemType Junction -Path $junction -Target $outside | Out-Null
    }
    [void][IO.Directory]::CreateDirectory($folder)
    if ($Mode -ne 'skill missing') {
        [IO.File]::WriteAllText((Join-Path $folder 'SKILL.md'), "---`nname: portable-fixture`ndescription: Synthetic fixture`nscope: portable`n---`nInstructions")
    }
    [IO.File]::WriteAllText((Join-Path $folder 'different.py'), 'Fixture code must not be executed.')
    [IO.File]::WriteAllText((Join-Path $skills '.usage.json'), '{"portable-fixture":{"created_by":"agent"}}')
    try {
        $expectedCode = if ($Viewer) { 0 } else { 1 }
        $expectedViewer = if ($Viewer) { Join-Path $state $Viewer }
        foreach ($application in @((Join-Path $state 'System32\notepad.exe'), (Join-Path $state 'Windows\explorer.exe'), $expectedViewer)) {
            if ($application) {
                [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($application))
                [IO.File]::WriteAllText($application, 'No executable code in the isolated viewer fixture.')
            }
        }
        $open = Invoke-AccountFixture $Mode 'setup.ps1' @('-Action', $Action, '-SkillId', $Id) $expectedCode
        $launchFile = Join-Path $state 'skill-viewer.json'
        Assert-True ([string]::IsNullOrWhiteSpace($open.Text)) "$Mode printed private catalog data."
        if (!$Viewer) {
            Assert-True (!(Test-Path -LiteralPath $launchFile)) "$Mode reached a viewer despite refusal."
            Assert-True ($open.ErrorText -ceq 'Не удалось открыть навык. Перечитайте каталог в разделе «Опыт».') "$Mode exposed an unexpected error message."
            return
        }
        $launch = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($launchFile))
        $target = if ($Action -eq 'OpenSkillFile') { Join-Path $folder 'SKILL.md' } else { $folder }
        Assert-True ($launch.viewer -ceq $expectedViewer -and $launch.arguments -ceq ('"' + $target + '"') -and
            $launch.workingDirectory -ceq ([IO.Path]::GetDirectoryName($expectedViewer)) -and !$launch.useShellExecute) "$Mode passed incorrect arguments to the viewer."
    } finally {
        if ($junction) { [IO.Directory]::Delete($junction) }
    }
}

try {
    foreach ($directory in @($testRoot, $distribution, $fakeBin, $project, $studyProject)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    $setupSource = [IO.File]::ReadAllText((Join-Path $repoRoot 'setup.ps1'))
    # Exercise current and all four prior recovery layouts. Extract
    # only snapshot functions, never run installation against the real profile.
    & {
        $snapshotRoot = Join-Path $testRoot 'snapshot-fixture'
        $testProfile = Join-Path $snapshotRoot 'tiit'
        $journal = Join-Path $snapshotRoot '.tiit-update-pending'
        $modulePath = Join-Path $testProfile 'plugins\tiit-learning\check_history.py'
        $probePath = Join-Path $testProfile 'plugins\tiit-learning\max-status.ps1'
        $webPath = Join-Path $testProfile 'plugins\tiit-learning\web_session.py'
        $chatPaths = @('max_chat.py', 'max_files.py' | ForEach-Object { Join-Path $testProfile "plugins\tiit-learning\$_" })
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $modulePath))
        $snapshotScript = Join-Path $snapshotRoot 'snapshot.ps1'
        $start = $setupSource.IndexOf('function Get-TiitUpdatePaths')
        $end = $setupSource.IndexOf('function Update-TiitOwnedProfile')
        [IO.File]::WriteAllText($snapshotScript, $setupSource.Substring($start, $end - $start), $utf8)
        . $snapshotScript
        Assert-True (@(Get-TiitUpdatePaths)[9] -eq 'plugins\tiit-learning\check_history.py') 'Missing history rollback slot.'
        Assert-True (@(Get-TiitUpdatePaths)[10] -eq 'plugins\tiit-learning\max-status.ps1') 'Missing MAX rollback slot.'
        Assert-True (@(Get-TiitUpdatePaths)[11] -eq 'plugins\tiit-learning\web_session.py') 'Missing web session rollback slot.'
        Assert-True (@(Get-TiitUpdatePaths)[12] -eq 'plugins\tiit-learning\max_chat.py') 'Missing MAX chat rollback slot.'
        Assert-True (@(Get-TiitUpdatePaths)[13] -eq 'plugins\tiit-learning\max_files.py') 'Missing MAX files rollback slot.'
        New-TiitUpdateSnapshot $testProfile $journal
        foreach ($path in $chatPaths) { [IO.File]::WriteAllText($path, 'partial install') }
        [IO.File]::WriteAllText($webPath, 'partial install')
        [IO.File]::WriteAllText($modulePath, 'partial install')
        [IO.File]::WriteAllText($probePath, 'partial install')
        Restore-TiitUpdateSnapshot $testProfile $journal
        Assert-True (!(Test-Path -LiteralPath $modulePath)) 'An interrupted installation left an untracked module.'
        Assert-True (!(Test-Path -LiteralPath $probePath)) 'An interrupted installation left the MAX probe.'
        Assert-True (!(Test-Path -LiteralPath $webPath)) 'An interrupted installation left the web adapter.'
        foreach ($path in $chatPaths) {
            Assert-True (!(Test-Path -LiteralPath $path)) 'Interrupted install left a chat module.'
            [IO.File]::WriteAllText($path, 'original module')
        }
        [IO.File]::WriteAllText($modulePath, 'original')
        [IO.File]::WriteAllText($probePath, 'original probe')
        [IO.File]::WriteAllText($webPath, 'original adapter')
        New-TiitUpdateSnapshot $testProfile $journal
        [IO.File]::WriteAllText($webPath, 'replacement')
        foreach ($path in $chatPaths) { [IO.File]::WriteAllText($path, 'replacement') }
        [IO.File]::WriteAllText($modulePath, 'replacement')
        [IO.File]::WriteAllText($probePath, 'replacement')
        Restore-TiitUpdateSnapshot $testProfile $journal
        Assert-True ([IO.File]::ReadAllText($modulePath) -eq 'original') 'An update lost the prior history helper.'
        Assert-True ([IO.File]::ReadAllText($probePath) -eq 'original probe') 'An update lost the prior MAX probe.'
        Assert-True ([IO.File]::ReadAllText($webPath) -eq 'original adapter') 'An update lost the prior web adapter.'
        foreach ($path in $chatPaths) {
            Assert-True ([IO.File]::ReadAllText($path) -eq 'original module') 'An update lost a prior chat module.'
        }
        function ConvertTo-PreChatJournal {
            $snapshot = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText((Join-Path $journal 'receipt.json')))
            $snapshot.layout = 'web-v1'
            $snapshot.files = @($snapshot.files[0..11])
            foreach ($slot in '12', '13') {
                Remove-Item -LiteralPath (Join-Path $journal $slot) -Force
            }
            return $snapshot
        }
        New-TiitUpdateSnapshot $testProfile $journal
        $receiptPath = Join-Path $journal 'receipt.json'
        $receipt = ConvertTo-PreChatJournal
        [IO.File]::WriteAllText($receiptPath, ($receipt | ConvertTo-Json -Compress))
        [IO.File]::WriteAllText($webPath, 'interrupted')
        foreach ($path in $chatPaths) { [IO.File]::WriteAllText($path, 'keep module') }
        Restore-TiitUpdateSnapshot $testProfile $journal
        Assert-True ([IO.File]::ReadAllText($webPath) -eq 'original adapter') 'Web snapshot lost its adapter.'
        foreach ($path in $chatPaths) {
            Assert-True ([IO.File]::ReadAllText($path) -eq 'keep module') 'Web snapshot touched a newer chat module.'
        }
        New-TiitUpdateSnapshot $testProfile $journal
        $receipt = ConvertTo-PreChatJournal
        $receipt.layout = 'max-v1'
        $receipt.files = @($receipt.files[0..10])
        Remove-Item -LiteralPath (Join-Path $journal '11') -Force
        [IO.File]::WriteAllText($receiptPath, ($receipt | ConvertTo-Json -Compress))
        [IO.File]::WriteAllText($probePath, 'interrupted')
        [IO.File]::WriteAllText($webPath, 'keep adapter')
        Restore-TiitUpdateSnapshot $testProfile $journal
        Assert-True ([IO.File]::ReadAllText($probePath) -eq 'original probe' -and [IO.File]::ReadAllText($webPath) -eq 'keep adapter') 'MAX snapshot touched a newer file or lost the MAX probe.'
        New-TiitUpdateSnapshot $testProfile $journal
        $receipt = ConvertTo-PreChatJournal
        $receipt.layout = 'history-v1'
        $receipt.files = @($receipt.files[0..9])
        Remove-Item -LiteralPath (Join-Path $journal '10') -Force
        Remove-Item -LiteralPath (Join-Path $journal '11') -Force
        [IO.File]::WriteAllText($receiptPath, ($receipt | ConvertTo-Json -Compress))
        [IO.File]::WriteAllText($modulePath, 'interrupted')
        [IO.File]::WriteAllText($probePath, 'keep')
        Restore-TiitUpdateSnapshot $testProfile $journal
        Assert-True ([IO.File]::ReadAllText($modulePath) -eq 'original' -and [IO.File]::ReadAllText($probePath) -eq 'keep') 'History snapshot touched a newer file or lost the module.'
        $oldSoul = Join-Path $testProfile 'SOUL.md'
        [IO.File]::WriteAllText($oldSoul, 'old')
        New-TiitUpdateSnapshot $testProfile $journal
        $receiptPath = Join-Path $journal 'receipt.json'
        $receipt = ConvertTo-PreChatJournal
        $receipt.PSObject.Properties.Remove('layout')
        $receipt.files = @($receipt.files[0..8])
        Remove-Item -LiteralPath (Join-Path $journal '9') -Force
        Remove-Item -LiteralPath (Join-Path $journal '10') -Force
        Remove-Item -LiteralPath (Join-Path $journal '11') -Force
        [IO.File]::WriteAllText($receiptPath, ($receipt | ConvertTo-Json -Compress))
        [IO.File]::WriteAllText($oldSoul, 'partial')
        Restore-TiitUpdateSnapshot $testProfile $journal
        Assert-True ([IO.File]::ReadAllText($oldSoul) -eq 'old' -and [IO.File]::ReadAllText($modulePath) -eq 'original') 'Legacy snapshot was not restored safely.'
    }
    $isolationCheck = @'
$fixtureCommand = (Get-Command hermes -CommandType Application | Select-Object -First 1).Source
if ($fixtureCommand -ine (Join-Path (Split-Path -Parent $PSScriptRoot) 'fixture bin\hermes.cmd')) { throw "Fixture Hermes was not selected: $fixtureCommand" }
'@
    $setupSource = $setupSource.Replace('    Initialize-TiitProcessEnvironment', "$isolationCheck`r`n    Initialize-TiitProcessEnvironment")
    $studyLaunch = '& $pythonPath -I -B -X utf8 $studyHelper @studyOptions'
    $studyCapture = @'
if ($env:TIIT_STUDY_COMMENT) { [IO.File]::WriteAllText((Join-Path $env:TIIT_LEARNING_TEST_STATE 'study-comment-received'), $env:TIIT_STUDY_COMMENT) }
& $pythonPath -I -B -X utf8 $studyHelper @studyOptions
'@
    Assert-True ($setupSource.Contains($studyLaunch)) 'The isolated setup cannot intercept the project-study launch.'
    $setupSource = $setupSource.Replace($studyLaunch, $studyCapture.TrimEnd())
    $viewerLaunch = '$viewerProcess = [Diagnostics.Process]::Start($viewerStartInfo)'
    $viewerStub = @'
[IO.File]::WriteAllText((Join-Path $env:TIIT_LEARNING_TEST_STATE 'skill-viewer.json'), (@{
    viewer = $viewerStartInfo.FileName
    arguments = $viewerStartInfo.Arguments
    workingDirectory = $viewerStartInfo.WorkingDirectory
    useShellExecute = $viewerStartInfo.UseShellExecute
} | ConvertTo-Json -Compress))
$viewerProcess = Get-Process -Id $PID -ErrorAction Stop
'@
    Assert-True ($setupSource.Contains($viewerLaunch)) 'The isolated setup cannot intercept the skill viewer.'
    $setupSource = $setupSource.Replace($viewerLaunch, $viewerStub)
    foreach ($directory in 'Windows', 'LocalApplicationData', 'ProgramFiles', 'ProgramFilesX86') {
        $setupSource = $setupSource.Replace("[Environment]::GetFolderPath('$directory')",
            ('(Join-Path $env:TIIT_LEARNING_TEST_STATE ''{0}'')' -f $directory))
    }
    $setupSource = $setupSource.Replace('[Environment]::SystemDirectory', '(Join-Path $env:TIIT_LEARNING_TEST_STATE ''System32'')')
    $catalogRead = '$catalog = ConvertFrom-Json -InputObject $catalogText -ErrorAction Stop'
    $staleCatalog = @'
if ($env:TIIT_LEARNING_TEST_MODE -in 'skill missing', 'skill junction') { $catalog = @{skills = @(@{id = $Id})} }
'@
    Assert-True ($setupSource.Contains($catalogRead)) 'The isolated setup cannot substitute a stale skill catalog.'
    $setupSource = $setupSource.Replace($catalogRead, "$catalogRead`r`n$staleCatalog")
    [IO.File]::WriteAllText((Join-Path $distribution 'setup.ps1'), $setupSource, $utf8)
    Copy-Item -LiteralPath (Join-Path $repoRoot 'runtime.ps1') -Destination $distribution
    Copy-Item -LiteralPath (Join-Path $repoRoot 'status.ps1') -Destination $distribution
    Copy-Item -LiteralPath (Join-Path $repoRoot 'skill-catalog.py') -Destination $distribution
    Copy-Item -LiteralPath (Join-Path $repoRoot 'project-study.py') -Destination $distribution
    Copy-Item -LiteralPath (Join-Path $repoRoot 'study-materials.py') -Destination $distribution
    Copy-Item -LiteralPath (Join-Path $repoRoot 'study-advice.py') -Destination $distribution
    Copy-Item -LiteralPath (Join-Path $repoRoot 'plugins') -Destination $distribution -Recurse
    Copy-Item -LiteralPath (Join-Path $repoRoot 'prompts') -Destination $distribution -Recurse
    @'
param([string]$Action, [string]$Provider, [string]$ProfileDirectory)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$mode = $env:TIIT_LEARNING_TEST_MODE
$state = $env:TIIT_LEARNING_TEST_STATE
if ($Action -ne 'Status' -or $args.Count -or
    ($mode -like 'save-*' -and $ProfileDirectory -ne (Join-Path $state 'profile'))) { exit 3 }
[IO.File]::WriteAllText((Join-Path $state 'account-probe'), "$Action $Provider")
$login = switch ($mode) {
    'save-missing' { 'missing' }
    'status-missing' { 'missing' }
    'save-unknown' { 'unknown' }
    'status-unknown' { 'unknown' }
    default { 'saved' }
}
[Console]::Out.WriteLine((@{provider=$Provider; state=$login; guest=$mode -like '*-guest'} | ConvertTo-Json -Compress))
'@ | Set-Content -LiteralPath (Join-Path $distribution 'accounts.ps1') -Encoding UTF8
    @'
$state = $env:TIIT_LEARNING_TEST_STATE
$profile = Join-Path $state 'profile'
$arguments = @($args)
[IO.File]::AppendAllText((Join-Path $state 'hermes-trace'), (($arguments -join ' ') + "`n"))
if ($env:TIIT_LEARNING_TEST_MODE -in 'study-missing-folder', 'study-empty-folder') {
    [IO.File]::WriteAllText((Join-Path $state 'unexpected-hermes'), 'called')
    exit 2
}
if ($arguments[0] -eq '--version') { 'Hermes Agent isolated fixture'; exit 0 }
if ($arguments[0] -eq 'profile' -and $arguments[1] -eq 'show') {
    "Path: $profile"
    exit 0
}
if ($arguments[0] -eq 'profile' -and $arguments[1] -eq 'info') {
    if ($env:TIIT_LEARNING_TEST_MODE -eq 'skill foreign') { "Source: $state" }
    else { "Source: $env:TIIT_LEARNING_TEST_DISTRIBUTION" }
    exit 0
}
if (($arguments -join ' ') -eq '-p tiit config get model --json') {
    if ($env:TIIT_LEARNING_TEST_MODE -eq 'save-other-provider') { '{"provider":"qwen-oauth","default":"previous-fixture-model"}' }
    else { '""' }
    exit 0
}
if (($arguments | Select-Object -First 4) -join ' ' -eq '-p tiit config set') {
    [IO.File]::WriteAllText((Join-Path $state 'applied-model'), (($arguments | Select-Object -Skip 4) -join ' '))
    exit 0
}
if (($arguments | Select-Object -First 8) -join ' ' -eq '-p tiit auth add openai-codex --type oauth --browser') {
    [IO.File]::WriteAllText((Join-Path $state 'account-label'), [string]$arguments[8])
    exit 0
}
if ($arguments[0] -ne '-p' -or $arguments[1] -ne 'tiit' -or $arguments[2] -ne '--cli') {
    [IO.File]::WriteAllText((Join-Path $state 'unexpected-hermes'), ($arguments -join ' '))
    [Console]::Error.WriteLine('Unexpected Hermes operation in the isolated fixture.')
    exit 2
}
$skills = Join-Path $profile 'skills'
$arguments = @($args)
$inputIndex = [Array]::IndexOf([string[]]$arguments, '--in')
$providerIndex = [Array]::IndexOf([string[]]$arguments, '--provider')
$modelIndex = [Array]::IndexOf([string[]]$arguments, '--model')
$queryIndex = [Array]::IndexOf([string[]]$arguments, '--query-file')
$studyMode = $env:TIIT_LEARNING_TEST_MODE -in 'study-project', 'study-incomplete'
$auditMode = $env:TIIT_LEARNING_TEST_MODE -eq 'audit-skills'
$libraryMode = $env:TIIT_LEARNING_TEST_MODE -eq 'library-chat'
$sessionSkill = Join-Path $skills 'session-fixture/SKILL.md'
$previousSession = if (Test-Path -LiteralPath $sessionSkill -PathType Leaf) { [IO.File]::ReadAllText($sessionSkill) } else { '' }
$promptOkay = !$studyMode -and !$auditMode -and $queryIndex -lt 0
$cwdOkay = $inputIndex -ge 0 -and $inputIndex + 1 -lt $arguments.Count -and $arguments[$inputIndex + 1] -eq $env:TIIT_LEARNING_TEST_HERMES_CWD
$inputFolder = if ($inputIndex -ge 0) { $arguments[$inputIndex + 1] }
$promptPath = $null
$receiptToken = $null
if ($libraryMode) {
    $expected = @('-p', 'tiit', '--cli', 'chat', '--in', $skills, '--toolsets', 'skills', '--ignore-rules',
        '--provider', $env:TIIT_LEARNING_TEST_PROVIDER, '--model', 'fixture-model')
    $promptOkay = (($arguments -join [char]0) -ceq ($expected -join [char]0) -and
        $env:HERMES_YOLO_MODE -eq '0' -and $env:TIIT_LEARNING_OFF -eq '1')
    $cwdOkay = ($env:TIIT_LEARNING_TEST_HERMES_CWD -ceq $skills)
} elseif ($studyMode -and $queryIndex -ge 0 -and $arguments[$queryIndex + 1] -eq 'fixture-stdin') {
    [Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
    $task = [Console]::In.ReadToEnd()
    $formatIndex = [Array]::IndexOf([string[]]$arguments, '--format')
    $cwdOkay = $inputFolder -eq '.' -and $env:TIIT_LEARNING_TEST_HERMES_CWD -like '*fixture проект *'
    $promptOkay = ($env:HERMES_YOLO_MODE -eq '0' -and $env:TIIT_LEARNING_OFF -eq '1' -and
        !$task.Contains($state) -and $formatIndex -ge 0 -and $arguments[$formatIndex + 1] -eq 'stream-json')
    $required = @('Изучение модулей проекта TIIT', 'skills_list', 'skill_view', 'skill_manage',
        '60 знаков', 'проект', "project_id: ""$env:TIIT_LEARNING_TEST_PROJECT_ID""",
        'project-overview', 'scripts/', 'независимо подтверди', 'сохраняются')
    foreach ($requiredText in $required) {
        if (!$task.Contains($requiredText)) { $promptOkay = $false }
    }
    if ($task -match 'TIIT_STUDY_RECEIPT ([a-f0-9]{32})') { $receiptToken = $Matches[1] }
    if (!$receiptToken) { $promptOkay = $false }
} elseif ($auditMode -and $queryIndex -ge 0 -and $queryIndex + 1 -lt $arguments.Count) {
    $promptPath = [IO.Path]::GetFullPath($arguments[$queryIndex + 1])
    if ($promptPath.StartsWith(($state + '\'), [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $promptPath -PathType Leaf)) {
        $task = [IO.File]::ReadAllText($promptPath)
        $promptOkay = $env:HERMES_YOLO_MODE -eq '0' -and !$task.Contains($state)
        $required = @('всю представленную личную библиотеку', 'дублирующиеся', 'категории и проектную привязку',
            'дождись отдельного решения', 'Проверка макета', 'Сверить единицы измерения')
        foreach ($requiredText in $required) {
            if (!$task.Contains($requiredText)) { $promptOkay = $false }
        }
        if ($auditMode) {
            $toolIndex = [Array]::IndexOf([string[]]$arguments, '--toolsets')
            $cwdOkay = $cwdOkay -and $env:TIIT_LEARNING_TEST_HERMES_CWD -match '\\tiit-audit-[a-f0-9]{32}$'
            $promptOkay = ($promptOkay -and $toolIndex -ge 0 -and $arguments[$toolIndex + 1] -eq 'todo' -and
                $arguments -contains '--ignore-rules' -and $env:TIIT_LEARNING_OFF -eq '1')
        }
    }
}
[ordered]@{
    local = Test-Path -LiteralPath (Join-Path $skills 'local-fixture/SKILL.md') -PathType Leaf
    imported = Test-Path -LiteralPath (Join-Path $skills 'imported-fixture/SKILL.md') -PathType Leaf
    previousSession = $previousSession
    requested = Test-Path -LiteralPath (Join-Path $state 'before-chat.started') -PathType Leaf
    correctFolder = $cwdOkay
    actualFolder = $env:TIIT_LEARNING_TEST_HERMES_CWD
    inputFolder = $inputFolder
    correctModel = ($providerIndex -ge 0 -and $providerIndex + 1 -lt $arguments.Count -and $arguments[$providerIndex + 1] -eq $env:TIIT_LEARNING_TEST_PROVIDER -and
                    $modelIndex -ge 0 -and $modelIndex + 1 -lt $arguments.Count -and $arguments[$modelIndex + 1] -eq 'fixture-model')
    correctStudy = $promptOkay
    commentLeaked = [bool]$env:TIIT_STUDY_COMMENT
    queryPath = $promptPath
    oneShot = ($arguments -contains '--oneshot')
    yolo = ($arguments -contains '--yolo')
    yoloEnvironment = $env:HERMES_YOLO_MODE
} | ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $state 'chat-start.json') -Encoding UTF8
if ($env:TIIT_LEARNING_TEST_MODE -eq 'repeat-chat' -and !$previousSession) {
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $sessionSkill))
    [IO.File]::WriteAllText($sessionSkill, 'Ambiguity check saved in a prior session')
}
[IO.File]::WriteAllText((Join-Path $state 'chat-completed'), 'completed')
if ($studyMode) {
    $events = @(
        @{type='tool_use'; name='read_file'; tool_call_id='r1'; input=@{path='README.md'}}
        @{type='tool_result'; name='read_file'; tool_call_id='r1'; is_error=$false; output='{"path":"README.md","content":"Synthetic project fixture"}'}
        @{type='tool_use'; name='skills_list'; tool_call_id='r2'; input=@{}}
        @{type='tool_result'; name='skills_list'; tool_call_id='r2'; is_error=$false; output='{"success":true,"skills":[]}'}
    )
    foreach ($event in $events) { [Console]::Out.WriteLine(($event | ConvertTo-Json -Depth 4 -Compress)) }
    $reply = 'Study ended with no module receipt.'
    if ($env:TIIT_LEARNING_TEST_MODE -eq 'study-project' -and $receiptToken) {
        $row = @{id='project-overview'; status='verified'; scenario='Fixture scenario read'; evidence=@('README.md')
            gaps='No missing fixture workflow'; library='There are no matching fixture skills'; blocker=''; saved=@()}
        $reply = "TIIT_STUDY_RECEIPT $receiptToken " + (ConvertTo-Json -InputObject @($row) -Depth 4 -Compress)
    }
    [Console]::Out.WriteLine((@{type='result'; exit_code=0; text=$reply} | ConvertTo-Json -Compress))
}
exit 0
'@ | Set-Content -LiteralPath (Join-Path $fakeBin 'hermes-stub.ps1') -Encoding UTF8
    @'
@echo off
set "TIIT_LEARNING_TEST_HERMES_CWD=%CD%"
rem Windows PowerShell 5.1's -File parser reserves a bare dash.
set "TIIT_FIXTURE_ARGS=%*"
"%TIIT_LEARNING_TEST_ENGINE%" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%~dp0hermes-stub.ps1" %TIIT_FIXTURE_ARGS:--query-file -=--query-file fixture-stdin% 2>>"%TIIT_LEARNING_TEST_STATE%\hermes-errors"
exit /b %errorlevel%
'@ | Set-Content -LiteralPath (Join-Path $fakeBin 'hermes.cmd') -Encoding ASCII
    @'
param([switch]$BeforeChat, [long]$ReadyAfterTicks)
$ErrorActionPreference = 'Stop'
$state = $env:TIIT_LEARNING_TEST_STATE
[IO.File]::WriteAllText((Join-Path $state 'sync-called'), 'called')
if (!$BeforeChat) {
    $order = if (Test-Path -LiteralPath (Join-Path $state 'chat-completed') -PathType Leaf) { 'after Hermes' } else { 'too early' }
    $marker = Join-Path $state 'after-chat.queued'
    $partial = $marker + '.tmp'
    $record = @{ order = $order; process = $PID; learningOff = $env:TIIT_LEARNING_OFF; yolo = $env:HERMES_YOLO_MODE } | ConvertTo-Json -Compress
    [IO.File]::WriteAllText($partial, $record)
    [IO.File]::Move($partial, $marker)
    exit 0
}
if ($ReadyAfterTicks -le 0) { exit 3 }
[IO.File]::WriteAllText((Join-Path $state 'before-chat.started'), 'requested')
if ($env:TIIT_LEARNING_TEST_MODE -eq 'offline') { exit 1 }
Start-Sleep -Milliseconds 450
$profile = Join-Path $state 'profile'
$skill = Join-Path $profile 'skills/imported-fixture'
New-Item -ItemType Directory -Path $skill -Force | Out-Null
[IO.File]::WriteAllText((Join-Path $skill 'SKILL.md'), 'arrived before startup')
[IO.File]::WriteAllText((Join-Path $profile '.tiit-experience-ready'), 'ready')
exit 0
'@ | Set-Content -LiteralPath (Join-Path $distribution 'experience.ps1') -Encoding UTF8

    Invoke-ChatFixture 'online'
    Invoke-ChatFixture 'explicit-yolo' -Yolo
    Invoke-ChatFixture 'offline'
    Invoke-ChatFixture 'repeat-chat'
    foreach ($session in 2..3) { Invoke-ChatFixture 'repeat-chat' -ReuseProfile }
    Invoke-ChatFixture 'other-provider' 'qwen-oauth'
    Invoke-ChatFixture 'study-project' 'openai-codex' 'StudyProject'
    Invoke-ChatFixture 'study-incomplete' 'openai-codex' 'StudyProject'
    Invoke-ChatFixture 'audit-skills' 'openai-codex' 'AuditSkills'
    Invoke-ChatFixture 'library-chat' 'openai-codex' 'LibraryChat'
    $null = Invoke-AccountFixture 'library-missing' 'setup.ps1' @('-Action', 'LibraryChat') 1
    Invoke-SkillOpenFixture 'skill folder' 'OpenSkillFolder' 'workflow/portable-fixture' 'Windows\explorer.exe'
    Invoke-SkillOpenFixture 'skill notepad' 'OpenSkillFile' 'workflow/portable-fixture' 'System32\notepad.exe'
    Invoke-SkillOpenFixture 'skill code file' 'OpenSkillFile' 'workflow/portable-fixture' 'LocalApplicationData\Programs\Microsoft VS Code\Code.exe'
    Invoke-SkillOpenFixture 'skill machine code' 'OpenSkillFile' 'workflow/portable-fixture' 'ProgramFiles\Microsoft VS Code\Code.exe'
    Invoke-SkillOpenFixture 'skill invalid' 'OpenSkillFolder' '../portable-fixture'
    Invoke-SkillOpenFixture 'skill foreign' 'OpenSkillFile' 'workflow/portable-fixture'
    Invoke-SkillOpenFixture 'skill hidden' 'OpenSkillFile' 'project-start'
    Invoke-SkillOpenFixture 'skill missing' 'OpenSkillFile' 'workflow/portable-fixture'
    Invoke-SkillOpenFixture 'skill junction' 'OpenSkillFolder' 'workflow/portable-fixture'
    $missingStudyFolder = Join-Path $testRoot 'missing selected project'
    $emptyStudyFolder = Join-Path $testRoot 'empty selected project'
    [void][IO.Directory]::CreateDirectory($emptyStudyFolder)
    Invoke-StudyInputFailure 'study-missing-folder' $missingStudyFolder 'Выбранная папка проекта недоступна.'
    Invoke-StudyInputFailure 'study-empty-folder' $emptyStudyFolder 'Выбранная папка проекта пуста.'
    $deleteAdvice = Invoke-AccountFixture 'delete-advice' 'setup.ps1' @(
        '-Action', 'DeleteStudyAdvice', '-AdviceId', 'all', '-ProjectDirectory', $emptyStudyFolder
    ) 0
    $deleted = ConvertFrom-Json -InputObject $deleteAdvice.Text
    Assert-True ($deleted.ok -and $deleted.cards.Count -eq 0) 'Advice could not be cleared for an empty selected project.'

    $saveOptions = @('-Action', 'SaveModel', '-Provider', 'openai-codex', '-ModelId', 'fixture-model')
    $account = Invoke-AccountFixture 'save-saved' 'setup.ps1' $saveOptions 0
    Assert-True ((Get-Content -LiteralPath (Join-Path $account.Directory 'account-probe')) -eq 'Status openai-codex' -and
        (Get-Content -LiteralPath (Join-Path $account.Directory 'applied-model')) -match '^model .*openai-codex.+fixture-model') 'First model did not use the read-only account facade.'
    foreach ($unconfirmed in 'save-missing', 'save-unknown', 'save-guest') {
        $options = if ($unconfirmed -eq 'save-guest') { @('-Action', 'SaveModel', '-Provider', 'nous', '-ModelId', 'fixture-model') }
            else { $saveOptions }
        $account = Invoke-AccountFixture $unconfirmed 'setup.ps1' $options 1
        Assert-True (!(Test-Path -LiteralPath (Join-Path $account.Directory 'applied-model'))) "$unconfirmed changed the model."
    }
    $account = Invoke-AccountFixture 'save-other-provider' 'setup.ps1' @('-Action','SaveModel','-Provider','qwen-oauth','-ModelId','fixture-model') 0
    Assert-True ((Get-Content -LiteralPath (Join-Path $account.Directory 'applied-model')) -eq 'model.default fixture-model' -and
        !(Test-Path -LiteralPath (Join-Path $account.Directory 'account-probe'))) 'An existing provider could not save a model without changing its route.'

    $label = 'Work Codex (secondary)'
    $account = Invoke-AccountFixture 'label' 'setup.ps1' @('-Action','Connect','-Provider','openai-codex','-AccountLabel',$label) 0
    Assert-True ((Get-Content -LiteralPath (Join-Path $account.Directory 'account-label')) -ceq "--label=$label") 'The Codex account label was not passed as one argument.'
    $account = Invoke-AccountFixture 'unsafe-label' 'setup.ps1' @('-Action','Connect','-Provider','openai-codex','-AccountLabel','unsafe&label') 1
    Assert-True (!(Test-Path -LiteralPath (Join-Path $account.Directory 'account-label'))) 'An unsafe account label reached Hermes.'
    $account = Invoke-AccountFixture 'unsafe-provider' 'setup.ps1' @('-Action','Chat','-Provider','qwen-oauth/unsafe','-ModelId','fixture-model') 1
    Assert-True (!(Test-Path -LiteralPath (Join-Path $account.Directory 'chat-start.json'))) 'An unsafe provider reached Hermes.'

    foreach ($item in @(
        @{Mode='status-saved'; Section='AuthCodex'; Text='Saved'}
        @{Mode='status-missing'; Section='AuthCodex'; Text='SignedOut'}
        @{Mode='status-unknown'; Section='AuthCodex'; Text='Unknown'}
        @{Mode='status-guest'; Section='AuthNous'; Text='Guest'}
    )) {
        $view = Invoke-AccountFixture $item.Mode 'status.ps1' @('-Section', $item.Section) 0
        Assert-True ($view.Text -ceq $item.Text) "$($item.Mode) did not preserve the auth view contract."
    }
    "TIIT learning startup, repeated sessions and post-exit sync passed with PowerShell $($PSVersionTable.PSVersion)."
} finally {
    if (Test-Path -LiteralPath $testRoot -PathType Container) {
        $resolved = (Resolve-Path -LiteralPath $testRoot).ProviderPath
        if (!$resolved.StartsWith($temporaryRoot, [StringComparison]::OrdinalIgnoreCase)) {
            throw 'Refusing to remove a fixture outside the temporary directory.'
        }
        $cleanup = [Diagnostics.Stopwatch]::StartNew()
        while (Test-Path -LiteralPath $resolved) {
            try {
                Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction Stop
            } catch {
                if ($cleanup.Elapsed.TotalSeconds -ge 10) { throw }
                Start-Sleep -Milliseconds 200
            }
        }
    }
}
