#requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$script:Utf8NoBom = [Text.UTF8Encoding]::new($false)
$script:RepoRoot = [IO.Path]::GetFullPath($PSScriptRoot)
$script:LockStream = $null
if ([Console]::IsOutputRedirected -and [Console]::IsErrorRedirected) {
    [Console]::OutputEncoding = $script:Utf8NoBom
}

function Write-UpdateDiagnostic([string]$Code) {
    [Console]::Error.WriteLine("update.ps1: $Code")
}

function Write-UpdateResult([bool]$Ok, [string]$Message, [bool]$RestartRequired, [string]$Revision) {
    $result = [ordered]@{
        ok = $Ok
        message = $Message
        restartRequired = $RestartRequired
        revision = $Revision
    }
    [Console]::Out.WriteLine(($result | ConvertTo-Json -Compress -Depth 3))
}

function Quote-ProcessArgument([string]$Value) {
    if ($Value -notmatch '[\s"]') { return $Value }
    $builder = New-Object Text.StringBuilder
    [void]$builder.Append('"')
    $slashes = 0
    foreach ($character in $Value.ToCharArray()) {
        if ($character -eq '\') {
            $slashes++
            continue
        }
        if ($character -eq '"') {
            [void]$builder.Append(('\' * (($slashes * 2) + 1)))
            [void]$builder.Append('"')
            $slashes = 0
            continue
        }
        if ($slashes) { [void]$builder.Append(('\' * $slashes)); $slashes = 0 }
        [void]$builder.Append($character)
    }
    if ($slashes) { [void]$builder.Append(('\' * ($slashes * 2))) }
    [void]$builder.Append('"')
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

function Invoke-CapturedProcess([string]$FileName, [string[]]$Arguments, [string]$WorkingDirectory, [int]$TimeoutSeconds = 0,
    [switch]$ReportProfileIdentity, [switch]$WriteProfileMarker) {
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
    if ($ReportProfileIdentity) { $startInfo.EnvironmentVariables['TIIT_UPDATE_PROFILE_ID'] = '1' }
    if ($WriteProfileMarker) { $startInfo.EnvironmentVariables['TIIT_UPDATE_WRITES_MARKER'] = '1' }

    $process = $null
    try {
        $process = [Diagnostics.Process]::Start($startInfo)
        $process.StandardInput.Close()
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if ($TimeoutSeconds -gt 0) {
            if (!$process.WaitForExit($TimeoutSeconds * 1000)) {
                Stop-ProcessTree $process $WorkingDirectory
                return [pscustomobject]@{ Started = $true; TimedOut = $true; ExitCode = -1; Stdout = ''; Stderr = '' }
            }
        } else {
            $process.WaitForExit()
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

function Invoke-Git([string[]]$Arguments, [int]$TimeoutSeconds = 20) {
    $git = Get-Command git -CommandType Application -ErrorAction Stop | Select-Object -First 1
    return Invoke-CapturedProcess $git.Source $Arguments $script:RepoRoot $TimeoutSeconds
}

function Assert-UpdateCheckout([string]$ExpectedHead, [string]$ExpectedOrigin) {
    if ((Get-GitText @('rev-parse', 'HEAD')) -ne $ExpectedHead -or
        (Get-GitText @('branch', '--show-current')) -cne 'main' -or
        (Get-GitText @('remote', 'get-url', 'origin')) -cne $ExpectedOrigin -or
        !(Test-WorkingTreeClean)) { throw 'checkout-changed-during-fetch' }
}

function Invoke-UpdateFetch([string]$ExpectedHead, [string]$ExpectedOrigin) {
    $fetchArgs = @('fetch', '--no-tags', '--no-recurse-submodules', 'origin', '+refs/heads/main:refs/remotes/origin/main')
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $result = Invoke-Git $fetchArgs 30
    if (!$result.Started -or $result.TimedOut -or $result.ExitCode -eq 0) { return $result }
    $failure = $result.Stderr
    if ($failure -match 'denied|authentication|authorization|unauthorized|forbidden|credentials|could not read username|repository not found|certificate|host key|\b40[137]\b') { return $result }
    if ($failure -notmatch 'connection reset|(?:connection|operation) timed out|could not resolve host|failed to connect|returned error: 50[234]\b') { return $result }

    Assert-UpdateCheckout $ExpectedHead $ExpectedOrigin
    # Never pass zero: the process helper treats it as an unlimited wait.
    $remaining = [Math]::Floor(30 - $clock.Elapsed.TotalSeconds)
    if ($remaining -lt 1) { return $result }
    return Invoke-Git $fetchArgs $remaining
}

function Get-GitText([string[]]$Arguments) {
    $result = Invoke-Git $Arguments
    if (!$result.Started -or $result.TimedOut -or $result.ExitCode -ne 0) { return $null }
    return ([string]$result.Stdout).Trim()
}

function Test-WorkingTreeClean {
    $status = Get-GitText @('status', '--porcelain=v1', '--untracked-files=all')
    return $null -ne $status -and !$status
}

function Test-Revision([string]$Revision) {
    return $Revision -match '^[0-9a-fA-F]{40,64}$'
}

function Read-AppliedRevision([string]$MarkerPath) {
    if (!(Test-Path -LiteralPath $MarkerPath -PathType Leaf)) { return '' }
    try {
        $value = [IO.File]::ReadAllText($MarkerPath).Trim()
        if (Test-Revision $value) { return $value.ToLowerInvariant() }
    } catch { }
    return ''
}

function Save-AppliedRevision([string]$MarkerPath, [string]$Revision) {
    $temporaryPath = $MarkerPath + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllText($temporaryPath, $Revision + "`n", $script:Utf8NoBom)
        if (Test-Path -LiteralPath $MarkerPath -PathType Leaf) {
            [IO.File]::Replace($temporaryPath, $MarkerPath, [NullString]::Value)
        } else {
            [IO.File]::Move($temporaryPath, $MarkerPath)
        }
    } finally {
        if (Test-Path -LiteralPath $temporaryPath -PathType Leaf) {
            Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-SetupResult([string[]]$SetupArguments, [int]$TimeoutSeconds = 0, [switch]$ReportProfileIdentity) {
    $executable = Join-Path $PSHOME 'powershell.exe'
    if (!(Test-Path -LiteralPath $executable -PathType Leaf)) { $executable = (Get-Process -Id $PID).Path }
    $scriptPath = Join-Path $script:RepoRoot 'setup.ps1'
    $arguments = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $scriptPath) + $SetupArguments
    return Invoke-CapturedProcess $executable $arguments $script:RepoRoot $TimeoutSeconds -ReportProfileIdentity:$ReportProfileIdentity -WriteProfileMarker
}

function Get-ProfileCheck {
    $check = Get-SetupResult @('-CheckProfile') 25 -ReportProfileIdentity
    if (!$check.Started -or $check.ExitCode -ne 0 -or $check.TimedOut) { throw 'profile-check-failed' }
    $response = [regex]::Match(([string]$check.Stdout).Trim(), '\A(?:(?<state>Owned|Missing|Foreign)|(?<state>Owned) (?<key>[a-f0-9]{64}) (?<pending>[01]))\z')
    if (!$response.Success) { throw 'profile-check-failed' }
    return [pscustomobject]@{
        State = $response.Groups['state'].Value
        Key = $response.Groups['key'].Value
        Pending = $response.Groups['pending'].Value -eq '1'
    }
}

function Get-AppliedMarkerPath([string]$GitDirectory, [string]$Key) {
    $name = 'hermes-tiit-applied-revision'
    if ($Key) { $name += '-' + $Key }
    return Join-Path $GitDirectory $name
}

$ok = $false
$message = 'Не удалось проверить обновление.'
$restartRequired = $false
$revision = 'unknown'
$diagnostic = 'unexpected-error'

try {
    $git = Get-Command git -CommandType Application -ErrorAction Stop | Select-Object -First 1
    $rootResult = Invoke-CapturedProcess $git.Source @('rev-parse', '--show-toplevel') $script:RepoRoot 20
    if (!$rootResult.Started -or $rootResult.ExitCode -ne 0) { throw 'git-root' }
    $actualRoot = [IO.Path]::GetFullPath(([string]$rootResult.Stdout).Trim())
    if (![string]::Equals($actualRoot, $script:RepoRoot, [StringComparison]::OrdinalIgnoreCase)) { throw 'not-repository-root' }

    $gitCommon = Get-GitText @('rev-parse', '--git-common-dir')
    if (!$gitCommon) { throw 'git-metadata' }
    if (![IO.Path]::IsPathRooted($gitCommon)) { $gitCommon = Join-Path $script:RepoRoot $gitCommon }
    $lockPath = Join-Path ([IO.Path]::GetFullPath($gitCommon)) 'hermes-tiit-update.lock'
    try {
        $script:LockStream = New-Object IO.FileStream($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    } catch [IO.IOException] {
        $revision = Get-GitText @('rev-parse', 'HEAD')
        if (!(Test-Revision $revision)) { $revision = 'unknown' }
        Write-UpdateDiagnostic 'update-lock-busy'
        Write-UpdateResult $false 'Обновление уже выполняется; повторите позже.' $false $revision
        exit 1
    }

    $revision = Get-GitText @('rev-parse', 'HEAD')
    if (!(Test-Revision $revision)) { throw 'invalid-head' }
    $startRevision = $revision.ToLowerInvariant()
    $branch = Get-GitText @('branch', '--show-current')
    if ($branch -cne 'main') { throw 'wrong-branch' }
    if (!(Test-WorkingTreeClean)) { throw 'dirty-worktree' }
    $originUrl = Get-GitText @('remote', 'get-url', 'origin')
    if (!$originUrl) { throw 'missing-origin' }

    $profile = Get-ProfileCheck
    if ($profile.State -eq 'Foreign') { throw 'foreign-profile' }

    $fetch = Invoke-UpdateFetch $startRevision $originUrl
    $fetchSucceeded = $fetch.Started -and !$fetch.TimedOut -and $fetch.ExitCode -eq 0
    $remoteRevision = Get-GitText @('rev-parse', '--verify', 'refs/remotes/origin/main')
    if (!(Test-Revision $remoteRevision)) { $remoteRevision = '' }
    if (!$remoteRevision) { throw 'missing-origin-main' }

    $usableRemoteRef = [bool]$remoteRevision
    # Even after a failed transfer, only the configured origin/main ref is eligible as a cached candidate.
    $offline = !$fetchSucceeded

    Assert-UpdateCheckout $startRevision $originUrl

    $targetRevision = $remoteRevision.ToLowerInvariant()
    if ($usableRemoteRef) {
        $ancestor = Invoke-Git @('merge-base', '--is-ancestor', 'HEAD', 'refs/remotes/origin/main') 20
        if (!$ancestor.Started -or $ancestor.ExitCode -ne 0) { throw 'local-branch-ahead-or-diverged' }
    }

    $mergeRequired = $targetRevision -ne $startRevision
    if ($mergeRequired) {
        $merge = Invoke-Git @('merge', '--ff-only', '--no-overwrite-ignore', $targetRevision) 30
        if (!$merge.Started -or $merge.ExitCode -ne 0) {
            $afterFailedMerge = Get-GitText @('rev-parse', 'HEAD')
            if ($afterFailedMerge -and $afterFailedMerge -ne $startRevision) {
                $revision = $afterFailedMerge
                $restartRequired = $true
            } elseif (!(Test-WorkingTreeClean)) {
                $restartRequired = $true
            }
            throw 'fast-forward-failed'
        }
        $restartRequired = $true
        $revision = Get-GitText @('rev-parse', 'HEAD')
        if ($revision -ne $targetRevision) { throw 'unexpected-merge-result' }
    }

    $revision = $targetRevision
    $markerPath = Get-AppliedMarkerPath $gitCommon $profile.Key
    $appliedRevision = Read-AppliedRevision $markerPath
    $applyRequired = $mergeRequired -or $appliedRevision -ne $targetRevision -or $profile.State -eq 'Missing' -or $profile.Pending
    if ($applyRequired) {
        $setup = Get-SetupResult @('-Update') 90
        if (!$setup.Started -or $setup.ExitCode -ne 0 -or $setup.TimedOut) { throw 'profile-apply-failed' }
        $applied = Get-ProfileCheck
        if ($applied.State -ne 'Owned' -or $applied.Pending -or ($profile.Key -and $applied.Key -ne $profile.Key)) {
            throw 'profile-apply-failed'
        }
        $markerPath = Get-AppliedMarkerPath $gitCommon $applied.Key
        Save-AppliedRevision $markerPath $targetRevision
    }

    $ok = $true
    if ($restartRequired) {
        $message = 'Обновление установлено. Перезапустите пульт.'
    } elseif ($applyRequired) {
        if ($offline) { $message = 'Нет сети; применена сохранённая версия.' }
        else { $message = 'Профиль TIIT подготовлен.' }
    } elseif ($offline) {
        $message = 'Нет сети; запущена сохранённая версия.'
    } else {
        $message = 'Установлена последняя версия.'
    }
} catch {
    $diagnostic = switch -Regex ([string]$_.Exception.Message) {
        '^wrong-branch$' { 'wrong-branch'; $message = 'Обновление остановлено: переключите клон на ветку main.'; break }
        '^checkout-changed-during-fetch$' { 'checkout-changed-during-fetch'; $message = 'Клон или origin изменился во время проверки. Проверьте git status и адрес origin.'; break }
        '^dirty-worktree$' { 'dirty-worktree'; $message = 'Обновление остановлено: сначала сохраните или уберите локальные изменения.'; break }
        '^missing-origin$' { 'missing-origin'; $message = 'Обновление остановлено: у клона не настроен origin.'; break }
        '^missing-origin-main$' { 'missing-origin-main'; $message = 'Не удалось безопасно определить сохранённую ревизию origin/main.'; break }
        '^foreign-profile$' { 'foreign-profile'; $message = 'Профиль tiit принадлежит другому источнику; он не изменён.'; break }
        '^profile-check-failed$' { 'profile-check-failed'; $message = 'Не удалось безопасно проверить профиль tiit.'; break }
        '^local-branch-ahead-or-diverged$' { 'branch-diverged'; $message = 'Обновление остановлено: локальная ветка разошлась с origin/main.'; break }
        '^fast-forward-failed$' { 'fast-forward-failed'; $message = 'Git получил обновление, но не применил его. Проверьте git status и локальные или игнорируемые файлы, конфликтующие с версией.'; break }
        '^profile-apply-failed$' { 'profile-apply-failed'; $message = 'Файлы обновлены, но применение профиля не завершилось; повторите запуск.'; break }
        default { 'update-failed'; break }
    }
    Write-UpdateDiagnostic $diagnostic
} finally {
    if ($script:LockStream) { $script:LockStream.Dispose() }
}

Write-UpdateResult $ok $message $restartRequired $revision
if ($ok) { exit 0 }
exit 1
