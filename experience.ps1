#requires -Version 5.1
[CmdletBinding()]
param(
    [switch]$BeforeChat,
    [long]$ReadyAfterTicks
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$script:Utf8NoBom = [Text.UTF8Encoding]::new($false)
$script:RepoRoot = [IO.Path]::GetFullPath($PSScriptRoot)
$script:PrivateName = 'TIgranprogram/hermes-tiit-experience'
$script:PrivateId = 1491235489
$script:PrivateOwner = 'TIgranprogram'
$script:PrivateUrl = 'https://github.com/TIgranprogram/hermes-tiit-experience.git'
$script:ApiRoot = 'https://api.github.com'
$script:Git = $null
$script:LockStream = $null
$script:SafeGitConfig = $null
$script:HooksDirectory = $null
$script:ExperienceRoot = $null
$script:StorePath = $null
$script:StatePath = $null
$script:PendingPath = $null
$script:ShippedSkillRoots = @()

if ([Console]::IsOutputRedirected -and [Console]::IsErrorRedirected) {
    [Console]::OutputEncoding = $script:Utf8NoBom
}

function Write-ExperienceResult([bool]$Ok, [string]$Message) {
    [Console]::Out.WriteLine((([ordered]@{ ok = $Ok; message = $Message }) | ConvertTo-Json -Compress -Depth 3))
}

function Write-ExperienceDiagnostic([string]$Code) {
    [Console]::Error.WriteLine("experience.ps1: $Code")
}

function Quote-ProcessArgument([string]$Value) {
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

function Stop-ProcessTree([Diagnostics.Process]$Target, [string]$WorkingDirectory) {
    if (!$Target -or $Target.HasExited) { return }
    $taskkill = Join-Path $env:SystemRoot 'System32\taskkill.exe'
    if (Test-Path -LiteralPath $taskkill -PathType Leaf) {
        $killer = $null
        try {
            $startInfo = New-Object Diagnostics.ProcessStartInfo
            $startInfo.FileName = $taskkill
            $startInfo.Arguments = '/PID ' + $Target.Id + ' /T /F'
            $startInfo.WorkingDirectory = $WorkingDirectory
            $startInfo.UseShellExecute = $false
            $startInfo.CreateNoWindow = $true
            $startInfo.RedirectStandardInput = $true
            $startInfo.RedirectStandardOutput = $true
            $startInfo.RedirectStandardError = $true
            $killer = [Diagnostics.Process]::Start($startInfo)
            $killer.StandardInput.Close()
            $stdoutTask = $killer.StandardOutput.ReadToEndAsync()
            $stderrTask = $killer.StandardError.ReadToEndAsync()
            if (!$killer.WaitForExit(5000)) { $killer.Kill(); [void]$killer.WaitForExit(1000) }
            if ($killer.HasExited) { [void][Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($stdoutTask, $stderrTask), 1000) }
        } catch { }
        finally { if ($killer) { $killer.Dispose() } }
    }
    try { if (!$Target.HasExited) { $Target.Kill() } } catch [InvalidOperationException] { }
    try { [void]$Target.WaitForExit(3000) } catch { }
}

function Invoke-CapturedProcess(
    [string]$FileName,
    [string[]]$Arguments,
    [string]$WorkingDirectory,
    [int]$TimeoutSeconds = 30,
    [string]$StandardInput = '',
    [switch]$UseSafeGitEnvironment
) {
    $startInfo = New-Object Diagnostics.ProcessStartInfo
    $startInfo.FileName = $FileName
    $startInfo.Arguments = (($Arguments | ForEach-Object { Quote-ProcessArgument $_ }) -join ' ')
    $startInfo.WorkingDirectory = $WorkingDirectory
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.StandardOutputEncoding = $script:Utf8NoBom
    $startInfo.StandardErrorEncoding = $script:Utf8NoBom
    $startInfo.EnvironmentVariables['GIT_TERMINAL_PROMPT'] = '0'
    $startInfo.EnvironmentVariables['GCM_INTERACTIVE'] = 'Never'
    $startInfo.EnvironmentVariables['GH_PROMPT_DISABLED'] = '1'
    $startInfo.EnvironmentVariables['GH_NO_UPDATE_NOTIFIER'] = '1'
    $startInfo.EnvironmentVariables.Remove('GH_TOKEN')
    $startInfo.EnvironmentVariables.Remove('GITHUB_TOKEN')
    if ($UseSafeGitEnvironment) {
        foreach ($key in @($startInfo.EnvironmentVariables.Keys)) {
            if ($key -match '^GIT_') { $startInfo.EnvironmentVariables.Remove($key) }
        }
        $startInfo.EnvironmentVariables['GIT_CONFIG_NOSYSTEM'] = '1'
        $startInfo.EnvironmentVariables['GIT_CONFIG_GLOBAL'] = $script:SafeGitConfig
        $startInfo.EnvironmentVariables['GIT_TERMINAL_PROMPT'] = '0'
        $startInfo.EnvironmentVariables['GCM_INTERACTIVE'] = 'Never'
    }

    $process = $null
    try {
        $process = [Diagnostics.Process]::Start($startInfo)
        if ($StandardInput) { $process.StandardInput.Write($StandardInput) }
        $process.StandardInput.Close()
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (!$process.WaitForExit($TimeoutSeconds * 1000)) {
            Stop-ProcessTree $process $WorkingDirectory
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

function Get-RelativePath([string]$Root, [string]$Path) {
    $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    $pathFull = [IO.Path]::GetFullPath($Path)
    if (!$pathFull.StartsWith($rootFull, [StringComparison]::OrdinalIgnoreCase)) { return $null }
    return $pathFull.Substring($rootFull.Length).Replace('\', '/')
}

function Assert-NoReparsePoint([string]$Path, [switch]$AllowMissing) {
    try { $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop } catch [System.Management.Automation.ItemNotFoundException] {
        if ($AllowMissing) { return }
        throw
    }
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'reparse-point' }
}

function Assert-NoReparseAncestors([string]$Path, [string]$Boundary) {
    $current = [IO.Path]::GetFullPath($Path)
    $boundaryFull = [IO.Path]::GetFullPath($Boundary).TrimEnd('\', '/')
    if (!$current.StartsWith($boundaryFull + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) { throw 'unsafe-store-location' }
    while ($current.StartsWith($boundaryFull, [StringComparison]::OrdinalIgnoreCase)) {
        if (Test-Path -LiteralPath $current) { Assert-NoReparsePoint $current }
        if ([string]::Equals($current, $boundaryFull, [StringComparison]::OrdinalIgnoreCase)) { break }
        $parent = Split-Path -Parent $current
        if (!$parent -or $parent -eq $current) { throw 'unsafe-store-location' }
        $current = $parent
    }
}

function Assert-NoReparsePointsInTree([string]$Root) {
    Assert-NoReparsePoint $Root
    foreach ($item in (Get-ChildItem -LiteralPath $Root -Force -Recurse -ErrorAction Stop)) {
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'reparse-point' }
    }
}

function Invoke-Git([string]$WorkingDirectory, [string[]]$Arguments, [int]$TimeoutSeconds = 30) {
    $commonArguments = @(
        '-c', 'credential.helper=',
        '-c', 'credential.helper=manager',
        '-c', 'credential.https://github.com.username=TIgranprogram',
        '-c', ('core.hooksPath=' + $script:HooksDirectory),
        '-c', 'core.fsmonitor=false',
        '-c', 'core.longpaths=true',
        '-c', 'core.autocrlf=false',
        '-c', 'core.attributesFile=NUL',
        '-c', 'submodule.recurse=false',
        '-c', 'protocol.file.allow=always'
    )
    return Invoke-CapturedProcess $script:Git.Source ($commonArguments + @('-C', $WorkingDirectory) + $Arguments) $script:ExperienceRoot $TimeoutSeconds '' -UseSafeGitEnvironment
}

function Get-GitText([string]$WorkingDirectory, [string[]]$Arguments) {
    $result = Invoke-Git $WorkingDirectory $Arguments 30
    if (!$result.Started -or $result.TimedOut -or $result.ExitCode -ne 0) { return $null }
    return ([string]$result.Stdout).Trim()
}

function Test-CommitHash([string]$Value) {
    return $Value -match '^[0-9a-fA-F]{40,64}$'
}

function Get-GitCredentialToken {
    $input = "protocol=https`nhost=github.com`npath=TIgranprogram/hermes-tiit-experience.git`nusername=TIgranprogram`n`n"
    $result = Invoke-CapturedProcess $script:Git.Source @('-c', 'credential.helper=', '-c', 'credential.helper=manager', '-c', 'credential.https://github.com.username=TIgranprogram', 'credential', 'fill') $script:ExperienceRoot 20 $input -UseSafeGitEnvironment
    if (!$result.Started -or $result.TimedOut -or $result.ExitCode -ne 0) { return $null }
    $match = [regex]::Match([string]$result.Stdout, '(?m)^password=(?<token>[^\r\n]+)\r?$')
    if (!$match.Success) { return $null }
    return $match.Groups['token'].Value
}

function Invoke-GitHubGet([string]$Path, [string]$Token) {
    $request = $null
    $response = $null
    try {
        $request = [Net.HttpWebRequest]::Create($script:ApiRoot + $Path)
        $request.Method = 'GET'
        $request.Accept = 'application/vnd.github+json'
        $request.UserAgent = 'Hermes-TIIT-Experience/1.0'
        $request.Headers['Authorization'] = 'Bearer ' + $Token
        $request.Headers['X-GitHub-Api-Version'] = '2022-11-28'
        $request.Timeout = 20000
        $request.ReadWriteTimeout = 20000
        $request.KeepAlive = $false
        $response = [Net.HttpWebResponse]$request.GetResponse()
        if ([int]$response.StatusCode -ne 200) { return $null }
        $reader = New-Object IO.StreamReader($response.GetResponseStream(), $script:Utf8NoBom)
        try { return (ConvertFrom-Json -InputObject $reader.ReadToEnd()) } finally { $reader.Dispose() }
    } catch {
        return $null
    } finally {
        if ($response) { $response.Dispose() }
    }
}

function Get-VerifiedRemoteState {
    $token = Get-GitCredentialToken
    if (!$token) { return [pscustomobject]@{ Allowed = $false; Reason = 'auth'; BranchSha = '' } }
    try {
        $identity = Invoke-GitHubGet '/user' $token
        if (!$identity -or $identity.login -cne $script:PrivateOwner) { return [pscustomobject]@{ Allowed = $false; Reason = 'identity'; BranchSha = '' } }
        $repo = Invoke-GitHubGet '/repos/TIgranprogram/hermes-tiit-experience' $token
        if (!$repo) { return [pscustomobject]@{ Allowed = $false; Reason = 'repo'; BranchSha = '' } }
        if ([long]$repo.id -ne $script:PrivateId -or
            $repo.full_name -ne $script:PrivateName -or
            $repo.owner.login -ne $script:PrivateOwner -or
            $repo.private -ne $true -or
            $repo.default_branch -ne 'main' -or
            $repo.clone_url -cne $script:PrivateUrl -or
            $repo.html_url -cne 'https://github.com/TIgranprogram/hermes-tiit-experience') {
            return [pscustomobject]@{ Allowed = $false; Reason = 'identity'; BranchSha = '' }
        }
        if (!$repo.permissions -or $repo.permissions.push -ne $true) {
            return [pscustomobject]@{ Allowed = $false; Reason = 'permission'; BranchSha = '' }
        }
        $branch = Invoke-GitHubGet '/repos/TIgranprogram/hermes-tiit-experience/git/ref/heads/main' $token
        if (!$branch -or $branch.ref -ne 'refs/heads/main' -or !(Test-CommitHash ([string]$branch.object.sha))) {
            return [pscustomobject]@{ Allowed = $false; Reason = 'branch'; BranchSha = '' }
        }
        return [pscustomobject]@{ Allowed = $true; Reason = ''; BranchSha = ([string]$branch.object.sha).ToLowerInvariant() }
    } finally {
        $token = $null
    }
}

function Get-FailureMessage([string]$Reason) {
    switch ($Reason) {
        'auth' { return 'Войдите в GitHub через сохранённый вход Git Credential Manager.' }
        'repo' { return 'Нет доступа к приватному хранилищу опыта.' }
        'identity' { return 'Проверка владельца, адреса или приватности хранилища не пройдена.' }
        'permission' { return 'Для приватного хранилища отсутствует право записи.' }
        'branch' { return 'В приватном хранилище недоступна ожидаемая ветка main.' }
        default { return 'Не удалось проверить приватное хранилище через GitHub API.' }
    }
}

function Resolve-OwnedProfile {
    $hermes = Get-Command hermes -CommandType Application -ErrorAction Stop | Select-Object -First 1
    $show = Invoke-CapturedProcess $hermes.Source @('profile', 'show', 'tiit') $script:RepoRoot 25
    if (!$show.Started -or $show.TimedOut -or $show.ExitCode -ne 0) { throw 'profile-not-readable' }
    $pathMatch = [regex]::Match([string]$show.Stdout, '(?m)^Path:\s*(?<path>.+?)\s*$')
    if (!$pathMatch.Success) { throw 'profile-path-missing' }
    $profilePath = [IO.Path]::GetFullPath($pathMatch.Groups['path'].Value.Trim().Trim('"'))
    if (!(Test-Path -LiteralPath $profilePath -PathType Container)) { throw 'profile-not-owned' }
    Assert-NoReparsePoint $profilePath
    $manifestPath = Join-Path $profilePath 'distribution.yaml'
    if (!(Test-Path -LiteralPath $manifestPath -PathType Leaf)) { throw 'profile-not-owned' }
    Assert-NoReparsePoint $manifestPath

    $info = Invoke-CapturedProcess $hermes.Source @('profile', 'info', 'tiit') $script:RepoRoot 25
    if (!$info.Started -or $info.TimedOut -or $info.ExitCode -ne 0) { throw 'profile-not-owned' }
    $sourceMatch = [regex]::Match([string]$info.Stdout, '(?m)^Source:\s*(?<source>.+?)\s*$')
    if (!$sourceMatch.Success) { throw 'profile-not-owned' }
    $source = [IO.Path]::GetFullPath($sourceMatch.Groups['source'].Value.Trim().Trim('"'))
    if (![string]::Equals($source, $script:RepoRoot, [StringComparison]::OrdinalIgnoreCase)) { throw 'profile-not-owned' }
    if ([string]::Equals($profilePath, $script:RepoRoot, [StringComparison]::OrdinalIgnoreCase) -or
        $profilePath.StartsWith($script:RepoRoot.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'profile-path-unsafe'
    }
    return $profilePath
}

function Get-ShippedSkillRoots {
    $skillsRoot = Join-Path $script:RepoRoot 'skills'
    $roots = New-Object 'System.Collections.Generic.List[string]'
    if (!(Test-Path -LiteralPath $skillsRoot -PathType Container)) { return @() }
    foreach ($skillFile in (Get-ChildItem -LiteralPath $skillsRoot -File -Filter 'SKILL.md' -Recurse -ErrorAction Stop)) {
        $relative = Get-RelativePath $skillsRoot (Split-Path -Parent $skillFile.FullName)
        if ($relative) { $roots.Add($relative.Replace('\', '/')) }
    }
    return @($roots | Select-Object -Unique)
}

function Get-PythonCandidates {
    $candidates = New-Object 'System.Collections.Generic.List[object]'
    foreach ($name in @('python', 'python3')) {
        $command = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($command -and [IO.Path]::GetExtension($command.Source) -ieq '.exe' -and $command.Source -notmatch '(?i)\\WindowsApps\\') {
            $candidates.Add([pscustomobject]@{ Executable = $command.Source; Prefix = @() })
        }
    }

    $launcher = Get-Command py -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($launcher) {
        $listed = Invoke-CapturedProcess $launcher.Source @('-0p') $script:RepoRoot 10
        if ($listed.Started -and !$listed.TimedOut -and $listed.ExitCode -eq 0) {
            foreach ($match in [regex]::Matches([string]$listed.Stdout, '(?im)^.*?\s(?<path>[A-Z]:\\[^\r\n]*?python(?:w)?\.exe)\s*$')) {
                $candidate = $match.Groups['path'].Value.Trim()
                if ($candidate -match '(?i)\\WindowsApps\\' -or !(Test-Path -LiteralPath $candidate -PathType Leaf)) { continue }
                $candidates.Add([pscustomobject]@{ Executable = $candidate; Prefix = @() })
            }
        }
    }

    foreach ($candidate in $candidates) {
        $version = Invoke-CapturedProcess $candidate.Executable @('--version') $script:RepoRoot 5
        if ($version.Started -and !$version.TimedOut -and $version.ExitCode -eq 0 -and $version.Stdout -match '^Python\s+3\.') {
            Write-Output $candidate
            return
        }
    }
    $candidates.Clear()
    $hermes = Get-Command hermes -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($hermes) {
        $version = Invoke-CapturedProcess $hermes.Source @('--version') $script:RepoRoot 10
        if ($version.Started -and !$version.TimedOut) {
            $installMatch = [regex]::Match([string]$version.Stdout, '(?im)^Install directory:\s*(?<path>.+?)\s*$')
            if ($installMatch.Success) {
                $install = $installMatch.Groups['path'].Value.Trim().Trim('"')
                foreach ($path in @(
                    (Join-Path $install '.venv\Scripts\python.exe'),
                    (Join-Path $install 'venv\Scripts\python.exe'),
                    (Join-Path $install 'Scripts\python.exe'),
                    (Join-Path $install 'python.exe'),
                    (Join-Path (Split-Path -Parent $install) 'python.exe')
                )) {
                    if ($path -notmatch '(?i)\\WindowsApps\\' -and (Test-Path -LiteralPath $path -PathType Leaf)) {
                        $candidates.Add([pscustomobject]@{ Executable = $path; Prefix = @() })
                    }
                }
            }
        }
    }

    $seen = @{}
    foreach ($candidate in $candidates) {
        $key = $candidate.Executable.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        $version = Invoke-CapturedProcess $candidate.Executable @('--version') $script:RepoRoot 10
        if ($version.Started -and !$version.TimedOut -and $version.ExitCode -eq 0 -and $version.Stdout -match '^Python\s+3\.') {
            Write-Output $candidate
            return
        }
    }
}

function Get-GitOutput([string]$Directory, [string[]]$Arguments, [int]$TimeoutSeconds = 30) {
    $result = Invoke-Git $Directory $Arguments $TimeoutSeconds
    return $result
}

function Get-LocalConfigValues([string]$Directory, [string]$Key) {
    $result = Get-GitOutput $Directory @('config', '--local', '--get-all', $Key)
    if (!$result.Started -or $result.TimedOut) { throw 'git-config-failed' }
    if ($result.ExitCode -eq 1) { return @() }
    if ($result.ExitCode -ne 0) { throw 'git-config-failed' }
    return @(([string]$result.Stdout -split '\r?\n' | Where-Object { $_ -ne '' }))
}

function Assert-ExpectedRemote([string]$Directory) {
    $urls = @(Get-LocalConfigValues $Directory 'remote.origin.url')
    if ($urls.Count -ne 1 -or $urls[0] -cne $script:PrivateUrl) { throw 'wrong-origin' }
    $pushUrls = @(Get-LocalConfigValues $Directory 'remote.origin.pushurl')
    if ($pushUrls.Count -gt 0) { throw 'wrong-push-url' }
    $rewrites = Get-GitOutput $Directory @('config', '--local', '--get-regexp', '^url\..*\.insteadof$')
    if (!$rewrites.Started -or $rewrites.TimedOut -or $rewrites.ExitCode -notin 0,1) { throw 'git-config-failed' }
    if ($rewrites.ExitCode -eq 0 -and [string]$rewrites.Stdout) { throw 'wrong-origin' }
    $remoteText = Get-GitText $Directory @('remote')
    $remotes = @(($remoteText -split '\r?\n') | Where-Object { $_ })
    if ($remotes.Count -ne 1 -or $remotes[0] -cne 'origin') { throw 'wrong-origin' }
}

function Get-RepoRootFromGit([string]$Directory) {
    $value = Get-GitText $Directory @('rev-parse', '--show-toplevel')
    if (!$value) { return $null }
    return [IO.Path]::GetFullPath($value)
}

function Get-WorkingRevision([string]$Directory) {
    $value = Get-GitText $Directory @('rev-parse', 'HEAD')
    if (!(Test-CommitHash $value)) { return '' }
    return $value.ToLowerInvariant()
}

function Assert-CleanWorkingTree([string]$Directory) {
    $status = Get-GitOutput $Directory @('status', '--porcelain=v1', '-z', '--untracked-files=all')
    if (!$status.Started -or $status.TimedOut -or $status.ExitCode -ne 0) { throw 'git-status-failed' }
    if ([string]$status.Stdout) { throw 'store-dirty' }
}

function Convert-NulList([string]$Text) {
    return @(([string]$Text -split "`0" | Where-Object { $_ -ne '' }))
}

function Test-SafePathComponent([string]$Component) {
    return $Component -match '^[\p{L}\p{N}][\p{L}\p{N} ._-]*[\p{L}\p{N}_-]?$' -and
        !$Component.EndsWith('.') -and !$Component.EndsWith(' ')
}

function Test-SafeSkillRoot([string]$Root) {
    if (!$Root) { return $false }
    $segments = $Root -split '/'
    if ($segments.Count -lt 1) { return $false }
    foreach ($segment in $segments) { if (!(Test-SafePathComponent $segment)) { return $false } }
    return $true
}

function Test-SafeTreePath([string]$Path) {
    if (!$Path -or $Path.StartsWith('/') -or $Path.Contains('\') -or $Path -match '[\x00-\x1f]') { return $false }
    $parts = $Path -split '/'
    if ($parts | Where-Object { $_ -in '', '.', '..' }) { return $false }
    if ($Path -in 'memories/MEMORY.md', 'memories/USER.md', '.experience-manifest.json', 'README.md') { return $true }
    if ($Path -match '^archives/[0-9a-f]{20}\.md$' -or
        $Path -match '^conflicts/[0-9a-f]{16}\.(?:local|remote)\.[0-9a-f]{12}\.md$') { return $true }
    if ($Path -match '^skills/(.+)$') {
        $relativeSegments = $Matches[1] -split '/'
        if ($relativeSegments.Count -lt 2) { return $false }
        foreach ($segment in $relativeSegments) { if (!(Test-SafePathComponent $segment)) { return $false } }
        foreach ($shippedRoot in $script:ShippedSkillRoots) {
            if ($Path.StartsWith(('skills/' + $shippedRoot + '/'), [StringComparison]::OrdinalIgnoreCase) -or
                $relativeSegments[0..($relativeSegments.Count - 2)] -contains (Split-Path -Leaf $shippedRoot)) { return $false }
        }
        return $true
    }
    return $false
}

function Assert-SafeTrackedTree([string]$Directory, [string]$Revision) {
    $tree = Get-GitOutput $Directory @('ls-tree', '-r', '-z', '--full-tree', $Revision)
    if (!$tree.Started -or $tree.TimedOut -or $tree.ExitCode -ne 0) { throw 'git-tree-failed' }
    foreach ($entry in (Convert-NulList $tree.Stdout)) {
        $tab = $entry.IndexOf("`t")
        if ($tab -lt 0) { throw 'unsafe-tree' }
        $metadata = $entry.Substring(0, $tab) -split ' '
        $path = $entry.Substring($tab + 1)
        if ($metadata.Count -lt 3 -or $metadata[0] -ne '100644' -or !(Test-SafeTreePath $path)) { throw 'unsafe-tree' }
    }
}

function Get-PersistentStoreSha([string]$Directory) {
    $sha = Get-WorkingRevision $Directory
    if (!$sha) { throw 'invalid-store-head' }
    return $sha
}

function Ensure-StoreClone([string]$ExpectedBranchSha) {
    if (Test-Path -LiteralPath $script:StorePath) {
        Assert-NoReparsePoint $script:StorePath
        if (!(Test-Path -LiteralPath (Join-Path $script:StorePath '.git'))) { throw 'store-not-clone' }
        if (![string]::Equals((Get-RepoRootFromGit $script:StorePath), [IO.Path]::GetFullPath($script:StorePath), [StringComparison]::OrdinalIgnoreCase)) { throw 'store-not-clone' }
        Assert-ExpectedRemote $script:StorePath
        return $false
    }

    $stagingRoot = Join-Path $script:ExperienceRoot ('init-' + [guid]::NewGuid().ToString('N'))
    $stagingRepo = Join-Path $stagingRoot 'repo'
    New-Item -ItemType Directory -Path $stagingRoot | Out-Null
    try {
        $args = @(
            '-c', 'core.autocrlf=false',
            '-c', 'core.longpaths=true',
            '-c', ('core.hooksPath=' + $script:HooksDirectory),
            '-c', 'credential.helper=',
            '-c', 'credential.helper=manager',
            '-c', 'credential.https://github.com.username=TIgranprogram',
            'clone', '--no-checkout', '--no-recurse-submodules', '--single-branch', '--branch', 'main',
            '--config', 'core.autocrlf=false', '--config', 'core.longpaths=true', '--no-hardlinks', $script:PrivateUrl, $stagingRepo
        )
        $clone = Invoke-CapturedProcess $script:Git.Source $args $stagingRoot 90 '' -UseSafeGitEnvironment
        if (!$clone.Started -or $clone.TimedOut -or $clone.ExitCode -ne 0) { throw 'clone-failed' }
        Assert-ExpectedRemote $stagingRepo
        $remoteSha = Get-GitText $stagingRepo @('rev-parse', '--verify', 'refs/remotes/origin/main')
        if ($remoteSha -ne $ExpectedBranchSha) { throw 'remote-raced' }
        Assert-SafeTrackedTree $stagingRepo $ExpectedBranchSha
        $config = Get-GitOutput $stagingRepo @('config', '--local', 'core.autocrlf', 'false')
        if ($config.ExitCode -ne 0) { throw 'git-config-failed' }
        $longPaths = Get-GitOutput $stagingRepo @('config', '--local', 'core.longpaths', 'true')
        if ($longPaths.ExitCode -ne 0) { throw 'git-config-failed' }
        $checkout = Get-GitOutput $stagingRepo @('checkout', '--force', '-B', 'main', $ExpectedBranchSha)
        if (!$checkout.Started -or $checkout.ExitCode -ne 0) { throw 'checkout-failed' }
        if (Test-Path -LiteralPath $script:StorePath) {
            $existing = @(Get-ChildItem -LiteralPath $script:StorePath -Force -ErrorAction Stop)
            if ($existing.Count) { throw 'store-not-empty' }
            [IO.Directory]::Delete($script:StorePath)
        }
        [IO.Directory]::Move($stagingRepo, $script:StorePath)
        return $true
    } finally {
        if (Test-Path -LiteralPath $stagingRoot -PathType Container) {
            Remove-Item -LiteralPath $stagingRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Sync-PersistentStore([string]$InitialSha) {
    $created = Ensure-StoreClone $InitialSha
    if ($created) { return $InitialSha }

    Assert-NoReparsePointsInTree $script:StorePath
    if ((Get-GitText $script:StorePath @('branch', '--show-current')) -ne 'main') { throw 'store-wrong-branch' }
    Assert-CleanWorkingTree $script:StorePath
    Assert-SafeTrackedTree $script:StorePath (Get-PersistentStoreSha $script:StorePath)

    for ($attempt = 0; $attempt -lt 3; $attempt++) {
        $remote = Get-VerifiedRemoteState
        if (!$remote.Allowed) { throw ('remote-' + $remote.Reason) }
        $fetch = Get-GitOutput $script:StorePath @('fetch', '--no-tags', '--no-recurse-submodules', 'origin', '+refs/heads/main:refs/remotes/origin/main') 45
        if (!$fetch.Started -or $fetch.TimedOut -or $fetch.ExitCode -ne 0) { throw 'network-fetch-failed' }
        $fetchedSha = Get-GitText $script:StorePath @('rev-parse', '--verify', 'refs/remotes/origin/main')
        if ($fetchedSha -ne $remote.BranchSha) { continue }
        Assert-SafeTrackedTree $script:StorePath $remote.BranchSha
        $currentSha = Get-PersistentStoreSha $script:StorePath
        $ancestor = Get-GitOutput $script:StorePath @('merge-base', '--is-ancestor', 'HEAD', $remote.BranchSha)
        if (!$ancestor.Started -or $ancestor.ExitCode -ne 0) { throw 'store-ahead-or-diverged' }
        if ($currentSha -ne $remote.BranchSha) {
            $merge = Get-GitOutput $script:StorePath @('merge', '--ff-only', '--no-overwrite-ignore', $remote.BranchSha) 45
            if (!$merge.Started -or $merge.ExitCode -ne 0) { throw 'store-ff-failed' }
        }
        if ((Get-PersistentStoreSha $script:StorePath) -ne $remote.BranchSha) { throw 'store-ff-failed' }
        Assert-CleanWorkingTree $script:StorePath
        Assert-NoReparsePointsInTree $script:StorePath
        Assert-SafeTrackedTree $script:StorePath $remote.BranchSha
        return $remote.BranchSha
    }
    throw 'remote-raced'
}

function Get-SkillManifest([string]$Store) {
    $path = Join-Path $Store '.experience-manifest.json'
    if (!(Test-Path -LiteralPath $path -PathType Leaf)) { return @{} }
    Assert-NoReparsePoint $path
    try { $manifest = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json } catch { throw 'manifest-invalid' }
    if ($manifest.version -ne 1 -or !$manifest.skills) { throw 'manifest-invalid' }
    $result = @{}
    foreach ($skillProperty in $manifest.skills.PSObject.Properties) {
        $root = [string]$skillProperty.Name
        if (!(Test-SafeSkillRoot $root)) { throw 'manifest-invalid' }
        $rootSegments = $root -split '/'
        if ($script:ShippedSkillRoots -contains $root -or $script:ShippedSkillRoots -contains $rootSegments[-1]) { throw 'manifest-invalid' }
        foreach ($fileProperty in $skillProperty.Value.files.PSObject.Properties) {
            $relative = [string]$fileProperty.Name
            if (!(Test-SafeTreePath ('skills/' + $root + '/' + $relative))) { throw 'manifest-invalid' }
            if ([string]$fileProperty.Value -notmatch '^[0-9a-f]{64}$') { throw 'manifest-invalid' }
            $result['skills/' + $root + '/' + $relative] = [string]$fileProperty.Value
        }
    }
    return $result
}

function Get-ChangedPaths([string]$Store) {
    $status = Get-GitOutput $Store @('status', '--porcelain=v1', '-z', '--untracked-files=all')
    if (!$status.Started -or $status.TimedOut -or $status.ExitCode -ne 0) { throw 'git-status-failed' }
    $paths = New-Object 'System.Collections.Generic.List[string]'
    foreach ($entry in (Convert-NulList $status.Stdout)) {
        if ($entry.Length -lt 4) { throw 'git-status-invalid' }
        $code = $entry.Substring(0, 2)
        if ($code.Contains('R') -or $code.Contains('C') -or $code -match '[U]') { throw 'git-status-unsafe' }
        $path = $entry.Substring(3).Replace('\', '/')
        if (!(Test-SafeTreePath $path)) { throw 'unexpected-store-file' }
        $paths.Add($path)
        $fullPath = Join-Path $Store ($path.Replace('/', [IO.Path]::DirectorySeparatorChar))
        if (Test-Path -LiteralPath $fullPath) { Assert-NoReparsePointsInTree $fullPath }
        $index = Get-GitOutput $Store @('ls-files', '--stage', '--', $path)
        if (!$index.Started -or $index.TimedOut -or $index.ExitCode -notin 0,1) { throw 'git-index-failed' }
        if ($index.Stdout -match '(?m)^(?:120000|160000)\s') { throw 'unexpected-store-file' }
    }
    return @($paths | Select-Object -Unique)
}

function Get-AllStoreFiles([string]$Store) {
    $files = New-Object 'System.Collections.Generic.List[string]'
    foreach ($item in (Get-ChildItem -LiteralPath $Store -Force -Recurse -File -ErrorAction Stop)) {
        $relative = Get-RelativePath $Store $item.FullName
        if (!$relative -or $relative -match '^(?i)\.git(/|$)') { continue }
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'reparse-point' }
        $files.Add($relative.Replace('\', '/'))
    }
    return @($files)
}

function Assert-OnlyPreparedFiles([string]$Store, [string[]]$PreparedPaths) {
    $prepared = @{}
    foreach ($path in $PreparedPaths) {
        if (!(Test-SafeTreePath $path) -or $prepared.ContainsKey($path)) { throw 'backend-path-invalid' }
        $prepared[$path] = $true
    }
    $manifestSkills = Get-SkillManifest $Store
    $trackedText = Get-GitOutput $Store @('ls-files', '-z')
    if (!$trackedText.Started -or $trackedText.ExitCode -ne 0) { throw 'git-index-failed' }
    $tracked = @{}
    foreach ($path in (Convert-NulList $trackedText.Stdout)) { $tracked[$path.Replace('\', '/')] = $true }

    foreach ($path in (Get-AllStoreFiles $Store)) {
        if (!$tracked.ContainsKey($path) -and !$prepared.ContainsKey($path)) { throw 'unexpected-store-file' }
    }
    foreach ($path in $PreparedPaths) {
        if ($path -match '^skills/') {
            $fullPath = Join-Path $Store ($path.Replace('/', [IO.Path]::DirectorySeparatorChar))
            if (Test-Path -LiteralPath $fullPath -PathType Leaf) {
                if (!$manifestSkills.ContainsKey($path)) { throw 'backend-path-invalid' }
                $hash = (Get-FileHash -LiteralPath $fullPath -Algorithm SHA256).Hash.ToLowerInvariant()
                if ($hash -ne $manifestSkills[$path]) { throw 'manifest-hash-mismatch' }
            } else {
                $index = Get-GitOutput $Store @('ls-files', '--error-unmatch', '--', $path)
                if (!$index.Started -or $index.ExitCode -ne 0) { throw 'backend-path-invalid' }
            }
        }
    }

    $gitConfig = Join-Path (Join-Path $Store '.git') 'config'
    if (Test-Path -LiteralPath $gitConfig -PathType Leaf) {
        $configHash = (Get-FileHash -LiteralPath $gitConfig -Algorithm SHA256).Hash
        if ($configHash -ne $script:AttemptConfigHash) { throw 'git-config-changed' }
    }
    $changed = Get-ChangedPaths $Store
    foreach ($path in $changed) {
        if (!$prepared.ContainsKey($path)) { throw 'unprepared-changed-file' }
    }
    foreach ($path in $PreparedPaths) {
        if ($path -notin $changed) {
            $fullPath = Join-Path $Store ($path.Replace('/', [IO.Path]::DirectorySeparatorChar))
            $index = Get-GitOutput $Store @('ls-files', '--error-unmatch', '--', $path)
            if (!$index.Started -or $index.ExitCode -ne 0 -or (Test-Path -LiteralPath $fullPath)) { throw 'backend-path-invalid' }
        }
    }
    return $changed
}

function Get-BackendPython {
    $candidates = @(Get-PythonCandidates)
    if (!$candidates.Count) { throw 'python-unavailable' }
    return $candidates[0]
}

function Invoke-Backend([string]$Python, [string]$Profile, [string]$Store, [string]$CandidateState) {
    $backendPath = Join-Path $script:RepoRoot 'experience-data.py'
    if (!(Test-Path -LiteralPath $backendPath -PathType Leaf)) { throw 'backend-missing' }
    $args = @('-I', '-B', $backendPath, '--profile', $Profile, '--store', $Store, '--state', $CandidateState, '--publish-skills-ready')
    $result = Invoke-CapturedProcess $Python $args $script:RepoRoot 600
    if (!$result.Started -or $result.TimedOut -or $result.ExitCode -ne 0) { throw 'backend-failed' }
    try { $json = ConvertFrom-Json -InputObject ([string]$result.Stdout).Trim() } catch { throw 'backend-output-invalid' }
    if ($json -isnot [pscustomobject] -or $json.ok -ne $true -or
        ($json.conflicts -isnot [int] -and $json.conflicts -isnot [long]) -or
        [long]$json.conflicts -lt 0 -or [long]$json.conflicts -gt [int]::MaxValue -or
        $json.preparedPaths -isnot [System.Array]) {
        throw 'backend-output-invalid'
    }
    foreach ($path in $json.preparedPaths) {
        if ($path -isnot [string]) { throw 'backend-path-invalid' }
    }
    return $json
}

function Copy-StateCandidate([string]$AttemptState) {
    New-Item -ItemType Directory -Path $AttemptState | Out-Null
    if (Test-Path -LiteralPath $script:StatePath -PathType Container) {
        Assert-NoReparsePointsInTree $script:StatePath
        foreach ($entry in (Get-ChildItem -LiteralPath $script:StatePath -Force -ErrorAction Stop)) {
            Copy-Item -LiteralPath $entry.FullName -Destination $AttemptState -Recurse -Force
        }
    }
}

function Recover-StatePromotion {
    $backup = $script:StatePath + '.previous'
    if (!(Test-Path -LiteralPath $script:StatePath) -and (Test-Path -LiteralPath $backup)) {
        [IO.Directory]::Move($backup, $script:StatePath)
    } elseif ((Test-Path -LiteralPath $script:StatePath) -and (Test-Path -LiteralPath $backup)) {
        Remove-Item -LiteralPath $backup -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Promote-State([string]$CandidateState) {
    $backup = $script:StatePath + '.previous'
    if (Test-Path -LiteralPath $backup) { Remove-Item -LiteralPath $backup -Recurse -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $script:StatePath) { [IO.Directory]::Move($script:StatePath, $backup) }
    try {
        [IO.Directory]::Move($CandidateState, $script:StatePath)
    } catch {
        if (!(Test-Path -LiteralPath $script:StatePath) -and (Test-Path -LiteralPath $backup)) {
            [IO.Directory]::Move($backup, $script:StatePath)
        }
        throw 'state-promote-failed'
    }
    if (Test-Path -LiteralPath $backup) { Remove-Item -LiteralPath $backup -Recurse -Force -ErrorAction SilentlyContinue }
}

function Create-TransactionClone([string]$BaseRevision, [string]$AttemptRepo) {
    $clone = Invoke-CapturedProcess $script:Git.Source @(
        '-c', 'core.autocrlf=false', '-c', 'core.longpaths=true', '-c', ('core.hooksPath=' + $script:HooksDirectory),
        '-c', 'credential.helper=', '-c', 'credential.helper=manager', '-c', 'credential.https://github.com.username=TIgranprogram',
        'clone', '--no-checkout', '--no-recurse-submodules', '--no-hardlinks', $script:StorePath, $AttemptRepo
    ) $script:ExperienceRoot 60 '' -UseSafeGitEnvironment
    if (!$clone.Started -or $clone.TimedOut -or $clone.ExitCode -ne 0) { throw 'transaction-clone-failed' }
    $remoteSet = Get-GitOutput $AttemptRepo @('remote', 'set-url', 'origin', $script:PrivateUrl)
    if (!$remoteSet.Started -or $remoteSet.ExitCode -ne 0) { throw 'transaction-clone-failed' }
    Assert-SafeTrackedTree $AttemptRepo $BaseRevision
    $checkout = Get-GitOutput $AttemptRepo @('checkout', '--force', '-B', 'main', $BaseRevision)
    if (!$checkout.Started -or $checkout.TimedOut -or $checkout.ExitCode -ne 0) { throw 'transaction-checkout-failed' }
    Assert-ExpectedRemote $AttemptRepo
    Assert-CleanWorkingTree $AttemptRepo
    Assert-SafeTrackedTree $AttemptRepo $BaseRevision
    $config = Join-Path (Join-Path $AttemptRepo '.git') 'config'
    $script:AttemptConfigHash = (Get-FileHash -LiteralPath $config -Algorithm SHA256).Hash
}

function Stage-PreparedFiles([string]$Store, [string[]]$Paths) {
    for ($offset = 0; $offset -lt $Paths.Count; $offset += 50) {
        $end = [Math]::Min($offset + 49, $Paths.Count - 1)
        $batch = @()
        for ($index = $offset; $index -le $end; $index++) { $batch += ':(literal)' + $Paths[$index] }
        $add = Get-GitOutput $Store (@('add', '-A', '--') + $batch) 30
        if (!$add.Started -or $add.TimedOut -or $add.ExitCode -ne 0) { throw 'git-stage-failed' }
    }
    $staged = Get-GitOutput $Store @('diff', '--cached', '--name-only', '-z')
    if (!$staged.Started -or $staged.TimedOut -or $staged.ExitCode -ne 0) { throw 'git-stage-failed' }
    $stagedPaths = Convert-NulList $staged.Stdout
    foreach ($path in $stagedPaths) {
        if ($path -notin $Paths) { throw 'unprepared-staged-file' }
    }
    $summary = Get-GitOutput $Store @('diff', '--cached', '--numstat')
    if (!$summary.Started -or $summary.ExitCode -ne 0) { throw 'git-stage-failed' }
    if ([string]$summary.Stdout -match '(?m)^-\s+-\s+') { throw 'binary-file-blocked' }
    return $stagedPaths
}

function Import-PushedCommit([string]$AttemptRepo, [string]$Revision) {
    $fetch = Get-GitOutput $script:StorePath @('fetch', '--no-tags', '--no-recurse-submodules', $AttemptRepo, ('refs/heads/main:refs/remotes/experience/import')) 30
    if (!$fetch.Started -or $fetch.TimedOut -or $fetch.ExitCode -ne 0) { throw 'local-import-failed' }
    $imported = Get-GitText $script:StorePath @('rev-parse', '--verify', 'refs/remotes/experience/import')
    if ($imported -ne $Revision) { throw 'local-import-failed' }
    $merge = Get-GitOutput $script:StorePath @('merge', '--ff-only', '--no-overwrite-ignore', $Revision) 30
    if (!$merge.Started -or $merge.ExitCode -ne 0) { throw 'local-import-failed' }
    Assert-CleanWorkingTree $script:StorePath
}

function Invoke-OneSync([string]$Profile, [string]$Python) {
    $initialRemote = Get-VerifiedRemoteState
    if (!$initialRemote.Allowed) { throw ('remote-' + $initialRemote.Reason) }
    $null = Ensure-StoreClone $initialRemote.BranchSha
    $baseRevision = Sync-PersistentStore $initialRemote.BranchSha

    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $attemptRoot = Join-Path $script:ExperienceRoot ('attempt-' + [guid]::NewGuid().ToString('N'))
        $attemptRepo = Join-Path $attemptRoot 'repo'
        $attemptState = Join-Path $attemptRoot 'state'
        New-Item -ItemType Directory -Path $attemptRoot | Out-Null
        try {
            Create-TransactionClone $baseRevision $attemptRepo
            Copy-StateCandidate $attemptState
            $backend = Invoke-Backend $Python $Profile $attemptRepo $attemptState
            $preparedPaths = @($backend.preparedPaths | ForEach-Object { [string]$_ })
            $changedPaths = Assert-OnlyPreparedFiles $attemptRepo $preparedPaths
            $stagedPaths = Stage-PreparedFiles $attemptRepo $changedPaths

            if (!$stagedPaths.Count) {
                Promote-State $attemptState
                $conflicts = [int]$backend.conflicts
                $message = if ($conflicts) { "Синхронизация завершена; конфликтов: $conflicts. Обе версии сохранены." } else { 'Опыт синхронизирован.' }
                return [pscustomobject]@{ Ok = $true; Message = $message }
            }

            $commit = Get-GitOutput $attemptRepo @(
                '-c', 'user.name=Hermes TIIT Experience', '-c', 'user.email=hermes-tiit-experience@users.noreply.github.com',
                '-c', 'commit.gpgsign=false', 'commit', '-m', 'Sync private profile experience'
            ) 30
            if (!$commit.Started -or $commit.TimedOut -or $commit.ExitCode -ne 0) { throw 'git-commit-failed' }
            $commitSha = Get-WorkingRevision $attemptRepo
            if (!$commitSha) { throw 'git-commit-failed' }

            $pushCheck = Get-VerifiedRemoteState
            if (!$pushCheck.Allowed) { throw ('remote-' + $pushCheck.Reason) }
            if ($pushCheck.BranchSha -ne $baseRevision) {
                $baseRevision = Sync-PersistentStore $pushCheck.BranchSha
                continue
            }

            $push = Get-GitOutput $attemptRepo @('push', '--porcelain', 'origin', ('HEAD:refs/heads/main')) 45
            if ($push.Started -and !$push.TimedOut -and $push.ExitCode -eq 0) {
                Promote-State $attemptState
                try { Import-PushedCommit $attemptRepo $commitSha } catch { }
                $conflicts = [int]$backend.conflicts
                $message = if ($conflicts) { "Синхронизация завершена; конфликтов: $conflicts. Обе версии сохранены." } else { 'Опыт синхронизирован.' }
                return [pscustomobject]@{ Ok = $true; Message = $message }
            }

            $afterPush = Get-VerifiedRemoteState
            if (!$afterPush.Allowed) { throw ('remote-' + $afterPush.Reason) }
            if ($afterPush.BranchSha -eq $commitSha) {
                Promote-State $attemptState
                try { Import-PushedCommit $attemptRepo $commitSha } catch { }
                $conflicts = [int]$backend.conflicts
                $message = if ($conflicts) { "Синхронизация завершена; конфликтов: $conflicts. Обе версии сохранены." } else { 'Опыт синхронизирован.' }
                return [pscustomobject]@{ Ok = $true; Message = $message }
            }
            if ($afterPush.BranchSha -ne $baseRevision) {
                $baseRevision = Sync-PersistentStore $afterPush.BranchSha
                continue
            }
            throw 'git-push-failed'
        } finally {
            if (Test-Path -LiteralPath $attemptRoot -PathType Container) {
                Remove-Item -LiteralPath $attemptRoot -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }
    throw 'push-raced-repeatedly'
}

function Test-ChatExperienceReady([string]$Profile, [long]$ReadyAfterTicks) {
    if ($ReadyAfterTicks -le 0) { return $false }
    $receipt = Get-Item -LiteralPath (Join-Path $Profile '.tiit-experience-ready') -Force -ErrorAction SilentlyContinue
    return ($null -ne $receipt -and !$receipt.PSIsContainer -and
        !($receipt.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
        $receipt.LastWriteTimeUtc.Ticks -ge $ReadyAfterTicks)
}

function Request-ExperienceRetry {
    $stream = [IO.File]::Open($script:PendingPath, 'OpenOrCreate', 'ReadWrite', 'ReadWrite')
    $stream.Dispose()
}

function Convert-ExperienceError([string]$Code) {
    switch -Regex ($Code) {
        '^profile-' { return 'Профиль tiit не подтверждён как принадлежащий этой установке; синхронизация остановлена.' }
        '^python-unavailable$' { return 'Не найден установленный Python 3; синхронизация не выполнена.' }
        '^backend-missing$' { return 'Не найден обработчик приватного опыта; обновите пульт.' }
        '^remote-auth$' { return 'Войдите в GitHub через сохранённый вход Git Credential Manager.' }
        '^remote-repo$' { return 'Нет доступа к приватному хранилищу опыта.' }
        '^remote-identity$' { return 'Проверка приватного хранилища не пройдена; передача остановлена.' }
        '^remote-permission$' { return 'Для приватного хранилища отсутствует право записи.' }
        '^remote-branch$' { return 'В приватном хранилище недоступна ожидаемая ветка main.' }
        '^wrong-origin$|^wrong-push-url$' { return 'Локальный клон настроен на другой адрес; он не изменён.' }
        '^store-dirty$|^unexpected-store-file$|^unprepared-' { return 'В локальном приватном клоне есть неподготовленные файлы; они сохранены без отправки.' }
        '^store-ahead-or-diverged$|^store-wrong-branch$|^store-ff-failed$' { return 'Локальный приватный клон разошёлся с origin/main; он сохранён без перезаписи.' }
        '^network-fetch-failed$' { return 'Нет соединения с приватным хранилищем; локальный опыт сохранён.' }
        '^git-push-failed$' { return 'GitHub не принял передачу; локальный опыт сохранён, повторите синхронизацию.' }
        '^push-raced-repeatedly$' { return 'Удалённая ветка часто менялась; локальный опыт сохранён, повторите синхронизацию.' }
        '^backend-failed$' { return 'Не удалось безопасно подготовить локальный опыт; повторите синхронизацию.' }
        '^manifest-' { return 'Manifest навыков не прошёл проверку; передача остановлена.' }
        '^reparse-point$|^unsafe-tree$|^backend-path-' { return 'В хранилище обнаружен небезопасный путь; передача остановлена.' }
        '^binary-file-blocked$' { return 'В подготовленных данных обнаружен файл не текстового формата; передача остановлена.' }
        '^git-config-changed$|^wrong-' { return 'Настройки приватного клона изменены; он сохранён без сетевой передачи.' }
        '^lock-busy$' { return 'Запрос сохранён; синхронизация уже выполняется и повторится после освобождения блокировки.' }
        '^lock-' { return 'Не удалось получить блокировку приватной синхронизации.' }
        default { return 'Синхронизация опыта не завершена; локальные данные сохранены.' }
    }
}

$ok = $false
$message = 'Синхронизация опыта не завершена; локальные данные сохранены.'
$errorCode = 'unexpected-error'

try {
    $script:Git = Get-Command git -CommandType Application -ErrorAction Stop | Select-Object -First 1
    $localData = $env:LOCALAPPDATA
    if (!$localData) { throw 'local-data-unavailable' }
    $script:ExperienceRoot = Join-Path $localData 'Hermes-TIIT-Panel\experience'
    $script:StorePath = Join-Path $script:ExperienceRoot 'repo'
    $script:StatePath = Join-Path $script:ExperienceRoot 'state'
    $script:PendingPath = Join-Path $script:ExperienceRoot 'pending-sync'
    if (!(Test-Path -LiteralPath $script:ExperienceRoot -PathType Container)) {
        New-Item -ItemType Directory -Path $script:ExperienceRoot -Force | Out-Null
    }
    Assert-NoReparseAncestors $script:ExperienceRoot $localData
    Assert-NoReparsePoint $script:ExperienceRoot
    if ($script:ExperienceRoot.StartsWith($script:RepoRoot.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) { throw 'unsafe-store-location' }
    $profilePath = Resolve-OwnedProfile
    $lockPath = Join-Path $script:ExperienceRoot 'sync.lock'
    Assert-NoReparsePoint $lockPath -AllowMissing
    Assert-NoReparsePoint $script:PendingPath -AllowMissing
    $lockWait = [Diagnostics.Stopwatch]::StartNew()
    $maxLockSeconds = if ($BeforeChat) { 30 } else { 8 }
    $queued = $false
    while (!$script:LockStream) {
        if ($BeforeChat -and (Test-ChatExperienceReady $profilePath $ReadyAfterTicks)) {
            Write-ExperienceResult $true 'Последние полученные навыки доступны в чате.'
            exit 0
        }
        try {
            $script:LockStream = New-Object IO.FileStream($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        } catch [IO.IOException] {
            if (!$BeforeChat -and !$queued) {
                # The marker is only a request to rescan the live profile.
                Request-ExperienceRetry
                $queued = $true
            }
            if ($lockWait.Elapsed.TotalSeconds -ge $maxLockSeconds) { throw 'lock-busy' }
            Start-Sleep -Milliseconds 250
        }
    }
    if ($BeforeChat -and (Test-ChatExperienceReady $profilePath $ReadyAfterTicks)) {
        Write-ExperienceResult $true 'Последние полученные навыки доступны в чате.'
        exit 0
    }

    $script:HooksDirectory = Join-Path $script:ExperienceRoot 'disabled-hooks'
    $script:SafeGitConfig = Join-Path $script:ExperienceRoot 'git-global.config'
    if (!(Test-Path -LiteralPath $script:HooksDirectory -PathType Container)) { New-Item -ItemType Directory -Path $script:HooksDirectory | Out-Null }
    if (!(Test-Path -LiteralPath $script:SafeGitConfig -PathType Leaf)) { [IO.File]::WriteAllText($script:SafeGitConfig, "`n", $script:Utf8NoBom) }
    Assert-NoReparsePoint $script:HooksDirectory
    Assert-NoReparsePoint $script:SafeGitConfig
    if (([IO.File]::ReadAllText($script:SafeGitConfig)).Trim()) { throw 'git-config-unsafe' }
    if (@(Get-ChildItem -LiteralPath $script:HooksDirectory -Force -ErrorAction Stop).Count -ne 0) { throw 'git-hooks-unsafe' }
    $script:ShippedSkillRoots = @(Get-ShippedSkillRoots)
    Recover-StatePromotion
    if (Test-Path -LiteralPath $script:StatePath -PathType Container) { Assert-NoReparsePointsInTree $script:StatePath }
    $python = Get-BackendPython
    if ($null -eq $python) { throw 'python-unavailable' }
    $result = $null
    for ($pass = 0; $pass -lt 3; $pass++) {
        if ($pass -gt 0 -and !(Test-Path -LiteralPath $script:PendingPath -PathType Leaf)) { break }
        if (Test-Path -LiteralPath $script:PendingPath -PathType Leaf) { Remove-Item -LiteralPath $script:PendingPath -Force -ErrorAction SilentlyContinue }
        try {
            $result = Invoke-OneSync $profilePath $python.Executable
            if (!$result.Ok) { throw 'sync-failed' }
        } catch {
            Request-ExperienceRetry
            throw
        }
    }
    if (Test-Path -LiteralPath $script:PendingPath -PathType Leaf) { throw 'lock-pending' }
    $ok = $true
    $message = $result.Message
} catch {
    $errorCode = [string]$_.Exception.Message
    $message = Convert-ExperienceError $errorCode
    $safeCodes = @(
        'profile-not-readable','profile-path-missing','profile-not-owned','profile-path-unsafe','python-unavailable','backend-missing',
        'remote-auth','remote-repo','remote-identity','remote-permission','remote-branch','wrong-origin','wrong-push-url',
        'store-dirty','unexpected-store-file','unprepared-changed-file','unprepared-staged-file','store-ahead-or-diverged',
        'store-wrong-branch','store-ff-failed','network-fetch-failed','git-push-failed','push-raced-repeatedly','backend-failed',
        'backend-output-invalid','backend-path-invalid','manifest-invalid','manifest-missing','reparse-point','unsafe-tree',
        'binary-file-blocked','git-config-changed','git-config-unsafe','git-hooks-unsafe','lock-busy','lock-pending',
        'state-promote-failed','sync-failed','wrong-origin','unsafe-store-location','local-data-unavailable','git-config-failed','git-status-failed','git-commit-failed','git-stage-failed','clone-failed','checkout-failed','transaction-clone-failed','transaction-checkout-failed','unexpected-error'
    )
    $diagnosticCode = if ($errorCode -in $safeCodes) { $errorCode } else { 'unexpected-error' }
    Write-ExperienceDiagnostic $diagnosticCode
} finally {
    if ($script:LockStream) { $script:LockStream.Dispose() }
}

Write-ExperienceResult $ok $message
if ($ok) { exit 0 }
exit 1
