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

function Invoke-ChatFixture([string]$Mode, [string]$ProviderId = 'openai-codex', [string]$Action = 'Chat') {
    $state = Join-Path $testRoot $Mode
    $profile = Join-Path $state 'profile'
    $workspace = if ($Action -eq 'StudyProject') { $studyProject } else { $project }
    [IO.File]::WriteAllText((Join-Path $workspace 'README.md'), 'Synthetic project fixture', $utf8)
    $skills = Join-Path $profile 'skills'
    $local = Join-Path $skills 'local-fixture'
    foreach ($directory in @($state, $profile, $skills, $local)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    [IO.File]::WriteAllText((Join-Path $profile 'distribution.yaml'), 'name: tiit')
    [IO.File]::WriteAllText((Join-Path $local 'SKILL.md'), "---`nname: local-fixture`ntitle: Проверка макета`ndescription: Проверка единиц`nscope: portable`n---`n## Действия`n`n- Сверить единицы измерения", $utf8)
    [IO.File]::WriteAllText((Join-Path $skills '.usage.json'), '{"local-fixture":{"created_by":"agent"}}')

    $startInfo = New-Object Diagnostics.ProcessStartInfo
    $startInfo.FileName = $engine
    if ($Action -in 'StudyProject', 'AuditSkills') {
        $startInfo.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Action {1} -ProjectDirectory "{2}" -Provider {3} -ModelId fixture-model -Yolo' -f (Join-Path $distribution 'setup.ps1'), $Action, $workspace, $ProviderId
    } else {
        $startInfo.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Action Chat -Provider {1} -ModelId fixture-model' -f (Join-Path $distribution 'setup.ps1'), $ProviderId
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
    $startInfo.EnvironmentVariables['TIIT_LEARNING_TEST_ENGINE'] = $engine
    $startInfo.EnvironmentVariables['TIIT_LEARNING_TEST_DISTRIBUTION'] = $distribution
    $startInfo.EnvironmentVariables['TIIT_LEARNING_TEST_STATE'] = $state
    $startInfo.EnvironmentVariables['TIIT_LEARNING_TEST_MODE'] = $Mode
    $startInfo.EnvironmentVariables['TIIT_LEARNING_TEST_PROVIDER'] = $ProviderId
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
        Assert-True ($process.ExitCode -eq 0) ("$Mode chat failed ({0}): {1} {2}`n{3}" -f $process.ExitCode, $stdout.Result, $stderr.Result, $trace)
    } finally {
        $process.Dispose()
    }
    $snapshotPath = Join-Path $state 'chat-start.json'
    $expectSync = $Action -ne 'AuditSkills'
    Assert-True ((Test-Path -LiteralPath (Join-Path $state 'before-chat.started') -PathType Leaf) -eq $expectSync) "${Mode}: unexpected startup sync state."
    Assert-True (Test-Path -LiteralPath $snapshotPath -PathType Leaf) "${Mode}: Hermes did not start."
    $snapshot = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($snapshotPath))
    Assert-True ($snapshot.local -and $snapshot.requested -eq $expectSync -and $snapshot.correctFolder -and $snapshot.correctModel) "${Mode}: local profile, startup sync request, workspace or model did not reach Hermes. $($snapshot | ConvertTo-Json -Compress)"
    Assert-True ($snapshot.correctStudy -and !$snapshot.oneShot -and !$snapshot.yolo) "${Mode}: study prompt transport changed or ordinary chat gained study/one-shot/yolo flags."
    Assert-True ($snapshot.imported -eq ($expectSync -and $Mode -ne 'offline')) "${Mode}: skill visibility at Hermes startup did not match sync outcome."
    if ($snapshot.queryPath) {
        Assert-True (!(Test-Path -LiteralPath $snapshot.queryPath)) "${Mode}: rendered query-file remained after Hermes exited."
    }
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
        Path = "$fakeBin;$env:Path"
        TIIT_LEARNING_TEST_ENGINE = $engine
        TIIT_LEARNING_TEST_DISTRIBUTION = $distribution
        TIIT_LEARNING_TEST_STATE = $state
        TIIT_LEARNING_TEST_MODE = $Mode
    }
    $result = Invoke-TiitPrepareScript $engine (Join-Path $distribution $Script) 25 $environment $Options
    Assert-True ($result.Code -eq $ExpectedCode) "$Mode returned exit $($result.Code). $($result.ErrorText)"
    Assert-True (!(Test-Path -LiteralPath (Join-Path $state 'unexpected-hermes'))) "$Mode ran an unexpected Hermes command."
    [pscustomobject]@{ Directory = $state; Text = $result.Text }
}

