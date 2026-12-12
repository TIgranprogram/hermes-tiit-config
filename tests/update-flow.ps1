#requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $repoRoot 'packaging/DesktopShortcut.ps1')
Import-TiitShortcutApi
# Shell Link COM expands 8.3 paths on hosted Windows runners.
$tempRoot = [HermesTiit.WindowsShortcuts]::ExpandShortPath([IO.Path]::GetFullPath($env:TEMP)).TrimEnd('\')
$testRoot = Join-Path $tempRoot ('hermes-tiit-update-test-' + [guid]::NewGuid().ToString('N'))
$originalPath = $env:PATH
$originalHermesHome = $env:HERMES_HOME
$originalHermesLog = $env:HERMES_TEST_LOG
$originalTestDesktop = $env:TIIT_UPDATE_TEST_DESKTOP

function Invoke-TestGit([string]$Directory, [string[]]$Arguments) {
    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & git -C $Directory @Arguments 2>&1
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousPreference
    }
    if ($exitCode -ne 0) {
        throw "git $($Arguments -join ' ') failed ($exitCode): $($output -join ' ')"
    }
    return ($output -join "`n")
}

function Assert-True([bool]$Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}

function Run-Update([string]$Clone, [string]$ProfileHome, [string]$LogPath) {
    $env:HERMES_HOME = $ProfileHome
    $env:HERMES_TEST_LOG = $LogPath
    $executable = Join-Path $PSHOME 'powershell.exe'
    if (!(Test-Path -LiteralPath $executable -PathType Leaf)) { $executable = (Get-Process -Id $PID).Path }
    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & $executable -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $Clone 'update.ps1') 2>&1
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousPreference
    }
    $text = $output -join "`n"
    $jsonLine = @($text -split '\r?\n' | Where-Object { $_ -match '^\s*\{.*\}\s*$' } | Select-Object -Last 1)
    if (!$jsonLine) { throw "Updater returned no JSON (exit $exitCode): $text" }
    $result = ConvertFrom-Json -InputObject $jsonLine[0]
    return [pscustomobject]@{ ExitCode = $exitCode; Result = $result; Output = $text }
}

