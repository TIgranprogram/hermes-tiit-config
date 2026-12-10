#requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$runtime = Join-Path $repoRoot 'runtime.ps1'
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('hermes-tiit-runtime-' + [guid]::NewGuid().ToString('N'))

function Assert-True([bool]$Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}

function Test-TiitExecutableDiscovery {
    $previousPath = $env:Path
    $previousLocalData = $env:LOCALAPPDATA
    $previousHermesHome = $env:HERMES_HOME
    try {
        $fixture = Join-Path $testRoot 'Windows discovery fixture'
        $env:Path = Join-Path $env:SystemRoot 'System32'
        $env:LOCALAPPDATA = Join-Path $fixture 'local application data'
        $env:HERMES_HOME = Join-Path $fixture 'custom Hermes home'
        $systemPath = $env:Path
        Initialize-TiitProcessEnvironment
        Assert-True (!(Get-Command hermes -CommandType Application -ErrorAction SilentlyContinue) -and $env:Path -eq $systemPath) 'An absent CLI changed PATH or was detected.'

        $defaultBin = Join-Path $env:LOCALAPPDATA 'hermes\bin'
        $customBin = Join-Path $env:HERMES_HOME 'bin'
        $fakeBin = Join-Path $fixture 'existing path'
        foreach ($bin in @($defaultBin, $customBin, $fakeBin)) {
            New-Item -ItemType Directory -Path $bin -Force | Out-Null
        }
        $sourceExe = Join-Path $env:SystemRoot 'System32\where.exe'
        $defaultExe = Join-Path $defaultBin 'hermes.exe'
        $customExe = Join-Path $customBin 'hermes.exe'
        Copy-Item -LiteralPath $sourceExe -Destination $defaultExe
        Initialize-TiitProcessEnvironment
        Assert-True ((Get-Command hermes -CommandType Application).Source -eq $defaultExe) 'Default Hermes CLI with spaces was not found.'
        $initializedPath = $env:Path
        Initialize-TiitProcessEnvironment
        Assert-True ($env:Path -eq $initializedPath) 'Reinitialization duplicated an existing PATH entry.'

        $env:Path = $systemPath
        Copy-Item -LiteralPath $sourceExe -Destination $customExe
        Initialize-TiitProcessEnvironment
        Assert-True ((Get-Command hermes -CommandType Application).Source -eq $customExe) 'Explicit HERMES_HOME did not win over the default directory.'

        $fakeCli = Join-Path $fakeBin 'hermes.cmd'
        [IO.File]::WriteAllText($fakeCli, '@exit /b 0', [Text.Encoding]::ASCII)
        $env:Path = "$fakeBin;$systemPath"
        $initializedPath = $env:Path
        Initialize-TiitProcessEnvironment
        Assert-True ((Get-Command hermes -CommandType Application).Source -eq $fakeCli -and $env:Path -eq $initializedPath) 'An existing CLI command from PATH was replaced.'
    } finally {
        $env:Path = $previousPath
        $env:LOCALAPPDATA = $previousLocalData
        $env:HERMES_HOME = $previousHermesHome
    }
}