try {
    foreach ($directory in @($testRoot, $distribution, $fakeBin, $project, $studyProject)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    $setupSource = [IO.File]::ReadAllText((Join-Path $repoRoot 'setup.ps1'))
    $isolationCheck = @'
$fixtureCommand = (Get-Command hermes -CommandType Application | Select-Object -First 1).Source
if ($fixtureCommand -ine (Join-Path (Split-Path -Parent $PSScriptRoot) 'fixture bin\hermes.cmd')) { throw "Fixture Hermes was not selected: $fixtureCommand" }
'@
    $setupSource = $setupSource.Replace('    Initialize-TiitProcessEnvironment', "$isolationCheck`r`n    Initialize-TiitProcessEnvironment")
    [IO.File]::WriteAllText((Join-Path $distribution 'setup.ps1'), $setupSource, $utf8)
    Copy-Item -LiteralPath (Join-Path $repoRoot 'runtime.ps1') -Destination $distribution
    Copy-Item -LiteralPath (Join-Path $repoRoot 'status.ps1') -Destination $distribution
    Copy-Item -LiteralPath (Join-Path $repoRoot 'skill-catalog.py') -Destination $distribution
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
    "Source: $env:TIIT_LEARNING_TEST_DISTRIBUTION"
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
$studyMode = $env:TIIT_LEARNING_TEST_MODE -eq 'study-project'
$auditMode = $env:TIIT_LEARNING_TEST_MODE -eq 'audit-skills'
$promptOkay = !$studyMode -and !$auditMode -and $queryIndex -lt 0
$cwdOkay = $inputIndex -ge 0 -and $inputIndex + 1 -lt $arguments.Count -and $arguments[$inputIndex + 1] -eq $env:TIIT_LEARNING_TEST_HERMES_CWD
$inputFolder = if ($inputIndex -ge 0) { $arguments[$inputIndex + 1] }
$promptPath = $null
if (($studyMode -or $auditMode) -and $queryIndex -ge 0 -and $queryIndex + 1 -lt $arguments.Count) {
    $promptPath = [IO.Path]::GetFullPath($arguments[$queryIndex + 1])
    if ($promptPath.StartsWith(($state + '\'), [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $promptPath -PathType Leaf)) {
        $task = [IO.File]::ReadAllText($promptPath)
        $promptOkay = $env:HERMES_YOLO_MODE -eq '0' -and !$task.Contains($state)
        $required = if ($studyMode) {
            @('Составь карту', 'Для каждого раздела', 'skills_list', 'skill_view', 'skill_manage',
                'Повторно прочитай каталог', 'отчёт покрытия', 'оставь без изменений', 'установки зависимостей',
                'платного оценочного прогона', 'названием, подтверждённым', "project_id: `"$env:TIIT_LEARNING_TEST_PROJECT_ID`"",
                'scripts/', 'параметризуемую версию', 'независимо подтверди', 'после завершения записи')
        } else {
            @('всю представленную личную библиотеку', 'дублирующиеся', 'категории и проектную привязку',
                'дождись отдельного решения', 'Проверка макета', 'Сверить единицы измерения')
        }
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
    requested = Test-Path -LiteralPath (Join-Path $state 'before-chat.started') -PathType Leaf
    correctFolder = $cwdOkay
    actualFolder = $env:TIIT_LEARNING_TEST_HERMES_CWD
    inputFolder = $inputFolder
    correctModel = ($providerIndex -ge 0 -and $providerIndex + 1 -lt $arguments.Count -and $arguments[$providerIndex + 1] -eq $env:TIIT_LEARNING_TEST_PROVIDER -and
                    $modelIndex -ge 0 -and $modelIndex + 1 -lt $arguments.Count -and $arguments[$modelIndex + 1] -eq 'fixture-model')
    correctStudy = $promptOkay
    queryPath = $promptPath
    oneShot = ($arguments -contains '--oneshot')
    yolo = ($arguments -contains '--yolo')
} | ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $state 'chat-start.json') -Encoding UTF8
[IO.File]::WriteAllText((Join-Path $state 'chat-completed'), 'completed')
exit 0
'@ | Set-Content -LiteralPath (Join-Path $fakeBin 'hermes-stub.ps1') -Encoding UTF8
    @'
@echo off
set "TIIT_LEARNING_TEST_HERMES_CWD=%CD%"
"%TIIT_LEARNING_TEST_ENGINE%" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%~dp0hermes-stub.ps1" %* 2>>"%TIIT_LEARNING_TEST_STATE%\hermes-errors"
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
    $record = @{ order = $order; process = $PID } | ConvertTo-Json -Compress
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
New-Item -ItemType Directory -Path $skill | Out-Null
[IO.File]::WriteAllText((Join-Path $skill 'SKILL.md'), 'arrived before startup')
[IO.File]::WriteAllText((Join-Path $profile '.tiit-experience-ready'), 'ready')
exit 0
'@ | Set-Content -LiteralPath (Join-Path $distribution 'experience.ps1') -Encoding UTF8

    Invoke-ChatFixture 'online'
    Invoke-ChatFixture 'offline'
    Invoke-ChatFixture 'other-provider' 'qwen-oauth'
    Invoke-ChatFixture 'study-project' 'openai-codex' 'StudyProject'
    Invoke-ChatFixture 'audit-skills' 'openai-codex' 'AuditSkills'
    $missingStudyFolder = Join-Path $testRoot 'missing selected project'
    $emptyStudyFolder = Join-Path $testRoot 'empty selected project'
    [void][IO.Directory]::CreateDirectory($emptyStudyFolder)
    Invoke-StudyInputFailure 'study-missing-folder' $missingStudyFolder 'Выбранная папка проекта недоступна.'
    Invoke-StudyInputFailure 'study-empty-folder' $emptyStudyFolder 'Выбранная папка проекта пуста.'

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
    "TIIT learning startup and post-exit sync passed with PowerShell $($PSVersionTable.PSVersion)."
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