try {
    New-Item -ItemType Directory -Path $testRoot | Out-Null
    $seed = Join-Path $testRoot 'seed'
    $origin = Join-Path $testRoot 'origin.git'
    $cloneA = Join-Path $testRoot 'clone-a'
    $cloneB = Join-Path $testRoot 'clone with spaces'
    $cleanClone = Join-Path $testRoot 'clean update clone'
    $fakeBin = Join-Path $testRoot 'fake-bin'
    $homeA = Join-Path $testRoot 'hermes-home-a'
    $homeB = Join-Path $testRoot 'hermes-home-b'
    $alternateHome = Join-Path $testRoot 'hermes-home-alternate'
    $logA = Join-Path $testRoot 'hermes-a.log'
    $logB = Join-Path $testRoot 'hermes-b.log'
    $alternateLog = Join-Path $testRoot 'hermes-alternate.log'
    $cleanHome = Join-Path $testRoot 'hermes-home-clean'
    $cleanLog = Join-Path $testRoot 'hermes-clean.log'
    $failOnce = Join-Path $testRoot 'fail-next-profile-update'
    $interruptOnce = Join-Path $testRoot 'interrupt-next-profile-update'
    $interruptReady = Join-Path $testRoot 'interrupted-profile-write'
    $failInstallOnce = Join-Path $testRoot 'fail-first-install'
    $desktop = Join-Path $testRoot 'redirected desktop'
    $cleanDesktop = Join-Path $testRoot 'redirected clean desktop'
    $legacyDesktop = Join-Path $testRoot 'redirected legacy desktop'
    $env:TIIT_UPDATE_TEST_DESKTOP = $desktop
    foreach ($path in @($seed, $fakeBin, $desktop, $cleanDesktop, $legacyDesktop)) { New-Item -ItemType Directory -Path $path | Out-Null }

    $stub = @'
$ErrorActionPreference = 'Stop'
$argv = @($args)
if ($argv.Count -lt 2 -or $argv[0] -ne 'profile') { [Console]::Error.WriteLine('stub: unsupported command'); exit 2 }
$profile = Join-Path (Join-Path $env:HERMES_HOME 'profiles') 'tiit'
$sourceFile = Join-Path $profile '.stub-source'
function Get-OwnedPaths([string]$Source) {
    $manifestText = [IO.File]::ReadAllText((Join-Path $Source 'distribution.yaml'))
    $section = [regex]::Match($manifestText, '(?m)^distribution_owned:[ \t]*\r?\n(?<body>(?:^[ \t]+-[^\r\n]*(?:\r?\n|$))*)')
    if (!$section.Success) { return @('.git', 'AGENTS.md', 'LEAK-CANARY.txt') }
    $paths = @([regex]::Matches($section.Groups['body'].Value, '(?m)^\s*-\s*(?<path>[^#\r\n]+)') | ForEach-Object { $_.Groups['path'].Value.Trim() })
    return $paths
}
function Copy-OwnedPaths([string]$Source, [bool]$PreserveConfig) {
    foreach ($relative in (Get-OwnedPaths $Source)) {
        if ($PreserveConfig -and $relative -eq 'config.yaml') { continue }
        $from = Join-Path $Source $relative
        if (!(Test-Path -LiteralPath $from)) { continue }
        $to = Join-Path $profile $relative
        $parent = Split-Path -Parent $to
        if (!(Test-Path -LiteralPath $parent -PathType Container)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
        if (Test-Path -LiteralPath $from -PathType Container) {
            if (Test-Path -LiteralPath $to) { Remove-Item -LiteralPath $to -Recurse -Force }
            Copy-Item -LiteralPath $from -Destination $to -Recurse
        } else {
            Copy-Item -LiteralPath $from -Destination $to -Force
        }
    }
}
switch ($argv[1]) {
    'show' {
        if (!(Test-Path -LiteralPath $profile -PathType Container)) { [Console]::Out.WriteLine("Error: Profile 'tiit' does not exist."); exit 1 }
        [Console]::Out.WriteLine('Profile: tiit')
        [Console]::Out.WriteLine("Path:    $profile")
        exit 0
    }
    'info' {
        if (!(Test-Path -LiteralPath $sourceFile -PathType Leaf)) { [Console]::Out.WriteLine("Profile 'tiit' is not a distribution."); exit 0 }
        [Console]::Out.WriteLine('Distribution: tiit')
        [Console]::Out.WriteLine("Source:       $([IO.File]::ReadAllText($sourceFile))")
        exit 0
    }
    'install' {
        if (Test-Path -LiteralPath $profile) { [Console]::Error.WriteLine('stub: profile exists'); exit 1 }
        $source = $argv[2]
        New-Item -ItemType Directory -Path $profile -Force | Out-Null
        if ($env:HERMES_FAIL_FIRST_INSTALL -and (Test-Path -LiteralPath $env:HERMES_FAIL_FIRST_INSTALL)) {
            [IO.File]::WriteAllText((Join-Path $profile 'SOUL.md'), 'partial first install')
            Remove-Item -LiteralPath $env:HERMES_FAIL_FIRST_INSTALL -Force
            exit 7
        }
        Copy-OwnedPaths $source $false
        [IO.File]::WriteAllText($sourceFile, $source)
        Add-Content -LiteralPath $env:HERMES_TEST_LOG -Value 'install'
        exit 0
    }
    'update' {
        if (!(Test-Path -LiteralPath $sourceFile -PathType Leaf)) { [Console]::Error.WriteLine('stub: no installed source'); exit 1 }
        $fail = $env:HERMES_FAIL_NEXT_UPDATE -and (Test-Path -LiteralPath $env:HERMES_FAIL_NEXT_UPDATE)
        $interrupt = $env:HERMES_INTERRUPT_NEXT_UPDATE -and (Test-Path -LiteralPath $env:HERMES_INTERRUPT_NEXT_UPDATE)
        if ($fail -or $interrupt) {
            # Simulate several distribution writes before an error, including a
            # missing manifest from a partially completed native replacement.
            [IO.File]::WriteAllText((Join-Path $profile 'config.yaml'), 'partial-config')
            [IO.File]::WriteAllText((Join-Path $profile 'SOUL.md'), 'partial-soul')
            [IO.File]::WriteAllText((Join-Path $profile 'skills/project-start/SKILL.md'), 'partial-skill')
            [IO.File]::WriteAllText((Join-Path $profile '.tiit-learning-active'), 'partial-receipt')
            Remove-Item -LiteralPath (Join-Path $profile 'distribution.yaml')
        }
        if ($interrupt) {
            Remove-Item -LiteralPath $env:HERMES_INTERRUPT_NEXT_UPDATE -Force
            [IO.File]::WriteAllText($env:HERMES_INTERRUPT_READY, 'ready')
            Start-Sleep -Seconds 75
        }
        if ($fail) {
            Remove-Item -LiteralPath $env:HERMES_FAIL_NEXT_UPDATE -Force
            exit 7
        }
        $source = [IO.File]::ReadAllText($sourceFile)
        Copy-OwnedPaths $source $true
        Add-Content -LiteralPath $env:HERMES_TEST_LOG -Value 'update'
        exit 0
    }
    default { [Console]::Error.WriteLine('stub: unsupported profile action'); exit 2 }
}
'@
    [IO.File]::WriteAllText((Join-Path $fakeBin 'hermes-stub.ps1'), $stub, [Text.UTF8Encoding]::new($false))
    $shim = '@echo off' + "`r`n" + 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0hermes-stub.ps1" %*' + "`r`n" + 'exit /b %errorlevel%' + "`r`n"
    [IO.File]::WriteAllText((Join-Path $fakeBin 'hermes.cmd'), $shim, [Text.Encoding]::ASCII)
    $env:PATH = $fakeBin + ';' + $originalPath

    foreach ($relative in @('setup.ps1', 'runtime.ps1', 'update.ps1', 'distribution.yaml', 'config.yaml', 'SOUL.md', 'AGENTS.md')) {
        Copy-Item -LiteralPath (Join-Path $repoRoot $relative) -Destination (Join-Path $seed $relative)
    }
    $fixtureModule = Join-Path $fakeBin 'hermes_cli'
    [void][IO.Directory]::CreateDirectory($fixtureModule)
    [IO.File]::WriteAllText((Join-Path $fixtureModule '__init__.py'), '')
    $fixturePython = @'
import os
import subprocess
from pathlib import Path
from types import SimpleNamespace

def plan_install(source, work):
    return SimpleNamespace(target_dir=Path(os.environ["HERMES_HOME"]) / "profiles" / "tiit")

def install_distribution(source):
    subprocess.run(
        ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
         str(Path(__file__).parent.parent / "hermes-stub.ps1"), "profile", "install", source, "--yes"],
        check=True,
    )
    return plan_install(source, None)
'@
    [IO.File]::WriteAllText((Join-Path $fixtureModule 'profile_distribution.py'), $fixturePython)
    Add-Content -LiteralPath (Join-Path $seed 'runtime.ps1') -Value @'
function Get-TiitHermesInstallDirectory([string]$HermesExecutable) { return Split-Path -Parent $HermesExecutable }
function Get-TiitHermesPython([string]$InstallDirectory) {
    if (!(Test-Path -LiteralPath (Join-Path $InstallDirectory 'hermes_cli\profile_distribution.py'))) { return }
    return (Get-TiitSystemPythonCandidates | Select-Object -First 1).Executable
}
'@ -Encoding UTF8
    # Recreate the prior setup entry point without the desktop integration.
    # The original update.ps1 will still be executing when Git adds the new files.
    $initialSetup = Join-Path $seed 'setup.ps1'
    $setupText = [IO.File]::ReadAllText($initialSetup)
    $preShortcutSetup = $setupText -replace '(?ms)^        \. \(Join-Path \$PSScriptRoot ''packaging\\DesktopShortcut\.ps1''\).*?(?=^    } elseif \(\$Action -eq ''Sync''\))', ''
    Assert-True ($preShortcutSetup -cne $setupText) 'Could not recreate the setup entry point before desktop integration.'
    [IO.File]::WriteAllText($initialSetup, $preShortcutSetup, [Text.UTF8Encoding]::new($true))
    $seedSkill = Join-Path $seed 'skills/project-start'
    New-Item -ItemType Directory -Path $seedSkill -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $repoRoot 'skills/project-start/SKILL.md') -Destination $seedSkill
    Set-Content -LiteralPath (Join-Path $seed 'LEAK-CANARY.txt') -Value 'FAKE-CANARY-NOT-A-CREDENTIAL' -Encoding UTF8

    $null = Invoke-TestGit $testRoot @('init', '--bare', $origin)
    $null = Invoke-TestGit $seed @('init')
    $null = Invoke-TestGit $seed @('branch', '-M', 'main')
    $null = Invoke-TestGit $seed @('config', 'user.name', 'Hermes Update Test')
    $null = Invoke-TestGit $seed @('config', 'user.email', 'update-test@example.invalid')
    $null = Invoke-TestGit $seed @('config', 'core.autocrlf', 'false')
    $null = Invoke-TestGit $seed @('add', '--all')
    $null = Invoke-TestGit $seed @('add', '--force', 'LEAK-CANARY.txt')
    $null = Invoke-TestGit $seed @('commit', '-m', 'test baseline')
    $null = Invoke-TestGit $seed @('remote', 'add', 'origin', $origin)
    $null = Invoke-TestGit $seed @('push', '-u', 'origin', 'main')
    $null = Invoke-TestGit $testRoot @('clone', '--branch', 'main', $origin, $cloneA)
    $null = Invoke-TestGit $testRoot @('clone', '--branch', 'main', $origin, $cloneB)
    $null = Invoke-TestGit $testRoot @('clone', '--branch', 'main', $origin, $cleanClone)
    $null = Invoke-TestGit $cloneA @('config', 'user.name', 'Hermes Update Test')
    $null = Invoke-TestGit $cloneA @('config', 'user.email', 'update-test@example.invalid')

    [IO.File]::WriteAllText($failInstallOnce, '')
    $env:HERMES_FAIL_FIRST_INSTALL = $failInstallOnce
    $failedInstall = Run-Update $cloneA $homeA $logA
    Assert-True ($failedInstall.ExitCode -ne 0 -and !(Test-Path -LiteralPath $failInstallOnce) -and
        !(Test-Path -LiteralPath (Join-Path $homeA 'profiles/tiit'))) 'Interrupted first install left a partially published profile.'
    $firstA = Run-Update $cloneA $homeA $logA
    Assert-True ($firstA.ExitCode -eq 0 -and $firstA.Result.ok) 'Clone A did not install its first profile.'
    $firstB = Run-Update $cloneB $homeB $logB
    Assert-True ($firstB.ExitCode -eq 0 -and $firstB.Result.ok) 'Clone B did not install its first profile.'
    $firstAlternate = Run-Update $cloneB $alternateHome $alternateLog
    Assert-True ($firstAlternate.ExitCode -eq 0 -and $firstAlternate.Result.ok) 'Clone B did not install its alternate profile.'
    $firstClean = Run-Update $cleanClone $cleanHome $cleanLog
    Assert-True ($firstClean.ExitCode -eq 0 -and $firstClean.Result.ok) 'Clean clone did not install its first profile.'
    $profileB = Join-Path (Join-Path $homeB 'profiles') 'tiit'
    Assert-True (!(Test-Path -LiteralPath (Join-Path $profileB '.git'))) 'The source .git directory leaked into the profile.'
    Assert-True (!(Test-Path -LiteralPath (Join-Path $profileB 'AGENTS.md'))) 'AGENTS.md leaked into the profile.'
    Assert-True (!(Test-Path -LiteralPath (Join-Path $profileB 'LEAK-CANARY.txt'))) 'The canary file leaked into the profile.'

    $localConfig = Join-Path $profileB 'config.yaml'
    $localMemory = Join-Path $profileB 'memories/MEMORY.md'
    $userSkill = Join-Path $profileB 'skills/user-note/SKILL.md'
    New-Item -ItemType Directory -Path (Split-Path -Parent $localMemory) -Force | Out-Null
    New-Item -ItemType Directory -Path (Split-Path -Parent $userSkill) -Force | Out-Null
    [IO.File]::WriteAllText($localConfig, "local-config-keep`n")
    [IO.File]::WriteAllText($localMemory, "Verified local memory fixture.`n")
    [IO.File]::WriteAllText($userSkill, "user-skill-keep`n")
    $beforeConfig = (Get-FileHash -LiteralPath $localConfig -Algorithm SHA256).Hash
    $beforeMemory = (Get-FileHash -LiteralPath $localMemory -Algorithm SHA256).Hash
    $beforeSkill = (Get-FileHash -LiteralPath $userSkill -Algorithm SHA256).Hash
    $profileSoul = Join-Path $profileB 'SOUL.md'
    $profileManifest = Join-Path $profileB 'distribution.yaml'
    $profileSkill = Join-Path $profileB 'skills/project-start/SKILL.md'
    $profileReceipt = Join-Path $profileB '.tiit-learning-active'
    $beforeUpdate = @($localConfig, $profileSoul, $profileManifest, $profileSkill)
    $beforeUpdateHashes = @(Get-FileHash -LiteralPath $beforeUpdate | ForEach-Object Hash)

    $desktopShortcut = Join-Path $desktop 'Hermes TIIT.lnk'
    Assert-True (!(Test-Path -LiteralPath $desktopShortcut)) 'The previous setup unexpectedly created a desktop shortcut.'
    foreach ($directory in @('packaging', 'assets')) {
        New-Item -ItemType Directory -Path (Join-Path $cloneA $directory) | Out-Null
    }
    foreach ($relative in @('setup.ps1', 'panel.ps1', 'packaging/DesktopShortcut.ps1',
        'packaging/Shortcuts.cs', 'assets/Hermes-TIIT.ico')) {
        Copy-Item -LiteralPath (Join-Path $repoRoot $relative) -Destination (Join-Path $cloneA $relative) -Force
    }
    Add-Content -LiteralPath (Join-Path $cloneA 'packaging/DesktopShortcut.ps1') -Value @'
