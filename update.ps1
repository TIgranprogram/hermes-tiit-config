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

function Invoke-CapturedProcess([string]$FileName, [string[]]$Arguments, [string]$WorkingDirectory, [int]$TimeoutSeconds = 0) {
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

function Get-SetupResult([string[]]$SetupArguments, [int]$TimeoutSeconds = 0) {
    $executable = Join-Path $PSHOME 'powershell.exe'
    if (!(Test-Path -LiteralPath $executable -PathType Leaf)) { $executable = (Get-Process -Id $PID).Path }
    $scriptPath = Join-Path $script:RepoRoot 'setup.ps1'
    $arguments = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $scriptPath) + $SetupArguments
    return Invoke-CapturedProcess $executable $arguments $script:RepoRoot $TimeoutSeconds
}

function Get-ProfileCheck {
    $check = Get-SetupResult @('-CheckProfile') 25
    if (!$check.Started -or $check.ExitCode -ne 0 -or $check.TimedOut) { return 'Error' }
    $tokens = @(([string]$check.Stdout).Trim() -split '\s+')
    if ($tokens.Count -ne 1 -or $tokens[0] -notin 'Owned', 'Missing', 'Foreign') { return 'Error' }
    return $tokens[0]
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
    if ($branch -ne 'main') { throw 'wrong-branch' }
    if (!(Test-WorkingTreeClean)) { throw 'dirty-worktree' }
    $configuredRemotes = Get-GitText @('remote')
    if (!$configuredRemotes -or @($configuredRemotes -split '\r?\n') -notcontains 'origin') { throw 'missing-origin' }

    $profileState = Get-ProfileCheck
    if ($profileState -eq 'Foreign') { throw 'foreign-profile' }
    if ($profileState -eq 'Error') { throw 'profile-check-failed' }

    $fetch = Invoke-Git @('fetch', '--no-tags', '--no-recurse-submodules', 'origin', '+refs/heads/main:refs/remotes/origin/main') 30
    $fetchSucceeded = $fetch.Started -and !$fetch.TimedOut -and $fetch.ExitCode -eq 0
    $remoteRevision = Get-GitText @('rev-parse', '--verify', 'refs/remotes/origin/main')
    if (!(Test-Revision $remoteRevision)) { $remoteRevision = '' }
    if (!$remoteRevision) { throw 'missing-origin-main' }

    $usableRemoteRef = [bool]$remoteRevision
    # Even after a failed transfer, only the configured origin/main ref is eligible as a cached candidate.
    $offline = !$fetchSucceeded

    $currentAfterFetch = Get-GitText @('rev-parse', 'HEAD')
    $branchAfterFetch = Get-GitText @('branch', '--show-current')
    if ($currentAfterFetch -ne $startRevision -or $branchAfterFetch -ne 'main' -or !(Test-WorkingTreeClean)) {
        throw 'checkout-changed-during-fetch'
    }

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
    $markerPath = Join-Path ([IO.Path]::GetFullPath($gitCommon)) 'hermes-tiit-applied-revision'
    $appliedRevision = Read-AppliedRevision $markerPath
    $applyRequired = $mergeRequired -or $appliedRevision -ne $targetRevision -or $profileState -eq 'Missing'
    if ($applyRequired) {
        $setup = Get-SetupResult @('-Update')
        if (!$setup.Started -or $setup.ExitCode -ne 0 -or $setup.TimedOut) { throw 'profile-apply-failed' }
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
