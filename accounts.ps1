#requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('Status', 'List', 'Prefer', 'Rename', 'Remove')][string]$Action = 'List',
    [ValidatePattern('^[a-z0-9][a-z0-9_-]{0,63}$')][string]$Provider = 'openai-codex',
    [string]$ProfileDirectory,
    [string]$AccountId,
    [string]$AccountScope,
    [string]$AccountLabel
)

$ErrorActionPreference = 'Stop'
$accountMutation = $Action -in 'Prefer','Rename','Remove'
if ([Console]::IsOutputRedirected) { [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false) }
try {
    . (Join-Path $PSScriptRoot 'runtime.ps1')
    Initialize-TiitProcessEnvironment
    $executable = (Get-Command hermes -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $install = Get-TiitHermesInstallDirectory $executable
    $python = Get-TiitHermesPython $install
    if (!$python) { throw 'Runtime unavailable' }
    $mode = if ((Get-TiitHermesPythonLayout $install $python) -eq 'Managed') { 'required' } else { 'legacy' }
    $arguments = @('-I', '-B', '-X', 'utf8', '-c', (Get-TiitHermesBootstrapCode), $mode, $install,
        (Join-Path $PSScriptRoot 'accounts-runtime.py'), $Action, '--provider', $Provider)
    if ($ProfileDirectory) { $arguments += @('--profile', $ProfileDirectory) }
    if ($accountMutation) {
        if ($AccountId -cnotmatch '^[A-Za-z0-9_-]{1,64}$' -or $AccountScope -cnotin 'profile','root') { throw 'Invalid account' }
        $arguments += @("--account-id=$AccountId", '--scope', $AccountScope)
    }
    if ($Action -eq 'Rename') { $arguments += "--account-label=$AccountLabel" }
    $result = Invoke-TiitRuntimeProcess $python $arguments 30
    if (!$result.Started -or $result.TimedOut -or $result.ExitCode -notin 0,1) { throw 'Probe failed' }
    $record = ConvertFrom-Json -InputObject $result.Stdout
    if ($record.provider -cne $Provider -or $record.state -cnotin 'saved','missing','unknown','unsupported','missing_profile') {
        throw 'Unexpected probe response'
    }
    if ($accountMutation -and $record.ok -isnot [bool]) { throw 'Unexpected update response' }
    $outputRecord = $record
} catch {
    $outputRecord = [ordered]@{ provider=$Provider; state='unknown'; message='Не удалось проверить локальное подключение Hermes.'
        canAdd=$false; canSelect=$false; canPrefer=$false; selectionMode='none'; guest=$false; accounts=@() }
    if ($accountMutation) { $outputRecord.ok = $false }
}
Write-Output (ConvertTo-Json -InputObject $outputRecord -Compress -Depth 4)
if ($accountMutation -and !$outputRecord.ok) { exit 1 }
exit 0
