# Shared Hermes CLI and Python discovery for the TIIT scripts.

function Initialize-TiitProcessEnvironment {
    if (Get-Command hermes -CommandType Application -ErrorAction SilentlyContinue) { return }

    $localData = $env:LOCALAPPDATA
    if ([string]::IsNullOrWhiteSpace($localData)) {
        $localData = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
    }
    $candidateRoots = @($env:HERMES_HOME)
    if ($localData) { $candidateRoots += Join-Path $localData 'hermes' }
    foreach ($candidateRoot in $candidateRoots) {
        if (!$candidateRoot -or ![IO.Path]::IsPathRooted($candidateRoot) -or
            !(Test-TiitRuntimeChildPath $candidateRoot 'bin' 'hermes.exe')) { continue }
        $bin = Join-Path ([IO.Path]::GetFullPath($candidateRoot)) 'bin'
        $env:Path = (@($bin, $env:Path) | Where-Object { $_ }) -join [IO.Path]::PathSeparator
        return
    }
}

function Quote-TiitRuntimeArgument([string]$Value) {
    if ($Value -notmatch '[\s"]') { return $Value }
    $builder = New-Object Text.StringBuilder
    [void]$builder.Append([char]34)
    $slashes = 0
    foreach ($character in $Value.ToCharArray()) {
        if ($character -eq '\') { $slashes++; continue }
        if ($character -eq '"') {
            [void]$builder.Append(('\' * (($slashes * 2) + 1)))
            [void]$builder.Append([char]34)
            $slashes = 0
            continue
        }
        if ($slashes) { [void]$builder.Append(('\' * $slashes)); $slashes = 0 }
        [void]$builder.Append($character)
    }
    if ($slashes) { [void]$builder.Append(('\' * ($slashes * 2))) }
    [void]$builder.Append([char]34)
    return $builder.ToString()
}

function Invoke-TiitRuntimeProcess([string]$FileName, [string[]]$Arguments, [int]$TimeoutSeconds = 8) {
    $startInfo = New-Object Diagnostics.ProcessStartInfo
    $startInfo.FileName = $FileName
    $startInfo.Arguments = (($Arguments | ForEach-Object { Quote-TiitRuntimeArgument ([string]$_) }) -join ' ')
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $process = $null
    try {
        $process = [Diagnostics.Process]::Start($startInfo)
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (!$process.WaitForExit($TimeoutSeconds * 1000)) {
            try { $process.Kill() } catch { }
            return [pscustomobject]@{ Started = $true; TimedOut = $true; ExitCode = -1; Stdout = ''; Stderr = '' }
        }
        [void][Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($stdoutTask, $stderrTask), 5000)
        return [pscustomobject]@{
            Started = $true
            TimedOut = $false
            ExitCode = $process.ExitCode
            Stdout = if ($stdoutTask.IsCompleted) { $stdoutTask.Result } else { '' }
            Stderr = if ($stderrTask.IsCompleted) { $stderrTask.Result } else { '' }
        }
    } catch {
        return [pscustomobject]@{ Started = $false; TimedOut = $false; ExitCode = -1; Stdout = ''; Stderr = '' }
    } finally {
        if ($process) { $process.Dispose() }
    }
}

function Test-TiitPython3([string]$Executable) {
    if (!$Executable -or $Executable -match '(?i)\\WindowsApps\\' -or
        [IO.Path]::GetExtension($Executable) -ine '.exe' -or
        !(Test-Path -LiteralPath $Executable -PathType Leaf)) { return $false }
    $version = Invoke-TiitRuntimeProcess $Executable @('--version') 8
    return ($version.Started -and !$version.TimedOut -and $version.ExitCode -eq 0 -and
        ([string]$version.Stdout + [string]$version.Stderr) -match '(?im)^Python\s+3\.')
}

function Test-TiitRuntimeChildPath([string]$Root, [string]$RelativePath, [string]$LeafName) {
    if (!$Root -or !$RelativePath -or [IO.Path]::IsPathRooted($RelativePath) -or
        $RelativePath -match '[:*?"<>|]' -or $RelativePath.Contains([char]0)) { return $false }
    $normalized = $RelativePath.Replace('/', '\')
    $parts = $normalized.Split([char]'\')
    if ($parts.Count -eq 0 -or @($parts | Where-Object { !$_ -or $_ -eq '.' -or $_ -eq '..' }).Count) { return $false }
    try {
        $rootPath = [IO.Path]::GetFullPath($Root).TrimEnd('\')
        if (!(Test-Path -LiteralPath $rootPath -PathType Container) -or
            ((Get-Item -LiteralPath $rootPath -Force -ErrorAction Stop).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { return $false }
        $leafPath = [IO.Path]::GetFullPath((Join-Path (Join-Path $rootPath $normalized) $LeafName))
        $prefix = $rootPath + '\'
        if (!$leafPath.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { return $false }
        $cursor = $rootPath
        foreach ($part in @($parts) + @($LeafName)) {
            $cursor = Join-Path $cursor $part
            if (!(Test-Path -LiteralPath $cursor -PathType Leaf) -and !(Test-Path -LiteralPath $cursor -PathType Container)) { return $false }
            $item = Get-Item -LiteralPath $cursor -Force -ErrorAction Stop
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { return $false }
        }
        return ((Get-Item -LiteralPath $leafPath -ErrorAction Stop).PSIsContainer -eq $false)
    } catch { return $false }
}

function Get-TiitHermesPython([string]$InstallDirectory) {
    if (!$InstallDirectory -or !(Test-Path -LiteralPath $InstallDirectory -PathType Container) -or
        ((Get-Item -LiteralPath $InstallDirectory -Force -ErrorAction SilentlyContinue).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { return }
    if (!(Test-Path -LiteralPath (Join-Path $InstallDirectory 'hermes_cli\config.py') -PathType Leaf)) { return }
    $candidates = New-Object 'System.Collections.Generic.List[string]'
    try {
        $toolsRoot = Join-Path (Split-Path -Parent ([IO.Path]::GetFullPath($InstallDirectory))) 'tools'
        $factsPath = Join-Path $toolsRoot 'facts.json'
        if (Test-Path -LiteralPath $factsPath -PathType Leaf) {
            $facts = [IO.File]::ReadAllText($factsPath, [Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
            $entry = [string]$facts.packages.python.entry
            if ($entry -and (Test-TiitRuntimeChildPath $toolsRoot $entry 'python.exe')) {
                $candidates.Add((Join-Path (Join-Path $toolsRoot ($entry.Replace('/', '\'))) 'python.exe'))
            }
        }
    } catch { }

    foreach ($relative in @('.venv\Scripts\python.exe', 'venv\Scripts\python.exe', 'Scripts\python.exe', 'python.exe')) {
        $candidateDirectory = Split-Path -Parent $relative
        $candidateLeaf = Split-Path -Leaf $relative
        if (!$candidateDirectory) {
            $candidate = Join-Path $InstallDirectory $relative
            if ((Test-Path -LiteralPath $candidate -PathType Leaf) -and
                ((Get-Item -LiteralPath $candidate -Force -ErrorAction SilentlyContinue).Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) {
                $candidates.Add($candidate)
            }
        } elseif (Test-TiitRuntimeChildPath $InstallDirectory $candidateDirectory $candidateLeaf) {
            $candidates.Add((Join-Path $InstallDirectory $relative))
        }
    }
    $seen = @{}
    foreach ($candidate in $candidates) {
        try { $key = [IO.Path]::GetFullPath($candidate).ToLowerInvariant() } catch { continue }
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        if (Test-TiitPython3 $candidate) { return $candidate }
    }
}

function Get-TiitHermesInstallDirectory([string]$HermesExecutable) {
    if (!$HermesExecutable) {
        $command = Get-Command hermes -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (!$command) { return }
        $HermesExecutable = $command.Source
    }
    $result = Invoke-TiitRuntimeProcess $HermesExecutable @('--version') 10
    if (!$result.Started -or $result.TimedOut -or $result.ExitCode -ne 0) { return }
    $match = [regex]::Match([string]$result.Stdout, '(?im)^Install directory:\s*(?<path>.+?)\s*$')
    if (!$match.Success) { return }
    $directory = $match.Groups['path'].Value.Trim().Trim('"')
    if (!(Test-Path -LiteralPath $directory -PathType Container)) { return }
    try { return [IO.Path]::GetFullPath($directory) } catch { return }
}

function Get-TiitHermesPythonLayout([string]$InstallDirectory, [string]$Executable) {
    if (!$InstallDirectory -or !$Executable) { return 'Legacy' }
    try {
        $toolsRoot = Join-Path (Split-Path -Parent ([IO.Path]::GetFullPath($InstallDirectory))) 'tools'
        $factsPath = Join-Path $toolsRoot 'facts.json'
        if (!(Test-Path -LiteralPath $factsPath -PathType Leaf)) { return 'Legacy' }
        $facts = [IO.File]::ReadAllText($factsPath, [Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
        $entry = [string]$facts.packages.python.entry
        if (!$entry -or !(Test-TiitRuntimeChildPath $toolsRoot $entry 'python.exe')) { return 'Legacy' }
        $managedPath = [IO.Path]::GetFullPath((Join-Path (Join-Path $toolsRoot ($entry.Replace('/', '\'))) 'python.exe'))
        if ([string]::Equals([IO.Path]::GetFullPath($Executable), $managedPath, [StringComparison]::OrdinalIgnoreCase)) { return 'Managed' }
    } catch { }
    return 'Legacy'
}

function Get-TiitHermesBootstrapCode {
    return "import os, runpy, sys; mode = sys.argv.pop(1); root = sys.argv.pop(1); os.environ.pop('PYTHONHOME', None); os.environ.pop('PYTHONPATH', None); os.environ.pop('VIRTUAL_ENV', None); sys.path.insert(0, root); bootstrap = os.path.join(root, 'hermes_bootstrap.py'); mode == 'required' and not os.path.isfile(bootstrap) and (_ for _ in ()).throw(RuntimeError('Hermes managed runtime bootstrap is missing')); (mode == 'required' or os.path.isfile(bootstrap)) and __import__('hermes_bootstrap'); script = sys.argv.pop(1); runpy.run_path(script, run_name='__main__')"
}

function Get-TiitSystemPythonCandidates {
    $seen = @{}
    foreach ($name in @('python', 'python3')) {
        $command = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (!$command -or $command.Source -match '(?i)\\WindowsApps\\') { continue }
        try { $key = [IO.Path]::GetFullPath($command.Source).ToLowerInvariant() } catch { continue }
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        if (Test-TiitPython3 $command.Source) {
            [pscustomobject]@{ Executable = $command.Source; Prefix = @() }
            return
        }
    }

    $launcher = Get-Command py -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (!$launcher) { return }
    $listed = Invoke-TiitRuntimeProcess $launcher.Source @('-0p') 10
    if (!$listed.Started -or $listed.TimedOut -or $listed.ExitCode -ne 0) { return }
    foreach ($match in [regex]::Matches([string]$listed.Stdout, '(?im)^.*?\s(?<path>[A-Z]:\\[^\r\n]*?python(?:w)?\.exe)\s*$')) {
        $candidate = $match.Groups['path'].Value.Trim()
        if ($candidate -match '(?i)\\WindowsApps\\' -or !(Test-TiitPython3 $candidate)) { continue }
        try { $key = [IO.Path]::GetFullPath($candidate).ToLowerInvariant() } catch { continue }
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        [pscustomobject]@{ Executable = $candidate; Prefix = @() }
        return
    }
}
