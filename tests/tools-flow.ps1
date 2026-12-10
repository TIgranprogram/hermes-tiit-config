#requires -Version 5.1
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\', '/')
$fixture = Join-Path $temp ('TIIT tools ' + [guid]::NewGuid().ToString('N'))
$checkout = Join-Path $fixture 'checkout'
$bin = Join-Path $fixture 'fake bin'
$profile = Join-Path $fixture 'profile'
$log = Join-Path $fixture 'commands.log'
$shell = (Get-Process -Id $PID).Path

function Assert-Tools([bool]$Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}

function Invoke-ToolsFixture([string]$Scenario, [int]$ExpectedCode, [string[]]$ExpectedCommands) {
    [IO.File]::WriteAllText($log, '')
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $shell
    $start.WorkingDirectory = $checkout
    $start.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Action EnableAllTools' -f (Join-Path $checkout 'setup.ps1')
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    $start.StandardErrorEncoding = $start.StandardOutputEncoding
    $start.EnvironmentVariables['Path'] = "$bin;$env:Path"
    $start.EnvironmentVariables['TIIT_TOOLS_TEST_ENGINE'] = $shell
    $start.EnvironmentVariables['TIIT_TOOLS_TEST_CASE'] = $Scenario
    $start.EnvironmentVariables['TIIT_TOOLS_TEST_FIXTURE'] = $fixture
    $child = [Diagnostics.Process]::Start($start)
    try {
        $child.StandardInput.Close()
        $stdout = $child.StandardOutput.ReadToEndAsync()
        $stderr = $child.StandardError.ReadToEndAsync()
        if (!$child.WaitForExit(20000)) {
            $child.Kill()
            throw "$Scenario exceeded the fixture deadline."
        }
        $unexpected = 'Unexpected native command|TEST-CREDENTIAL-CANARY'
        Assert-Tools ($child.ExitCode -eq $ExpectedCode -and ($stdout.Result + $stderr.Result) -notmatch $unexpected) `
            "$Scenario returned exit $($child.ExitCode) with an unexpected result. $($stderr.Result)"
        $actual = Get-Content -LiteralPath $log
        Assert-Tools (($actual -join '|') -ceq ($ExpectedCommands -join '|')) "$Scenario invoked unexpected commands: $actual"
        [pscustomobject]@{ Output = $stdout.Result; ErrorText = $stderr.Result }
    } finally { $child.Dispose() }
}

try {
    foreach ($directory in $checkout, $bin, $profile) { [void][IO.Directory]::CreateDirectory($directory) }
    Copy-Item -LiteralPath (Join-Path $repo 'setup.ps1'), (Join-Path $repo 'runtime.ps1') -Destination $checkout
    [IO.File]::WriteAllText((Join-Path $profile 'distribution.yaml'), 'name: tiit')
    [IO.File]::WriteAllText((Join-Path $profile 'config.yaml'), 'model: fixture-model')
    [IO.File]::WriteAllText((Join-Path $bin 'hermes.cmd'), @'
@echo off
"%TIIT_TOOLS_TEST_ENGINE%" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%~dp0fake-hermes.ps1" %*
exit /b %errorlevel%
'@, [Text.Encoding]::ASCII)
    [IO.File]::WriteAllText((Join-Path $bin 'fake-hermes.ps1'), @'
$fixture = $env:TIIT_TOOLS_TEST_FIXTURE
$scenario = $env:TIIT_TOOLS_TEST_CASE
$command = $args -join ' '
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
[IO.File]::AppendAllLines((Join-Path $fixture 'commands.log'), [string[]]@($command))
switch ($command) {
    'profile show tiit' {
        "Path: $(Join-Path $fixture 'profile')"
        exit 0
    }
    'profile info tiit' {
        $origin = if ($scenario -eq 'foreign') { $fixture } else { Join-Path $fixture 'checkout' }
        "Source: $origin"
        exit 0
    }
    '-p tiit config get platform_toolsets.cli --json' {
        if ($scenario -eq 'blocked-mcp') { '["no_mcp","terminal"]' }
        elseif ($scenario -eq 'legacy-blocked-mcp') { '"[''terminal'', ''no_mcp'']"' }
        else { '["terminal","mcp-fixture-server"]' }
        exit 0
    }
    '-p tiit config get agent.disabled_toolsets --json' {
        if ($scenario -eq 'global-restriction') { '["web"]' } else { '[]' }
        exit 0
    }
    '-p tiit tools list --platform cli' {
        if ($scenario -eq 'unrecognized-list') { 'Tools'; exit 0 }
        'Built-in toolsets (cli):'
        $esc = [char]27
        "  ${esc}[31m✗ disabled${esc}[0m  web  Web Search"
        "  ✓ enabled  terminal  Terminal"
        '      ⚠ process removed by agent.disabled_toolsets: terminal (fixture)'
        '  ✗ disabled  stt  Speech-to-Text'
        if ($scenario -eq 'malformed-row') { '  incompatible row' } else { '  ✗ disabled  future_builtin  Future tool' }
        ''
        'Plugin toolsets (cli):'
        '  ✗ disabled  untrusted_plugin  Plugin'
        ''
        'MCP servers:'
        '  private_mcp  [all tools enabled]'
        exit 0
    }
    '-p tiit tools enable --platform cli web terminal future_builtin' {
        if ($scenario -eq 'enable-error') {
            [Console]::Error.WriteLine('TEST-CREDENTIAL-CANARY')
            exit 17
        }
        if ($scenario -eq 'partial-receipt') {
            "✗ Unknown toolset 'future_builtin'"
            '✓ Enabled: web, terminal'
            exit 0
        }
        '✓ Enabled: terminal, future_builtin, web'
        exit 0
    }
}
[Console]::Error.WriteLine('Unexpected native command.')
exit 3
'@, [Text.UTF8Encoding]::new($true))

    $checks = @('profile show tiit', 'profile info tiit')
    $read = $checks + '-p tiit config get platform_toolsets.cli --json'
    $globalGuard = $read + '-p tiit config get agent.disabled_toolsets --json'
    $list = $globalGuard + '-p tiit tools list --platform cli'
    $write = $list + '-p tiit tools enable --platform cli web terminal future_builtin'

    $status = Invoke-ToolsFixture 'success' 0 $write
    Assert-Tools ($status.Output -match 'включены.*\(3\)' -and !$status.ErrorText) 'Success did not report the native receipt.'
    $status = Invoke-ToolsFixture 'foreign' 1 $checks
    Assert-Tools ($status.ErrorText -match 'принадлежит другому источнику') 'A foreign profile was not rejected.'
    $status = Invoke-ToolsFixture 'blocked-mcp' 1 $read
    Assert-Tools ($status.ErrorText -match 'Профиль tiit явно блокирует MCP') 'The explicit no_mcp setting was not protected.'
    $status = Invoke-ToolsFixture 'legacy-blocked-mcp' 1 $read
    Assert-Tools ($status.ErrorText -match 'Профиль tiit явно блокирует MCP') 'A legacy serialized no_mcp setting was not protected.'
    $status = Invoke-ToolsFixture 'global-restriction' 1 $globalGuard
    Assert-Tools ($status.ErrorText -match 'Общие ограничения сохранены') 'Other platforms were not protected from a global change.'
    $status = Invoke-ToolsFixture 'unrecognized-list' 1 $list
    $status = Invoke-ToolsFixture 'malformed-row' 1 $list
    $status = Invoke-ToolsFixture 'enable-error' 1 $write
    $status = Invoke-ToolsFixture 'partial-receipt' 1 $write
    Assert-Tools ($status.ErrorText -match 'не подтвердил включение') 'A partial native change reported success.'
    Assert-Tools ((Get-Content -LiteralPath (Join-Path $profile 'config.yaml') -Raw) -ceq 'model: fixture-model') 'The fixture model was overwritten.'
    Write-Output 'Tool preparation checks passed.'
} finally {
    $resolved = Get-Item -LiteralPath $fixture -Force -ErrorAction SilentlyContinue
    if ($resolved -and $resolved.Parent.FullName -eq $temp -and $resolved.Name -match '^TIIT tools [0-9a-f]{32}$' -and
        !($resolved.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        Remove-Item -LiteralPath $resolved.FullName -Recurse -Force
    }
}
