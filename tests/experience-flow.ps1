#requires -Version 5.1
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$sourceRepo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$temporaryRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
$testRoot = Join-Path $temporaryRoot ('hermes-experience-flow-' + [guid]::NewGuid().ToString('N'))
$origin = Join-Path $testRoot 'origin.git'
$seed = Join-Path $testRoot 'seed'
$app = Join-Path $testRoot 'app'
$scriptFile = Join-Path $app 'experience.ps1'
$runner = Join-Path $PSHOME 'powershell.exe'
if (!(Test-Path -LiteralPath $runner)) { $runner = (Get-Process -Id $PID).Path }
$oldLocalAppData = $env:LOCALAPPDATA
$oldPath = $env:PATH

# Give the isolated child process the installed Hermes Python only when this test host has it.
# The test data still lives exclusively in TEMP; the real profile is never opened.
. (Join-Path $sourceRepo 'runtime.ps1')
$testHermes = Get-Command hermes -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($testHermes) {
    $testInstall = Get-TiitHermesInstallDirectory $testHermes.Source
    $testPython = if ($testInstall) { Get-TiitHermesPython $testInstall } else { $null }
    if ($testPython) { $env:PATH = (Split-Path -Parent $testHermes.Source) + ';' + (Split-Path -Parent $testPython) + ';' + $oldPath }
}

function Invoke-TestGit([string]$Directory, [string[]]$Arguments) {
    $output = & git -c core.autocrlf=false -c core.longpaths=true -C $Directory @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Git fixture command failed ($LASTEXITCODE)." }
    return ($output -join "`n")
}

function Assert-Test([bool]$Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}

function Write-FixtureProfile([string]$Profile, [string]$Memory, [string]$SkillText) {
    New-Item -ItemType Directory -Force -Path (Join-Path $Profile 'memories'), (Join-Path $Profile 'skills') | Out-Null
    if ($Memory) { [IO.File]::WriteAllText((Join-Path $Profile 'memories/MEMORY.md'), $Memory, [Text.UTF8Encoding]::new($false)) }
    if ($SkillText) {
        New-Item -ItemType Directory -Force -Path (Join-Path $Profile 'skills/local-demo') | Out-Null
        [IO.File]::WriteAllText((Join-Path $Profile 'skills/local-demo/SKILL.md'), $SkillText, [Text.UTF8Encoding]::new($false))
    }
    if ($SkillText) { [IO.File]::WriteAllText((Join-Path $Profile 'skills/.usage.json'), '{"local-demo":{"created_by":"learn"}}', [Text.UTF8Encoding]::new($false)) }
    [IO.File]::WriteAllText((Join-Path $Profile 'skills/.bundled_manifest'), "project-start`nstandard`n", [Text.UTF8Encoding]::new($false))
}

function Run-Experience([string]$Machine, [string]$Profile) {
    $env:LOCALAPPDATA = Join-Path $testRoot ($Machine + '-local')
    $env:TIIT_EXPERIENCE_TEST_PROFILE = $Profile
    New-Item -ItemType Directory -Force -Path $env:LOCALAPPDATA | Out-Null
    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & $runner -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $scriptFile 2>&1
        $exitCode = $LASTEXITCODE
    } finally { $ErrorActionPreference = $previousPreference }
    $line = @($output | ForEach-Object { [string]$_ } | Where-Object { $_ -match '^\s*\{"ok":' } | Select-Object -Last 1)
    if (!$line) { throw "$Machine returned no JSON result (exit $exitCode)." }
    $json = ConvertFrom-Json -InputObject $line[0]
    return [pscustomobject]@{ ExitCode = $exitCode; Result = $json; Output = ($output -join "`n") }
}