try {
    New-Item -ItemType Directory -Path $testRoot -Force | Out-Null
    . $runtime
    Test-TiitExecutableDiscovery

    $install = Join-Path $testRoot 'install\hermes-agent'
    $tools = Join-Path (Split-Path -Parent $install) 'tools'
    $entry = 'python-fixture'
    $managedPython = Join-Path (Join-Path $tools $entry) 'python.exe'
    New-Item -ItemType Directory -Path (Split-Path -Parent $managedPython) -Force | Out-Null
    [IO.File]::WriteAllText($managedPython, 'not a Python executable')
    [IO.File]::WriteAllText((Join-Path $tools 'facts.json'), (@{packages=@{python=@{entry=$entry}}} | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
    New-Item -ItemType Directory -Path (Join-Path $install 'hermes_cli') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $install 'hermes_cli\config.py'), '# fixture')

    Assert-True (!(Test-TiitPython3 $managedPython)) 'A non-Python executable passed Python 3 validation.'
    $realValidator = ${function:Test-TiitPython3}
    $script:RuntimeExpectedPython = [IO.Path]::GetFullPath($managedPython)
    function Test-TiitPython3([string]$Executable) {
        return [string]::Equals([IO.Path]::GetFullPath($Executable), $script:RuntimeExpectedPython, [StringComparison]::OrdinalIgnoreCase)
    }
    $resolved = Get-TiitHermesPython $install
    Assert-True ([string]::Equals([IO.Path]::GetFullPath($resolved), $script:RuntimeExpectedPython, [StringComparison]::OrdinalIgnoreCase)) 'The tools/facts.json managed Python was not resolved.'
    Assert-True ((Get-TiitHermesPythonLayout $install $resolved) -eq 'Managed') 'The managed layout was not identified.'

    $junctionHome = Join-Path $testRoot 'junction-home'
    $junctionInstall = Join-Path $junctionHome 'hermes-agent'
    New-Item -ItemType Directory -Path $junctionInstall -Force | Out-Null
    $junctionTools = Join-Path $junctionHome 'tools'
    try {
        New-Item -ItemType Junction -Path $junctionTools -Target $tools -ErrorAction Stop | Out-Null
        Assert-True (!(Test-TiitRuntimeChildPath $junctionTools $entry 'python.exe')) 'A reparse-point tools root was accepted.'
        Assert-True (!(Get-TiitHermesPython $junctionInstall)) 'The resolver accepted a Python path through a reparse-point tools root.'
    } catch [System.UnauthorizedAccessException] {
        Write-Output 'Tools-root junction check skipped; junction creation was not permitted.'
    } catch [System.Management.Automation.RuntimeException] {
        if ($_.Exception.Message -notmatch 'privilege|access|junction|reparse|symbolic') { throw }
        Write-Output 'Tools-root junction check skipped; junction creation was not permitted.'
    }

    $legacyInstall = Join-Path $testRoot 'legacy\hermes-agent'
    $legacyPython = Join-Path $legacyInstall '.venv\Scripts\python.exe'
    New-Item -ItemType Directory -Path (Split-Path -Parent $legacyPython) -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $legacyInstall 'hermes_cli') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $legacyInstall 'hermes_cli\config.py'), '# fixture')
    [IO.File]::WriteAllText($legacyPython, 'fixture executable')
    $script:RuntimeExpectedPython = [IO.Path]::GetFullPath($legacyPython)
    $legacyResolved = Get-TiitHermesPython $legacyInstall
    Assert-True ([string]::Equals([IO.Path]::GetFullPath($legacyResolved), $script:RuntimeExpectedPython, [StringComparison]::OrdinalIgnoreCase)) 'The legacy venv Python was not resolved.'
    Assert-True ((Get-TiitHermesPythonLayout $legacyInstall $legacyResolved) -eq 'Legacy') 'The legacy layout was not identified.'

    Remove-Item -LiteralPath $legacyPython -Force
    $factsPath = Join-Path $tools 'facts.json'
    [IO.File]::WriteAllText($factsPath, (@{packages=@{python=@{entry='..\outside'}}} | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
    Assert-True (!(Get-TiitHermesPython $install)) 'A traversal entry escaped the tools directory.'

    $oldValidator = ${function:Test-TiitPython3}
    Set-Item -Path Function:Test-TiitPython3 -Value $realValidator
    $hermes = Get-Command hermes -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $realInstall = if ($hermes) { Get-TiitHermesInstallDirectory $hermes.Source } else { $null }
    $realPython = if ($realInstall) { Get-TiitHermesPython $realInstall } else { $null }
    if ($realPython) {
        Assert-True (Test-TiitPython3 $realPython) 'The resolved Hermes Python did not pass executable/version validation.'
        $realLayout = Get-TiitHermesPythonLayout $realInstall $realPython
        Assert-True ($realLayout -in 'Managed', 'Legacy') 'The installed Hermes runtime layout was not recognized.'

        $probe = Join-Path $testRoot 'managed-config-import.py'
        [IO.File]::WriteAllText($probe, "import hermes_cli.config`nprint('managed-config-import: ok')`n", [Text.UTF8Encoding]::new($false))
        $bootstrap = Get-TiitHermesBootstrapCode
        $bootstrapMode = if ($realLayout -eq 'Managed') { 'required' } else { 'legacy' }
        $result = Invoke-TiitRuntimeProcess $realPython @('-I', '-B', '-c', $bootstrap, $bootstrapMode, $realInstall, $probe) 30
        Assert-True ($result.Started -and !$result.TimedOut -and $result.ExitCode -eq 0 -and $result.Stdout -match 'managed-config-import: ok') 'Hermes bootstrap did not load hermes_cli.config for the managed runtime.'

        $legacyProbe = Join-Path $testRoot 'legacy-no-bootstrap.py'
        [IO.File]::WriteAllText($legacyProbe, "print('legacy-without-bootstrap: ok')`n", [Text.UTF8Encoding]::new($false))
        $legacyResult = Invoke-TiitRuntimeProcess $realPython @('-I', '-B', '-c', $bootstrap, 'legacy', (Join-Path $testRoot 'legacy-root'), $legacyProbe) 15
        Assert-True ($legacyResult.Started -and !$legacyResult.TimedOut -and $legacyResult.ExitCode -eq 0 -and $legacyResult.Stdout -match 'legacy-without-bootstrap: ok') 'A legacy venv without hermes_bootstrap.py was rejected.'

        if ($realLayout -eq 'Managed') {
            $missingBootstrap = Invoke-TiitRuntimeProcess $realPython @('-I', '-B', '-c', $bootstrap, 'required', (Join-Path $testRoot 'legacy-root'), $legacyProbe) 15
            Assert-True ($missingBootstrap.Started -and $missingBootstrap.ExitCode -ne 0) 'A managed runtime without its required bootstrap was accepted.'
        }
        Write-Output 'Installed Hermes discovery and managed bootstrap import passed.'
    } else {
        Write-Output 'Installed Hermes integration skipped; fixture layouts and validation passed.'
    }

    foreach ($candidate in @(Get-TiitSystemPythonCandidates)) {
        Assert-True (Test-TiitPython3 $candidate.Executable) 'A system fallback candidate was not validated as Python 3.'
    }
    Write-Output "Runtime discovery passed with PowerShell $($PSVersionTable.PSVersion)."
} finally {
    Remove-Item Function:Test-TiitPython3 -ErrorAction SilentlyContinue
    if ($realValidator) { Set-Item -Path Function:Test-TiitPython3 -Value $realValidator }
    Remove-Variable RuntimeExpectedPython -Scope Script -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $testRoot -PathType Container) {
        $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
        $resolvedRoot = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $testRoot).Path)
        if (!$resolvedRoot.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase)) { throw 'Refusing to remove a test directory outside TEMP.' }
        Remove-Item -LiteralPath $resolvedRoot -Recurse -Force
    }
}
