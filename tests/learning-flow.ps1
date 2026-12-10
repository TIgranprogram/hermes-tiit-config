#requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$temporaryRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
$testRoot = Join-Path $temporaryRoot ('hermes-tiit-learning-' + [guid]::NewGuid().ToString('N'))
$distribution = Join-Path $testRoot 'fixture distribution'
$fakeBin = Join-Path $testRoot 'fixture bin'
$project = Join-Path $testRoot 'fixture project'
$engine = (Get-Process -Id $PID).Path

function Assert-True([bool]$Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}

function Invoke-ChatFixture([string]$Mode) {
    $state = Join-Path $testRoot $Mode
    $profile = Join-Path $state 'profile'
    $skills = Join-Path $profile 'skills'
    $local = Join-Path $skills 'local-fixture'
    foreach ($directory in @($state, $profile, $skills, $local)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    [IO.File]::WriteAllText((Join-Path $profile 'distribution.yaml'), 'name: tiit')
    [IO.File]::WriteAllText((Join-Path $local 'SKILL.md'), 'known locally')

    $startInfo = New-Object Diagnostics.ProcessStartInfo
    $startInfo.FileName = $engine
    $startInfo.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Action Chat -Provider openai-codex -ModelId fixture-model' -f (Join-Path $distribution 'setup.ps1')
    $startInfo.WorkingDirectory = $project
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.EnvironmentVariables['PATH'] = "$fakeBin;$env:PATH"
    $startInfo.EnvironmentVariables['TIIT_LEARNING_TEST_ENGINE'] = $engine
    $startInfo.EnvironmentVariables['TIIT_LEARNING_TEST_DISTRIBUTION'] = $distribution
    $startInfo.EnvironmentVariables['TIIT_LEARNING_TEST_STATE'] = $state
    $startInfo.EnvironmentVariables['TIIT_LEARNING_TEST_MODE'] = $Mode
    $process = [Diagnostics.Process]::Start($startInfo)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (!$process.WaitForExit(25000)) {
            $process.Kill()
            throw "$Mode chat fixture exceeded 25 seconds."
        }
        Assert-True ($process.ExitCode -eq 0) ("$Mode chat failed ({0}): {1} {2}" -f $process.ExitCode, $stdout.Result, $stderr.Result)
    } finally {
        $process.Dispose()
    }
    $snapshotPath = Join-Path $state 'chat-start.json'
    Assert-True (Test-Path -LiteralPath (Join-Path $state 'before-chat.started') -PathType Leaf) "${Mode}: no startup sync request."
    Assert-True (Test-Path -LiteralPath $snapshotPath -PathType Leaf) "${Mode}: Hermes did not start."
    $snapshot = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($snapshotPath))
    Assert-True ($snapshot.local -and $snapshot.requested -and $snapshot.correctFolder -and $snapshot.correctModel) "${Mode}: local profile, startup sync request, workspace or model did not reach Hermes."
    Assert-True ($snapshot.imported -eq ($Mode -eq 'online')) "${Mode}: skill visibility at Hermes startup did not match sync outcome."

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

try {
    foreach ($directory in @($testRoot, $distribution, $fakeBin, $project)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    Copy-Item -LiteralPath (Join-Path $repoRoot 'setup.ps1') -Destination $distribution
    @'
$state = $env:TIIT_LEARNING_TEST_STATE
$profile = Join-Path $state 'profile'
$arguments = @($args)
if ($arguments[0] -eq 'profile' -and $arguments[1] -eq 'show') {
    "Path: $profile"
    exit 0
}
if ($arguments[0] -eq 'profile' -and $arguments[1] -eq 'info') {
    "Source: $env:TIIT_LEARNING_TEST_DISTRIBUTION"
    exit 0
}
if ($arguments[0] -ne '-p' -or $arguments[1] -ne 'tiit' -or $arguments[2] -ne '--cli') {
    [Console]::Error.WriteLine('Unexpected Hermes operation in the isolated fixture.')
    exit 2
}
$skills = Join-Path $profile 'skills'
[ordered]@{
    local = Test-Path -LiteralPath (Join-Path $skills 'local-fixture/SKILL.md') -PathType Leaf
    imported = Test-Path -LiteralPath (Join-Path $skills 'imported-fixture/SKILL.md') -PathType Leaf
    requested = Test-Path -LiteralPath (Join-Path $state 'before-chat.started') -PathType Leaf
    correctFolder = ($arguments[3] -eq '--in' -and $arguments[4] -eq (Get-Location).ProviderPath)
    correctModel = ($arguments[5] -eq '--provider' -and $arguments[6] -eq 'openai-codex' -and
                    $arguments[7] -eq '--model' -and $arguments[8] -eq 'fixture-model')
} | ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $state 'chat-start.json') -Encoding UTF8
[IO.File]::WriteAllText((Join-Path $state 'chat-completed'), 'completed')
exit 0
'@ | Set-Content -LiteralPath (Join-Path $fakeBin 'hermes-stub.ps1') -Encoding UTF8
    @'
@echo off
"%TIIT_LEARNING_TEST_ENGINE%" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%~dp0hermes-stub.ps1" %*
exit /b %errorlevel%
'@ | Set-Content -LiteralPath (Join-Path $fakeBin 'hermes.cmd') -Encoding ASCII
    @'
param([switch]$BeforeChat, [long]$ReadyAfterTicks)
$ErrorActionPreference = 'Stop'
$state = $env:TIIT_LEARNING_TEST_STATE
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
    "TIIT learning startup and post-exit sync passed with PowerShell $($PSVersionTable.PSVersion)."
} finally {
    if (Test-Path -LiteralPath $testRoot -PathType Container) {
        $resolved = (Resolve-Path -LiteralPath $testRoot).ProviderPath
        if (!$resolved.StartsWith($temporaryRoot, [StringComparison]::OrdinalIgnoreCase)) {
            throw 'Refusing to remove a fixture outside the temporary directory.'
        }
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