try {
    New-Item -ItemType Directory -Force -Path $testRoot, $seed, $app | Out-Null
    & git init --bare --initial-branch main $origin | Out-Null
    & git -C $seed init --initial-branch main | Out-Null
    [IO.File]::WriteAllText((Join-Path $seed 'README.md'), "Local private transport fixture`n")
    Invoke-TestGit $seed @('add', 'README.md') | Out-Null
    Invoke-TestGit $seed @('-c','user.name=Fixture','-c','user.email=fixture@example.invalid','commit','-m','seed') | Out-Null
    Invoke-TestGit $seed @('push','-q',$origin,'HEAD:main') | Out-Null

    Copy-Item -LiteralPath (Join-Path $sourceRepo 'experience-data.py') -Destination $app
    Copy-Item -LiteralPath (Join-Path $sourceRepo 'runtime.ps1') -Destination $app
    Copy-Item -LiteralPath (Join-Path $sourceRepo 'skills') -Destination $app -Recurse
    $production = Get-Content -LiteralPath (Join-Path $sourceRepo 'experience.ps1') -Raw
    $tokens = $null; $parseErrors = $null
    $ast = [Management.Automation.Language.Parser]::ParseInput($production, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count) { throw 'Production PowerShell source does not parse.' }
    $replacements = @{
        'Get-VerifiedRemoteState' = 'function Get-VerifiedRemoteState { if($env:TIIT_EXPERIENCE_TEST_MODE -eq "auth"){return [pscustomobject]@{Allowed=$false;Reason="auth";BranchSha=""}}; if($env:TIIT_EXPERIENCE_TEST_MODE -eq "offline"){return [pscustomobject]@{Allowed=$true;Reason="";BranchSha=$env:TIIT_EXPERIENCE_TEST_SHA}}; $rev=(& git --git-dir $env:TIIT_EXPERIENCE_TEST_BARE rev-parse main).Trim(); return [pscustomobject]@{Allowed=$true; Reason=""; BranchSha=$rev} }'
        'Resolve-OwnedProfile' = 'function Resolve-OwnedProfile { return $env:TIIT_EXPERIENCE_TEST_PROFILE }'
    }
    $functions = @($ast.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $replacements.ContainsKey($node.Name) }, $true) | Sort-Object { $_.Extent.StartOffset } -Descending)
    $gitFunction = @($ast.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-Git' }, $true))
    if ($functions.Count -ne 2 -or $gitFunction.Count -ne 1) { throw 'Production test seams changed; update the isolated harness.' }
    foreach ($functionAst in $functions) {
        $begin = $functionAst.Extent.StartOffset
        $end = $functionAst.Extent.EndOffset
        $production = $production.Substring(0,$begin) + $replacements[$functionAst.Name] + $production.Substring($end)
    }
    $gitAst = $gitFunction[0]
    $gitText = $gitAst.Extent.Text -replace '^function\s+Invoke-Git\s*\(', 'function Invoke-Git-Actual('
    $raceWrapper = @'
function Invoke-Git([string]$WorkingDirectory,[string[]]$Arguments,[int]$TimeoutSeconds=30) {
    if ($env:TIIT_EXPERIENCE_TEST_MODE -eq 'race' -and !$script:TestRaceFired -and $Arguments.Count -gt 0 -and $Arguments[0] -eq 'push') {
        $script:TestRaceFired = $true
        $raceRepo = $env:TIIT_EXPERIENCE_TEST_RACE_WORK
        & $script:Git.Source -c core.autocrlf=false -c core.longpaths=true clone $env:TIIT_EXPERIENCE_TEST_BARE $raceRepo | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'test-race-clone-failed' }
        $readme = Join-Path $raceRepo 'README.md'
        [IO.File]::AppendAllText($readme, "Concurrent external revision`n", [Text.UTF8Encoding]::new($false))
        & $script:Git.Source -C $raceRepo add README.md
        & $script:Git.Source -C $raceRepo -c user.name=Fixture -c user.email=fixture@example.invalid -c core.autocrlf=false commit -m 'Fixture concurrent commit' | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'test-race-commit-failed' }
        $raceSha = (& $script:Git.Source -C $raceRepo rev-parse HEAD).Trim()
        & $script:Git.Source -C $raceRepo -c core.autocrlf=false push origin HEAD:main | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'test-race-push-failed' }
        [IO.File]::WriteAllText($env:TIIT_EXPERIENCE_TEST_RACE_SHA, $raceSha)
    }
    return Invoke-Git-Actual $WorkingDirectory $Arguments $TimeoutSeconds
}
'@
    $insertAfter = $gitAst.Extent.EndOffset
    $production = $production.Insert($insertAfter, "`n$gitText`n$raceWrapper`n")
    $expectedUrl = 'https://github.com/TIgranprogram/hermes-tiit-experience.git'
    if (!$production.Contains($expectedUrl)) { throw 'Production repository binding changed.' }
    $production = $production.Replace($expectedUrl, $origin.Replace('\','/'))
    [IO.File]::WriteAllText($scriptFile, $production, [Text.UTF8Encoding]::new($true))
    $env:TIIT_EXPERIENCE_TEST_BARE = $origin

    $profileA = Join-Path $testRoot 'profile-a'
    $profileB = Join-Path $testRoot 'profile-b'
    Write-FixtureProfile $profileA "From machine A`n" "# local skill`n"
    Write-FixtureProfile $profileB "" ""
    $first = Run-Experience 'machine-a' $profileA
    Assert-Test ($first.ExitCode -eq 0 -and $first.Result.ok) ('Machine A first sync failed: ' + $first.Output)
    $recoveryMarker = Join-Path $profileA '.tiit-transfer-pending'
    $beforeRecovery = Invoke-TestGit $origin @('rev-parse', 'main')
    [IO.File]::WriteAllText($recoveryMarker, '{}')
    $env:TIIT_EXPERIENCE_TEST_MODE = 'auth'
    $blocked = Run-Experience 'machine-a' $profileA
    Assert-Test ($blocked.ExitCode -ne 0 -and !$blocked.Result.ok -and $blocked.Output.Contains('transfer-recovery-pending')) 'Recovery must block sync before checking remote access.'
    Assert-Test ((Invoke-TestGit $origin @('rev-parse', 'main')) -ceq $beforeRecovery) 'Pending recovery changed the receiver branch.'
    Assert-Test (Test-Path -LiteralPath $recoveryMarker -PathType Leaf) 'Sync removed the recovery marker.'
    Remove-Item -LiteralPath $recoveryMarker
    Remove-Item Env:TIIT_EXPERIENCE_TEST_MODE
    $second = Run-Experience 'machine-b' $profileB
    Assert-Test ($second.ExitCode -eq 0 -and $second.Result.ok) 'Machine B import failed.'
    Assert-Test ((Get-Content -Raw (Join-Path $profileB 'memories/MEMORY.md')) -eq "From machine A`n") ('Machine B did not receive memory. ' + (Get-Content -Raw (Join-Path $profileB 'memories/MEMORY.md')) + ' / ' + $second.Output)
    Assert-Test ((Get-Content -Raw (Join-Path $profileB 'skills/local-demo/SKILL.md')) -eq "# local skill`n") 'Machine B did not receive skill.'

    $skillPath = 'skills/local-demo/SKILL.md'
    $skillA = Join-Path $profileA $skillPath
    $skillB = Join-Path $profileB $skillPath
    $contentFromB = "# Revised on machine B`n"
    [IO.File]::WriteAllText($skillB, $contentFromB)
    $exportB = Run-Experience 'machine-b' $profileB
    Assert-Test ($exportB.ExitCode -eq 0 -and $exportB.Result.ok) ('Machine B could not export the imported skill after editing it: ' + $exportB.Output)
    $importA = Run-Experience 'machine-a' $profileA
    Assert-Test ($importA.ExitCode -eq 0 -and $importA.Result.ok) ('Machine A could not receive the edit: ' + $importA.Output)
    Assert-Test ([IO.File]::ReadAllText($skillA) -ceq $contentFromB) 'The new skill revision did not travel back to its original author.'

    $beforeRepeat = Invoke-TestGit $origin @('rev-parse', 'main')
    foreach ($machine in @(@{ Name = 'machine-a'; Profile = $profileA }, @{ Name = 'machine-b'; Profile = $profileB })) {
        $repeat = Run-Experience $machine.Name $machine.Profile
        Assert-Test ($repeat.ExitCode -eq 0 -and $repeat.Result.ok) ('Repeat sync failed: ' + $repeat.Output)
        Assert-Test ((Invoke-TestGit $origin @('rev-parse', 'main')) -ceq $beforeRepeat) 'Repeat sync of the skill created another Git revision.'
        Assert-Test ([IO.File]::ReadAllText((Join-Path $machine.Profile $skillPath)) -ceq $contentFromB) 'Repeat sync changed the skill bytes.'
    }

    $divergedA = '# Independent edit on machine A'
    $divergedB = '# Independent edit on machine B'
    [IO.File]::WriteAllText($skillA, "$divergedA`n")
    [IO.File]::WriteAllText($skillB, "$divergedB`n")
    $firstEdit = Run-Experience 'machine-a' $profileA
    Assert-Test ($firstEdit.ExitCode -eq 0 -and $firstEdit.Result.ok) ('Machine A could not publish its edit: ' + $firstEdit.Output)
    $conflict = Run-Experience 'machine-b' $profileB
    Assert-Test ($conflict.ExitCode -eq 0 -and $conflict.Result.ok -and $conflict.Result.message -match ': 1\.') ('Machine B did not report one skill conflict: ' + $conflict.Output)
    Assert-Test ([IO.File]::ReadAllText($skillA) -ceq "$divergedA`n") 'Conflict modified the source profile.'
    Assert-Test ([IO.File]::ReadAllText($skillB) -ceq "$divergedB`n") 'Conflict overwrote the local skill edit.'
    Assert-Test ((Invoke-TestGit $origin @('show', "main:$skillPath")) -ceq $divergedA) 'Conflict overwrote the published skill edit.'

    $snapshots = @((Invoke-TestGit $origin @('ls-tree', '-r', '--name-only', 'main', '--', 'conflicts')) -split "`n")
    Assert-Test ($snapshots.Count -eq 2) 'Conflict did not store exactly two snapshots.'
    foreach ($side in @(@{ Name = 'local'; Body = $divergedB }, @{ Name = 'remote'; Body = $divergedA })) {
        $snapshot = @($snapshots | Where-Object { $_ -match ('\.' + $side.Name + '\.') })
        Assert-Test ($snapshot.Count -eq 1) ('Missing conflict snapshot for ' + $side.Name)
        $snapshotText = Invoke-TestGit $origin @('show', ('main:' + $snapshot[0]))
        Assert-Test ($snapshotText.EndsWith("Source: $skillPath`n`n$($side.Body)", [StringComparison]::Ordinal)) ('Wrong content in conflict snapshot for ' + $side.Name)
    }
    $conflictSha = Invoke-TestGit $origin @('rev-parse', 'main')
    $repeatConflict = Run-Experience 'machine-b' $profileB
    Assert-Test ($repeatConflict.ExitCode -eq 0 -and $repeatConflict.Result.ok -and $repeatConflict.Result.message -match ': 1\.') 'Repeating the conflict did not preserve its status.'
    Assert-Test ((Invoke-TestGit $origin @('rev-parse', 'main')) -ceq $conflictSha) 'Repeating the conflict created another Git revision.'
    Assert-Test ([IO.File]::ReadAllText($skillB) -ceq "$divergedB`n") 'Repeating the conflict overwrote the local edit.'

    [IO.File]::WriteAllText($skillB, "$divergedA`n")
    $resolvedConflict = Run-Experience 'machine-b' $profileB
    Assert-Test ($resolvedConflict.ExitCode -eq 0 -and $resolvedConflict.Result.ok -and $resolvedConflict.Result.message -notmatch ': 1\.') 'Explicitly choosing the published skill revision did not clear the conflict.'
    Assert-Test ((Invoke-TestGit $origin @('rev-parse', 'main')) -ceq $conflictSha) 'Resolving the conflict to the published version altered the snapshots or skill in Git.'

    # A rejected push must leave the acknowledged baseline untouched; the same data must succeed on retry.
    $stateA = Join-Path (Join-Path $testRoot 'machine-a-local') 'Hermes-TIIT-Panel/experience/state/baseline.json'
    $before = [IO.File]::ReadAllText($stateA)
    [IO.File]::WriteAllText((Join-Path $profileA 'memories/MEMORY.md'), "Retry after rejection`n", [Text.UTF8Encoding]::new($false))
    $hooks = Join-Path $origin 'hooks'
    $rejectHook = Join-Path $hooks 'pre-receive'
    # A deterministic rejection hook always rejects until explicitly removed below.
    [IO.File]::WriteAllText($rejectHook, "#!/bin/sh`nexit 1`n", [Text.UTF8Encoding]::new($false))
    $failed = Run-Experience 'machine-a' $profileA
    Assert-Test ($failed.ExitCode -ne 0 -and !$failed.Result.ok) 'Injected push rejection unexpectedly succeeded.'
    Assert-Test (([IO.File]::ReadAllText($stateA)) -eq $before) 'Failed push advanced the persistent baseline.'
    Remove-Item -LiteralPath $rejectHook -Force
    $retry = Run-Experience 'machine-a' $profileA
    Assert-Test ($retry.ExitCode -eq 0 -and $retry.Result.ok) 'Retry after rejected push failed.'
    $returnTrip = Run-Experience 'machine-b' $profileB
    Assert-Test ($returnTrip.ExitCode -eq 0 -and $returnTrip.Result.ok) 'Machine B could not receive retry.'
    Assert-Test ((Get-Content -Raw (Join-Path $profileB 'memories/MEMORY.md')) -eq "Retry after rejection`n") 'Retry data was lost.'

    $baselineA = [IO.File]::ReadAllText($stateA)
    $env:TIIT_EXPERIENCE_TEST_MODE = 'auth'
    $authFailure = Run-Experience 'machine-a' $profileA
    Assert-Test ($authFailure.ExitCode -ne 0 -and !$authFailure.Result.ok) 'Missing-auth fixture unexpectedly succeeded.'
    Assert-Test ($authFailure.Result.message -match 'GitHub') 'Missing-auth message was not actionable.'
    Assert-Test ([IO.File]::ReadAllText($stateA) -eq $baselineA) 'Missing auth advanced the baseline.'

    $env:TIIT_EXPERIENCE_TEST_MODE = 'offline'
    $env:TIIT_EXPERIENCE_TEST_SHA = (& git --git-dir $origin rev-parse main).Trim()
    $offlineBackup = $origin + '.offline'
    Move-Item -LiteralPath $origin -Destination $offlineBackup
    try {
        $offlineFailure = Run-Experience 'machine-a' $profileA
        Assert-Test ($offlineFailure.ExitCode -ne 0 -and !$offlineFailure.Result.ok) 'Offline fixture unexpectedly succeeded.'
        Assert-Test ($offlineFailure.Result.message -match '\u0441\u043E\u0435\u0434\u0438\u043D') ('Offline message was not actionable: ' + $offlineFailure.Result.message)
        Assert-Test ([IO.File]::ReadAllText($stateA) -eq $baselineA) 'Offline failure advanced the baseline.'
    } finally { Move-Item -LiteralPath $offlineBackup -Destination $origin }

    $profileC = Join-Path $testRoot 'profile-c'
    Write-FixtureProfile $profileC "" ""
    $initialC = Run-Experience 'machine-c' $profileC
    Assert-Test ($initialC.ExitCode -eq 0 -and $initialC.Result.ok) 'Machine C initial import failed.'
    [IO.File]::WriteAllText((Join-Path $profileC 'memories/MEMORY.md'), "Concurrent machine C update`n", [Text.UTF8Encoding]::new($false))
    $env:TIIT_EXPERIENCE_TEST_MODE = 'race'
    $env:TIIT_EXPERIENCE_TEST_RACE_WORK = Join-Path $testRoot 'racer'
    $env:TIIT_EXPERIENCE_TEST_RACE_SHA = Join-Path $testRoot 'race-sha.txt'
    $raceResult = Run-Experience 'machine-c' $profileC
    Assert-Test ($raceResult.ExitCode -eq 0 -and $raceResult.Result.ok) ('Non-FF race retry failed: ' + $raceResult.Output)
    $raceSha = [IO.File]::ReadAllText($env:TIIT_EXPERIENCE_TEST_RACE_SHA).Trim()
    $remoteSha = (& git --git-dir $origin rev-parse main).Trim()
    $ancestors = & git --git-dir $origin rev-list $remoteSha
    Assert-Test ($ancestors -contains $raceSha) 'Accepted concurrent revision is absent from remote history.'
    $remoteMemory = (& git --git-dir $origin show 'main:memories/MEMORY.md') -join "`n"
    Assert-Test ($remoteMemory -match 'Concurrent machine C update') 'Retry lost the profile update.'
    $headBeforeRepeat = $remoteSha
    $repeatC = Run-Experience 'machine-c' $profileC
    Assert-Test ($repeatC.ExitCode -eq 0 -and $repeatC.Result.ok) 'Post-race idempotent retry failed.'
    Assert-Test ((& git --git-dir $origin rev-parse main).Trim() -eq $headBeforeRepeat) 'Post-race repeat created another remote revision.'

    'Experience flow passed: round-trip skill edits, repeat sync, preserved conflict and snapshots, push rejection, non-FF race retry, and auth/offline handling.'
} finally {
    $env:LOCALAPPDATA = $oldLocalAppData
    $env:PATH = $oldPath
    Remove-Item Env:TIIT_EXPERIENCE_TEST_PROFILE -ErrorAction SilentlyContinue
    Remove-Item Env:TIIT_EXPERIENCE_TEST_BARE -ErrorAction SilentlyContinue
    Remove-Item Env:TIIT_EXPERIENCE_TEST_MODE -ErrorAction SilentlyContinue
    Remove-Item Env:TIIT_EXPERIENCE_TEST_SHA -ErrorAction SilentlyContinue
    Remove-Item Env:TIIT_EXPERIENCE_TEST_RACE_WORK -ErrorAction SilentlyContinue
    Remove-Item Env:TIIT_EXPERIENCE_TEST_RACE_SHA -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $testRoot -PathType Container) {
        $resolved = (Resolve-Path -LiteralPath $testRoot).ProviderPath
        if (!$resolved.StartsWith($temporaryRoot, [StringComparison]::OrdinalIgnoreCase)) {
            throw 'Refusing to remove a fixture outside the temporary directory.'
        }
        Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue
    }
}