function Get-TiitDesktopDirectory([string]$DesktopDirectory) { return $env:TIIT_UPDATE_TEST_DESKTOP }
'@ -Encoding UTF8
    [IO.File]::AppendAllText((Join-Path $cloneA 'SOUL.md'), "`nupdate revision two`n")
    $null = Invoke-TestGit $cloneA @('add', '--all')
    $null = Invoke-TestGit $cloneA @('commit', '-m', 'publish revision two')
    $null = Invoke-TestGit $cloneA @('push', 'origin', 'main')
    $revisionTwo = Invoke-TestGit $cloneA @('rev-parse', 'HEAD')

    # The published updater already running during a fast-forward invokes the
    # new setup but records an unscoped receipt itself. Repeat using the new updater.
    $env:TIIT_UPDATE_TEST_DESKTOP = $legacyDesktop
    $env:HERMES_HOME = $homeA
    $env:HERMES_TEST_LOG = $logA
    $testShell = (Get-Process -Id $PID).Path
    $legacyOutput = & $testShell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $cloneA 'setup.ps1') -Update
    Assert-True ($LASTEXITCODE -eq 0) ('Setup launched by previous updater failed: ' + ($legacyOutput -join ' '))
    [IO.File]::WriteAllText((Join-Path $cloneA '.git/hermes-tiit-applied-revision'), $revisionTwo)
    $legacyRepeat = Run-Update $cloneA $homeA $logA
    Assert-True ($legacyRepeat.ExitCode -eq 0 -and $legacyRepeat.Result.revision -eq $revisionTwo -and
        @(Get-Content -LiteralPath $logA).Count -eq 2) 'The first launch after the legacy update applied the same release twice.'

    $env:TIIT_UPDATE_TEST_DESKTOP = $cleanDesktop
    # Intercept only the local transport; a successful attempt runs the real upload-pack.
    $transport = Join-Path $cleanClone '.git/test-upload-pack'
    $attempts = Join-Path $cleanClone '.git/fetch-attempts'
    $fixture = @'
