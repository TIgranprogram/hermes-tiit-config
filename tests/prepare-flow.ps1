#requires -Version 5.1
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'prepare.ps1')

function Assert-Preparation([bool]$Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}

function Write-Fixture([string]$File, [string]$Contents = '') {
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $File))
    [IO.File]::WriteAllText($File, $Contents, [Text.UTF8Encoding]::new($true))
}

$temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\', '/')
$fixture = Join-Path $temp ('TIIT prepare ' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($fixture)
$localData = Join-Path $fixture 'local data'
$ownCheckout = Join-Path $fixture 'initial checkout'
$managedCheckout = Join-Path $localData 'Programs\Hermes-TIIT\app'
$bin = Join-Path $fixture 'Hermes bin'
$profile = Join-Path $fixture 'profiles\tiit'
$git = Join-Path $fixture 'portable Git'
$gcm = Join-Path $fixture 'portable GCM'
$shell = (Get-Process -Id $PID).Path
$canary = 'NOT-A-REAL-SECRET-prepare-fixture'
$baseEnvironment = @{
    LOCALAPPDATA = $localData
    HERMES_HOME = Join-Path $fixture 'inherited home'
    TIIT_FIXTURE = $fixture
    TIIT_HERMES_BIN = $bin
    TIIT_TEST_SHELL = $shell
    TIIT_TEST_GIT = $git
    TIIT_TEST_GCM = $gcm
    TIIT_CANARY = $canary
}

function Invoke-PreparationFixture([string]$Scenario, [string]$State, [string]$Action) {
    $environment = $baseEnvironment.Clone()
    $environment.TIIT_SCENARIO = $Scenario
    $scriptPath = Join-Path $ownCheckout 'prepare.ps1'
    $result = Invoke-TiitPrepareScript $shell $scriptPath 30 $environment
    Assert-Preparation ($result.Code -eq [int]($State -eq 'failed')) "$Scenario returned exit $($result.Code)."
    Assert-Preparation (!$result.ErrorText -and $result.Text -notmatch "[\r\n]|$canary") "$Scenario exposed additional output."
    $payload = ConvertFrom-Json -InputObject $result.Text
    Assert-Preparation ($payload.ok -eq ($State -ne 'failed') -and $payload.ready -eq ($State -eq 'ready') -and
        $payload.state -ceq $State -and $payload.nextAction -ceq $Action -and $payload.checks.Count -ge 1) "$Scenario returned an unexpected result ($($payload.state), $($payload.nextAction))."
    return $payload
}

try {
    Write-Fixture (Join-Path $ownCheckout 'panel.ps1') '# Fixture panel'
    Copy-Item -LiteralPath (Join-Path $repo 'prepare.ps1') -Destination $ownCheckout
    [void][IO.Directory]::CreateDirectory((Join-Path $ownCheckout 'packaging'))
    Copy-Item -LiteralPath (Join-Path $repo 'packaging\Launch.ps1') -Destination (Join-Path $ownCheckout 'packaging')
    foreach ($directory in $bin, $profile, $git, $gcm, $managedCheckout) {
        [void][IO.Directory]::CreateDirectory($directory)
    }
    [IO.File]::WriteAllText((Join-Path $bin 'hermes.cmd'), @'
@echo off
"%TIIT_TEST_SHELL%" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%~dp0fake-hermes.ps1" %*
exit /b %errorlevel%
'@, [Text.Encoding]::ASCII)
    Write-Fixture (Join-Path $bin 'fake-hermes.ps1') @'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::Error.WriteLine($env:TIIT_CANARY)
switch ($args -join ' ') {
    'profile info tiit' {
        $primary = if ($env:TIIT_SCENARIO -eq 'ownership-mismatch') { $env:TIIT_FIXTURE } else { (Get-Location).Path }
        [Console]::Out.WriteLine("Source:       $primary")
        exit 0
    }
    '-p tiit config get model --json' {
        $model = switch ($env:TIIT_SCENARIO) {
            'needs-model' { '""' }
            'model-corrupt' { 'not-json ' + $env:TIIT_CANARY }
            'provider-unsafe' { @{provider = $env:TIIT_CANARY; default = 'fixture-model'} | ConvertTo-Json -Compress }
            'provider-unrecognized' { '{"provider":"qwen-oauth","default":"fixture-model"}' }
            'legacy-model' { '"legacy-fixture-model"' }
            'api-missing' { '{"provider":"deepseek","default":"fixture-model"}' }
            'api-saved' { '{"provider":"openrouter","default":"fixture-model"}' }
            default { '{"provider":"openai-codex","default":"fixture-model"}' }
        }
        [Console]::Out.WriteLine($model)
        exit 0
    }
}
[IO.File]::WriteAllText((Join-Path $env:TIIT_FIXTURE 'unexpected-hermes'), ($args -join ' '))
exit 2
'@
    Write-Fixture (Join-Path $profile 'config.yaml') 'model: fixture'
    Write-Fixture (Join-Path $profile 'auth.json') ('{"sentinel":"' + $canary + '"}')
    $authHash = (Get-FileHash -LiteralPath (Join-Path $profile 'auth.json')).Hash
    $configHash = (Get-FileHash -LiteralPath (Join-Path $profile 'config.yaml')).Hash

    foreach ($checkout in $ownCheckout, $managedCheckout) {
        Write-Fixture (Join-Path $checkout 'Hermes-TIIT.cmd')
        Write-Fixture (Join-Path $checkout 'accounts.ps1') @'
param([string]$Action, [string]$Provider)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::Error.WriteLine($env:TIIT_CANARY)
if ($Action -ne 'Status' -or !$Provider -or $args.Count) { exit 2 }
[IO.File]::AppendAllLines((Join-Path $env:TIIT_FIXTURE 'auth-calls'), [string[]]@("$Action $Provider"))
if ($env:TIIT_SCENARIO -eq 'auth-unavailable') {
    [Console]::Out.WriteLine($env:TIIT_CANARY)
    exit 0
}
$state = switch ($env:TIIT_SCENARIO) {
    { $_ -in 'needs-auth', 'auth-before-tools', 'api-missing' } { 'missing' }
    'provider-unrecognized' { 'unsupported' }
    default { 'saved' }
}
[Console]::Out.WriteLine((@{ provider = $Provider; state = $state; message = $env:TIIT_CANARY } | ConvertTo-Json -Compress))
'@
        Write-Fixture (Join-Path $checkout 'setup.ps1') @'
param([string]$Action, [switch]$Pause)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
if ($Action -ne 'EnableAllTools' -or $Pause -or $args.Count) { exit 2 }
[IO.File]::AppendAllLines((Join-Path $env:TIIT_FIXTURE 'tools-calls'), [string[]]@($PSScriptRoot))
if ($env:TIIT_SCENARIO -in 'tools-pending', 'tools-before-sync', 'auth-before-tools') {
    [Console]::Error.WriteLine("Общие ограничения сохранены. $env:TIIT_CANARY")
    exit 1
}
[Console]::Out.WriteLine($env:TIIT_CANARY)
'@
        Write-Fixture (Join-Path $checkout 'experience.ps1') @'
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::Error.WriteLine($env:TIIT_CANARY)
$launchPaths = @($env:Path -split ';' | Where-Object { $_ -ne $PSHOME })
$orderedPaths = $launchPaths[0..2] -join ';'
$expectedPaths = @($env:TIIT_HERMES_BIN, $env:TIIT_TEST_GIT, $env:TIIT_TEST_GCM) -join ';'
$homeName = if ($env:TIIT_SCENARIO -eq 'legacy-home') { 'inherited home' } else { 'custom home' }
if ($orderedPaths -ne $expectedPaths -or $env:HERMES_HOME -ne (Join-Path $env:TIIT_FIXTURE $homeName)) {
    [Console]::Out.WriteLine('{"ok":false}')
    exit 1
}
[IO.File]::AppendAllLines((Join-Path $env:TIIT_FIXTURE 'sync-calls'), [string[]]@($PSScriptRoot))
if ($env:TIIT_SCENARIO -eq 'github-auth') {
    [Console]::Error.WriteLine('experience.ps1: remote-auth')
    [Console]::Out.WriteLine('{"ok":false}')
    exit 1
}
if ($env:TIIT_SCENARIO -in 'sync-failed', 'tools-before-sync') {
    [Console]::Out.WriteLine('{"ok":false}')
    exit 1
}
[Console]::Out.WriteLine((@{ ok = $true; message = $env:TIIT_CANARY } | ConvertTo-Json -Compress))
'@
    }

    Write-Fixture (Join-Path $ownCheckout 'install.ps1') @'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::Error.WriteLine($env:TIIT_CANARY)
[Console]::Out.WriteLine("TIIT-INSTALL $env:TIIT_CANARY")
if ($env:TIIT_SCENARIO -eq 'install-failed') {
    [Console]::Out.WriteLine("TIIT-INSTALL Переключите существующий клон Hermes TIIT на ветку main $env:TIIT_CANARY")
    exit 5
}
if ($env:TIIT_SCENARIO -eq 'install-failed-stderr') {
    [Console]::Error.WriteLine("TIIT-INSTALL Переключите существующий клон Hermes TIIT на ветку main $env:TIIT_CANARY")
    exit 5
}
if ($env:TIIT_SCENARIO -eq 'install-failed-unknown') {
    [Console]::Error.WriteLine("Unexpected failure $env:TIIT_CANARY")
    exit 6
}
$install = Join-Path $env:LOCALAPPDATA 'Programs\Hermes-TIIT'
[void][IO.Directory]::CreateDirectory($install)
$checkout = if ($env:TIIT_SCENARIO -eq 'canonical-restart') { Join-Path $install 'app' } else { $PSScriptRoot }
$state = @{
    checkout = $checkout
    hermesBin = $env:TIIT_HERMES_BIN
    gitDirectory = $env:TIIT_TEST_GIT
    gcmDirectory = $env:TIIT_TEST_GCM
    hermesHome = (Join-Path $env:TIIT_FIXTURE 'custom home')
}
if ($env:TIIT_SCENARIO -eq 'legacy-home') { $state.hermesHome = @{} }
if ($env:TIIT_SCENARIO -eq 'malformed-home') { $state.hermesHome = @{ invalid = $env:TIIT_CANARY } }
[IO.File]::WriteAllText((Join-Path $install 'launch.json'), ($state | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))
exit 0
'@

    $payload = Invoke-PreparationFixture 'install-failed' 'failed' 'None'
    Assert-Preparation ($payload.message -match 'ветку main' -and $payload.checks.Count -eq 1 -and
        !(Test-Path -LiteralPath (Join-Path $fixture 'sync-calls'))) 'Install failure was not safely actionable.'
    $payload = Invoke-PreparationFixture 'install-failed-stderr' 'failed' 'None'
    Assert-Preparation ($payload.message -match 'ветку main' -and $payload.message -notmatch $canary) 'A safe installer reason written to stderr was missed or leaked.'
    $payload = Invoke-PreparationFixture 'install-failed-unknown' 'failed' 'None'
    Assert-Preparation ($payload.message -match 'Setup.exe' -and $payload.message -notmatch $canary) 'An unknown installer failure lacked a safe next step or leaked details.'
    $missingShell = Join-Path $fixture 'missing powershell.exe'
    $launchFailure = Invoke-TiitPreparation $ownCheckout $localData $missingShell
    Assert-Preparation ($launchFailure.state -eq 'failed' -and $launchFailure.message -match 'Setup.exe' -and
        $launchFailure.message -notmatch $canary) 'A missing PowerShell executable did not produce safe actionable diagnostics.'
    $payload = Invoke-PreparationFixture 'ownership-mismatch' 'failed' 'None'
    Assert-Preparation ($payload.checks[-1].id -eq 'profile' -and
        !(Test-Path -LiteralPath (Join-Path $fixture 'sync-calls')) -and
        !(Test-Path -LiteralPath (Join-Path $fixture 'auth-calls')) -and
        !(Test-Path -LiteralPath (Join-Path $fixture 'tools-calls'))) 'A mismatched source proceeded with profile operations.'
    $payload = Invoke-PreparationFixture 'malformed-home' 'failed' 'None'
    Assert-Preparation ($payload.checks[-1].id -eq 'profile' -and
        !(Test-Path -LiteralPath (Join-Path $fixture 'auth-calls')) -and
        !(Test-Path -LiteralPath (Join-Path $fixture 'tools-calls')) -and
        !(Test-Path -LiteralPath (Join-Path $fixture 'sync-calls'))) 'An invalid Hermes home reached a profile operation.'
    $payload = Invoke-PreparationFixture 'legacy-home' 'ready' 'None'
    Assert-Preparation ($payload.checks[-1].id -eq 'sync' -and $payload.checks[-1].status -eq 'ok') 'A legacy empty Hermes home replaced the inherited home.'
    $payload = Invoke-PreparationFixture 'needs-model' 'needs_model' 'Model'
    Assert-Preparation ($payload.message -match 'Настроить модель' -and $payload.checks[-1].status -eq 'ok') 'A missing model blocked the independent private sync.'
    $payload = Invoke-PreparationFixture 'model-corrupt' 'needs_model' 'Model'
    $payload = Invoke-PreparationFixture 'needs-auth' 'needs_auth' 'Connect'
    Assert-Preparation ($payload.provider -ceq 'openai-codex' -and $payload.message -match 'Войти в браузере' -and
        $payload.checks[-1].status -eq 'ok') 'Missing authorization did not route to the correct provider.'
    $payload = Invoke-PreparationFixture 'provider-unrecognized' 'connection_unknown' 'Model'
    Assert-Preparation ($payload.provider -ceq 'qwen-oauth' -and $payload.message -match 'Модель сохранена.+Можно открыть чат') 'An existing provider and saved model were lost.'
    $payload = Invoke-PreparationFixture 'provider-unsafe' 'connection_unknown' 'Model'
    Assert-Preparation (!$payload.provider) 'The preparation result exposed an invalid provider value.'
    $payload = Invoke-PreparationFixture 'legacy-model' 'connection_unknown' 'Model'
    Assert-Preparation (!$payload.provider -and ($payload.checks | Where-Object id -eq 'model').status -eq 'ok') 'A saved legacy model was reported as missing.'
    $payload = Invoke-PreparationFixture 'api-missing' 'needs_auth' 'Model'
    $payload = Invoke-PreparationFixture 'auth-unavailable' 'connection_unknown' 'Model'
    $payload = Invoke-PreparationFixture 'api-saved' 'ready' 'None'
    $payload = Invoke-PreparationFixture 'all-ready' 'ready' 'None'
    Assert-Preparation ($payload.checks.Count -eq 6 -and @($payload.checks | Where-Object status -ne 'ok').Count -eq 0) 'Success omitted a required check.'
    $payload = Invoke-PreparationFixture 'tools-pending' 'tools_pending' 'Tools'
    Assert-Preparation (($payload.checks | Where-Object id -eq 'tools').status -eq 'pending' -and
        $payload.message -match 'Общие ограничения сохранены' -and $payload.checks[-1].status -eq 'ok') 'Tool restrictions blocked an independent check or were not reported.'
    $payload = Invoke-PreparationFixture 'tools-before-sync' 'tools_pending' 'Tools'
    Assert-Preparation ($payload.checks[-1].status -eq 'pending') 'The tools result omitted the independent sync outcome.'
    $payload = Invoke-PreparationFixture 'auth-before-tools' 'needs_auth' 'Connect'
    Assert-Preparation (($payload.checks | Where-Object id -eq 'tools').status -eq 'pending') 'The auth result omitted the independent tool outcome.'
    $payload = Invoke-PreparationFixture 'sync-failed' 'sync_pending' 'Sync'
    Assert-Preparation ($payload.checks[-1].id -eq 'sync' -and $payload.checks[-1].status -eq 'pending') 'Failed sync was not retryable.'
    $payload = Invoke-PreparationFixture 'github-auth' 'sync_pending' 'Sync'
    Assert-Preparation ($payload.checks[-1].id -eq 'github_auth' -and $payload.message -match 'Вход в GitHub') 'Missing GitHub auth did not identify the registered shortcut.'
    $payload = Invoke-PreparationFixture 'canonical-restart' 'restart_required' 'Restart'
    Assert-Preparation ($payload.launchPath -eq (Join-Path $managedCheckout 'Hermes-TIIT.cmd') -and
        (Get-Content -LiteralPath (Join-Path $fixture 'tools-calls') | Select-Object -Last 1) -eq $managedCheckout -and
        (Get-Content -LiteralPath (Join-Path $fixture 'sync-calls') | Select-Object -Last 1) -eq $managedCheckout) 'A fresh install did not use the canonical application.'
    Assert-Preparation (!(Test-Path -LiteralPath (Join-Path $fixture 'unexpected-hermes'))) 'Preparation started an unexpected Hermes command.'
    Assert-Preparation ((Get-FileHash -LiteralPath (Join-Path $profile 'auth.json')).Hash -eq $authHash -and
        (Get-FileHash -LiteralPath (Join-Path $profile 'config.yaml')).Hash -eq $configHash) 'The saved login or model fixture changed.'

    $waitScript = Join-Path $fixture 'wait child.ps1'
    Write-Fixture $waitScript 'Start-Sleep -Seconds 20'
    $elapsed = [Diagnostics.Stopwatch]::StartNew()
    $timedOut = Invoke-TiitPrepareScript $shell $waitScript 1
    Assert-Preparation ($timedOut.Code -eq 124 -and $elapsed.Elapsed.TotalSeconds -lt 10) 'A native child exceeded the preparation timeout.'
    Write-Output 'Preparation flow checks passed.'
} finally {
    $resolved = Get-Item -LiteralPath $fixture -Force -ErrorAction SilentlyContinue
    if ($resolved -and !$([bool]($resolved.Attributes -band [IO.FileAttributes]::ReparsePoint)) -and
        $resolved.Parent.FullName -eq $temp -and $resolved.Name -match '^TIIT prepare [0-9a-f]{32}$') {
        Remove-Item -LiteralPath $resolved.FullName -Recurse -Force
    }
}