cd "$(dirname "$0")" || exit 1
echo fetch >> fetch-attempts
if test -f denied; then
    echo 'Permission denied (publickey). Connection reset by peer' >&2
    exit 1
fi
if test -f offline; then
    echo 'fatal: Could not resolve host: example.invalid' >&2
    exit 1
fi
if test "$(wc -l < fetch-attempts)" -eq 1; then
    if test -f dirty; then echo keep > ../local-note; fi
    if test -f redirected; then git -C .. remote set-url origin ../origin.git || exit 1; fi
    echo 'fatal: Connection reset by peer' >&2
    exit 1
fi
exec git-upload-pack "$@"
'@
    [IO.File]::WriteAllText($transport, $fixture.Replace("`r", ''), [Text.Encoding]::ASCII)
    $null = Invoke-TestGit $cleanClone @('config', 'remote.origin.uploadpack', ("sh '" + $transport.Replace('\', '/') + "'"))
    foreach ($case in @('offline', 'denied')) {
        $flag = Join-Path $cleanClone ".git/$case"
        [IO.File]::WriteAllText($flag, '')
        $cached = Run-Update $cleanClone $cleanHome $cleanLog
        $expected = if ($case -eq 'offline') { 2 } else { 1 }
        Assert-True (@(Get-Content -LiteralPath $attempts).Count -eq $expected) "Wrong fetch count for $case."
        Assert-True ($cached.ExitCode -eq 0 -and $cached.Result.ok -and !$cached.Result.restartRequired -and
            $cached.Result.revision -eq $firstClean.Result.revision) "Cached revision not preserved for $case."
        Remove-Item -LiteralPath $flag, $attempts
    }
    foreach ($case in @('dirty', 'redirected')) {
        $flag = Join-Path $cleanClone ".git/$case"
        [IO.File]::WriteAllText($flag, '')
        $blocked = Run-Update $cleanClone $cleanHome $cleanLog
        Assert-True (@(Get-Content -LiteralPath $attempts).Count -eq 1) "Retried after checkout changed: $case."
        Assert-True ($blocked.ExitCode -ne 0 -and !$blocked.Result.ok -and
            (Invoke-TestGit $cleanClone @('rev-parse', 'HEAD')) -eq $firstClean.Result.revision -and
            @(Get-Content -LiteralPath $cleanLog).Count -eq 1) "Unsafe update after checkout changed: $case."
        if ($case -eq 'dirty') {
            $note = Join-Path $cleanClone 'local-note'
            Assert-True ((Get-Content -LiteralPath $note) -eq 'keep') 'Local change lost.'
            Remove-Item -LiteralPath $note
        } else {
            $null = Invoke-TestGit $cleanClone @('remote', 'set-url', 'origin', $origin)
        }
        Remove-Item -LiteralPath $flag, $attempts
    }
    $cleanUpdate = Run-Update $cleanClone $cleanHome $cleanLog
    Assert-True (@(Get-Content -LiteralPath $attempts).Count -eq 2) 'Expected exactly one retry after a transient fetch failure.'
    Assert-True ($cleanUpdate.ExitCode -eq 0 -and $cleanUpdate.Result.ok -and [bool]$cleanUpdate.Result.restartRequired -and
        $cleanUpdate.Result.revision -eq $revisionTwo) 'The previous updater could not apply the shortcut-bearing fast-forward.'
    Assert-True (Test-Path -LiteralPath (Join-Path $cleanDesktop 'Hermes TIIT.lnk') -PathType Leaf) 'The first successful fast-forward did not create its shortcut.'
    $env:TIIT_UPDATE_TEST_DESKTOP = $desktop
    [IO.File]::WriteAllText($failOnce, 'fail one profile update')
    $env:HERMES_FAIL_NEXT_UPDATE = $failOnce
    $failedApply = Run-Update $cloneB $homeB $logB
    Assert-True ($failedApply.ExitCode -ne 0 -and !$failedApply.Result.ok) 'Injected profile failure did not fail the update.'
    Assert-True ([bool]$failedApply.Result.restartRequired) 'Failed profile apply lost the restart requirement after fast-forward.'
    Assert-True (!(Test-Path -LiteralPath $desktopShortcut)) 'A shortcut was written when profile apply failed.'
    $markers = @(Get-ChildItem -LiteralPath (Join-Path $cloneB '.git') -Filter 'hermes-tiit-applied-revision-*')
    Assert-True ($markers.Count -eq 2 -and @($markers | Where-Object {
        ([IO.File]::ReadAllText($_.FullName)).Trim() -eq $revisionTwo
    }).Count -eq 0) 'Failed apply was incorrectly recorded as complete.'
    $restoredHashes = @(Get-FileHash -LiteralPath $beforeUpdate | ForEach-Object Hash)
    Assert-True (($restoredHashes -join ',') -ceq ($beforeUpdateHashes -join ',')) 'Partial writes were not rolled back.'
    Assert-True (!(Test-Path -LiteralPath $profileReceipt)) 'A file created by the failed update was left in the profile.'
    $journal = Join-Path $homeB 'profiles/.tiit-update-pending'
    Assert-True (!(Test-Path -LiteralPath $journal)) 'A completed rollback left an active journal.'

    [IO.File]::WriteAllText($interruptOnce, '')
    $env:HERMES_INTERRUPT_NEXT_UPDATE = $interruptOnce
    $env:HERMES_INTERRUPT_READY = $interruptReady
    $interruptShell = (Get-Process -Id $PID).Path
    $interrupted = Start-Process -FilePath $interruptShell -ArgumentList (
        '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}"' -f (Join-Path $cloneB 'update.ps1')
    ) -WindowStyle Hidden -PassThru
    try {
        $deadline = [Diagnostics.Stopwatch]::StartNew()
        while (!(Test-Path -LiteralPath $interruptReady) -and !$interrupted.HasExited -and $deadline.Elapsed.TotalSeconds -lt 40) {
            Start-Sleep -Milliseconds 100
        }
        Assert-True ((Test-Path -LiteralPath $interruptReady) -and !(Test-Path -LiteralPath $profileManifest) -and
            (Test-Path -LiteralPath $journal -PathType Container)) 'Interrupted update fixture did not reach a partial write.'
        $competing = Run-Update $cloneB $homeB $logB
        Assert-True ($competing.ExitCode -ne 0 -and $competing.Output -match 'update-lock-busy') 'Concurrent updater reached the partial profile.'
        $previousPreference = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $null = & $interruptShell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $cloneB 'setup.ps1') -Update 2>&1
            Assert-True ($LASTEXITCODE -ne 0 -and !(Test-Path -LiteralPath $profileManifest)) 'Direct setup bypassed the profile lock.'
        } finally { $ErrorActionPreference = $previousPreference }
        $otherCheckout = Run-Update $cloneA $homeB $logB
        Assert-True ($otherCheckout.ExitCode -ne 0 -and !(Test-Path -LiteralPath $profileManifest)) 'A different checkout recovered a foreign profile.'
    } finally {
        if (!$interrupted.HasExited) { & (Join-Path $env:SystemRoot 'System32/taskkill.exe') /PID $interrupted.Id /T /F | Out-Null }
        Assert-True ($interrupted.WaitForExit(10000)) 'Interrupted updater tree did not exit.'
        $interrupted.Dispose()
    }

    $journalBackup = Join-Path $journal '1'
    $backupBytes = [IO.File]::ReadAllBytes($journalBackup)
    [IO.File]::WriteAllText($journalBackup, 'invalid backup')
    $invalidRecovery = Run-Update $cloneB $homeB $logB
    Assert-True ($invalidRecovery.ExitCode -ne 0 -and !(Test-Path -LiteralPath $profileManifest) -and
        (Test-Path -LiteralPath $journal)) 'Corrupt backup was accepted or changed the live profile.'
    [IO.File]::WriteAllBytes($journalBackup, $backupBytes)

    $updateB = Run-Update $cloneB $homeB $logB
    Assert-True ($updateB.ExitCode -eq 0 -and $updateB.Result.ok) 'Clone B failed to apply the fast-forward update.'
    Assert-True (!( [bool]$updateB.Result.restartRequired)) 'A retry without a new checkout update incorrectly requested a restart.'
    Assert-True ($updateB.Result.revision -eq $revisionTwo) 'Updater reported the wrong applied revision.'
    Assert-True (Test-Path -LiteralPath $desktopShortcut -PathType Leaf) 'The previous updater did not create the desktop shortcut via the new setup.'
    . (Join-Path $cloneB 'packaging/DesktopShortcut.ps1')
    Import-TiitShortcutApi
    $shortcut = [HermesTiit.WindowsShortcuts]::Read($desktopShortcut)
    $desktopShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $desktopArguments = '-NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}"' -f (Join-Path $cloneB 'panel.ps1')
    Assert-True ($shortcut.Arguments -ceq $desktopArguments -and (Test-TiitShortcutPath $shortcut.TargetPath $desktopShell) -and
        (Test-TiitShortcutPath $shortcut.IconPath (Join-Path $cloneB 'assets/Hermes-TIIT.ico'))) 'The desktop shortcut points at the wrong checkout or icon.'
    $shortcutHash = (Get-FileHash -LiteralPath $desktopShortcut).Hash
    Assert-True ((Get-Content -LiteralPath (Join-Path $profileB 'SOUL.md') -Raw) -match 'update revision two') 'Profile payload was not refreshed.'
    Assert-True ((Get-FileHash -LiteralPath $localConfig -Algorithm SHA256).Hash -eq $beforeConfig) 'Local config was not preserved.'
    Assert-True ((Get-FileHash -LiteralPath $localMemory -Algorithm SHA256).Hash -eq $beforeMemory) 'Local memory was not preserved.'
    Assert-True ((Get-FileHash -LiteralPath $userSkill -Algorithm SHA256).Hash -eq $beforeSkill) 'The user skill was not preserved.'
    $updateCount = @(Get-Content -LiteralPath $logB | Where-Object { $_ -eq 'update' }).Count

    $repeatB = Run-Update $cloneB $homeB $logB
    Assert-True ($repeatB.ExitCode -eq 0 -and $repeatB.Result.ok) 'Repeated update did not succeed cleanly.'
    Assert-True ((Get-FileHash -LiteralPath $desktopShortcut).Hash -eq $shortcutHash) 'Repeated updates changed the shortcut.'
    Assert-True (!(Test-Path -LiteralPath $logB) -or @((Get-Content -LiteralPath $logB | Where-Object { $_ -eq 'update' })).Count -eq $updateCount) 'Repeated update reapplied the profile unnecessarily.'

    $alternateUpdate = Run-Update $cloneB $alternateHome $alternateLog
    Assert-True ($alternateUpdate.ExitCode -eq 0 -and $alternateUpdate.Result.revision -eq $revisionTwo -and
        (Get-Content -LiteralPath (Join-Path $alternateHome 'profiles/tiit/SOUL.md') -Raw) -match 'update revision two' -and
        @(Get-Content -LiteralPath $alternateLog).Count -eq 2) 'The marker for one profile skipped updating another profile from the same checkout.'

    $foreignHome = Join-Path $testRoot 'hermes-home-foreign'
    $foreignProfile = Join-Path (Join-Path $foreignHome 'profiles') 'tiit'
    New-Item -ItemType Directory -Path $foreignProfile -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $foreignProfile 'distribution.yaml'), "name: tiit`n")
    [IO.File]::WriteAllText((Join-Path $foreignProfile '.stub-source'), (Join-Path $testRoot 'other-source'))
    $foreignData = Join-Path $foreignProfile 'keep.txt'
    [IO.File]::WriteAllText($foreignData, 'foreign profile must remain untouched')
    $foreignHash = (Get-FileHash -LiteralPath $foreignData -Algorithm SHA256).Hash
    $env:HERMES_HOME = $foreignHome
    $env:HERMES_TEST_LOG = $logB
    $psExe = Join-Path $PSHOME 'powershell.exe'
    if (!(Test-Path -LiteralPath $psExe -PathType Leaf)) { $psExe = (Get-Process -Id $PID).Path }
    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $setupOutput = & $psExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $cloneB 'setup.ps1') -Update 2>&1
        $setupExitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousPreference
    }
    Assert-True ($setupExitCode -ne 0) 'setup.ps1 accepted a foreign profile.'
    Assert-True ((Get-FileHash -LiteralPath $foreignData -Algorithm SHA256).Hash -eq $foreignHash) 'A foreign profile was modified.'
    Assert-True ((Get-Content -LiteralPath $logB | Where-Object { $_ -in 'install', 'update' }).Count -eq 2) 'The foreign-profile check invoked a profile write.'
    Remove-Item Env:HERMES_FAIL_NEXT_UPDATE -ErrorAction SilentlyContinue

    Write-Output 'PASS: first install and retry after interruption, bounded fetch retry, offline fallback, access refusal, checkout guards, fast-forward shortcut, partial-apply rollback, interrupted-update recovery, corrupt snapshot refusal, competing updater refusal, idempotence, allowlist isolation, foreign-profile refusal, and local data preservation.'
} finally {
    $env:PATH = $originalPath
    if ($null -eq $originalHermesHome) { Remove-Item Env:HERMES_HOME -ErrorAction SilentlyContinue } else { $env:HERMES_HOME = $originalHermesHome }
    if ($null -eq $originalHermesLog) { Remove-Item Env:HERMES_TEST_LOG -ErrorAction SilentlyContinue } else { $env:HERMES_TEST_LOG = $originalHermesLog }
    $env:TIIT_UPDATE_TEST_DESKTOP = $originalTestDesktop
    Remove-Item Env:HERMES_FAIL_NEXT_UPDATE -ErrorAction SilentlyContinue
    Remove-Item Env:HERMES_FAIL_FIRST_INSTALL -ErrorAction SilentlyContinue
    Remove-Item Env:HERMES_INTERRUPT_NEXT_UPDATE, Env:HERMES_INTERRUPT_READY -ErrorAction SilentlyContinue
    $testFull = [IO.Path]::GetFullPath($testRoot)
    $tempFull = $tempRoot + '\'
    if ($testFull.StartsWith($tempFull, [StringComparison]::OrdinalIgnoreCase) -and (Split-Path -Leaf $testFull) -like 'hermes-tiit-update-test-*') {
        Remove-Item -LiteralPath $testFull -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# GitHub Actions evaluates $LASTEXITCODE after dot-sourcing a PowerShell step. Expected
# negative cases above can leave it nonzero even though every assertion and cleanup succeeded.
exit 0
