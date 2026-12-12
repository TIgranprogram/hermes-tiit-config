#requires -Version 5.1
[CmdletBinding()]
param([switch]$RequireNative)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$tempParent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$fixture = Join-Path $tempParent ('TIIT account flow ' + [guid]::NewGuid().ToString('N'))
$originalPath = $env:Path
$originalTest = $env:TIIT_TEST_INSTALLED_ACCOUNTS
$originalRepo = $env:TIIT_ACCOUNTS_TEST_REPO
$originalRoot = $env:TIIT_ACCOUNTS_TEST_ROOT
$utf8 = [Text.UTF8Encoding]::new($true)

function Assert-AccountFlow($Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}

function Invoke-AccountFacade([string]$Script, [string[]]$Options, [int]$ExpectedCode) {
    $processResult = Invoke-TiitRuntimeProcess (Get-Process -Id $PID).Path (
        @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Script) + $Options) 60
    Assert-AccountFlow ($processResult.ExitCode -eq $ExpectedCode -and !$processResult.Stderr -and
        $processResult.Stdout.Trim() -notmatch '[\r\n]|synthetic-secret') 'Account facade leaked data, failed, or timed out.'
    return ConvertFrom-Json -InputObject $processResult.Stdout
}

try {
    . (Join-Path $repo 'runtime.ps1')
    [void][IO.Directory]::CreateDirectory($fixture)
    $app = Join-Path $fixture 'checkout with spaces'
    $bin = Join-Path $fixture 'bin'
    [void][IO.Directory]::CreateDirectory($app)
    [void][IO.Directory]::CreateDirectory($bin)
    $facade = Join-Path $app 'accounts.ps1'
    Copy-Item -LiteralPath (Join-Path $repo 'accounts.ps1') -Destination $facade
    [IO.File]::WriteAllText((Join-Path $bin 'hermes.cmd'), '@exit /b 99', [Text.Encoding]::ASCII)
    $env:Path = "$bin;$originalPath"
    [IO.File]::WriteAllText((Join-Path $app 'runtime.ps1'), @'
function Initialize-TiitProcessEnvironment {}
function Get-TiitHermesInstallDirectory($Executable) { return $PSScriptRoot }
function Get-TiitHermesPython($InstallDirectory) { return 'synthetic Python' }
function Get-TiitHermesPythonLayout($InstallDirectory, $Executable) { return 'Managed' }
function Get-TiitHermesBootstrapCode { return 'bootstrap' }
function Invoke-TiitRuntimeProcess($FileName, $Arguments, $TimeoutSeconds) {
    if ($FileName -cne 'synthetic Python' -or $Arguments[0] -cne '-I' -or $Arguments[6] -cne 'required' -or
        $Arguments[7] -ne $PSScriptRoot -or $Arguments[8] -ne (Join-Path $PSScriptRoot 'accounts-runtime.py')) {
        throw 'Unexpected runtime contract'
    }
    $result = @{provider='openai-codex';state='saved';canSelect=$false;canPrefer=$true;canAdd=$true;accounts=@()}
    $code = 0
    if ($Arguments[9] -eq 'Prefer') {
        $result.ok = $Arguments -ccontains '--account-id=beta' -and $Arguments[-1] -ceq 'profile'
        $code = [int](!$result.ok)
    }
    if ($Arguments[9] -eq 'Rename') {
        $result.ok = $Arguments -ccontains '--account-id=beta' -and $Arguments -ccontains '--scope' -and
            $Arguments -ccontains 'profile' -and $Arguments -ccontains '--account-label=Second profile'
        $result.accounts = @(@{id='beta';label='Second profile';scope='profile';canRename=$true})
        $code = [int](!$result.ok)
    }
    if ($Arguments[9] -eq 'Remove') {
        $result.ok = $Arguments -ccontains '--account-id=beta' -and $Arguments -ccontains '--scope' -and
            $Arguments -ccontains 'profile'
        $result.accounts = @(@{id='alpha';label='Remaining account';scope='profile';canRemove=$false;removeReason='Last account'})
        $code = [int](!$result.ok)
    }
    return @{Started=$true;TimedOut=$false;ExitCode=$code;Stdout=($result | ConvertTo-Json -Compress);Stderr='synthetic-secret'}
}
'@, $utf8)
    $listed = Invoke-AccountFacade $facade @('-Action','List') 0
    Assert-AccountFlow ($listed.state -eq 'saved' -and $listed.canPrefer -and !$listed.canSelect) 'List capabilities changed.'
    $preferred = Invoke-AccountFacade $facade @('-Action','Prefer','-AccountId','beta','-AccountScope','profile') 0
    Assert-AccountFlow ($preferred.ok) 'Profile account preference did not reach the runtime.'
    $refused = Invoke-AccountFacade $facade @('-Action','Prefer','-AccountId','beta','-AccountScope','root') 1
    Assert-AccountFlow (!$refused.ok) 'Root preference was reported as saved.'
    $renamed = Invoke-AccountFacade $facade @('-Action','Rename','-AccountId','beta','-AccountScope','profile','-AccountLabel','Second profile') 0
    Assert-AccountFlow ($renamed.ok -and $renamed.accounts[0].label -eq 'Second profile') 'Rename request did not reach the runtime or return its refreshed list.'
    $invalidRename = Invoke-AccountFacade $facade @('-Action','Rename','-AccountId','beta','-AccountScope','profile','-AccountLabel','   ') 1
    Assert-AccountFlow (!$invalidRename.ok) 'Blank account label was accepted.'
    $removedMock = Invoke-AccountFacade $facade @('-Action','Remove','-AccountId','beta','-AccountScope','profile') 0
    Assert-AccountFlow ($removedMock.ok -and $removedMock.accounts[0].id -eq 'alpha') 'Remove request did not reach the runtime or return the remaining list.'
    $refusedRemove = Invoke-AccountFacade $facade @('-Action','Remove','-AccountId','beta','-AccountScope','root') 1
    Assert-AccountFlow (!$refusedRemove.ok) 'Root removal was reported as successful.'

    $env:Path = $originalPath
    Initialize-TiitProcessEnvironment
    $installed = Get-TiitHermesInstallDirectory
    $python = Get-TiitHermesPython $installed
    if ($python) {
            $env:TIIT_ACCOUNTS_TEST_ROOT = Join-Path $fixture '.hermes'
            $env:TIIT_ACCOUNTS_TEST_REPO = $repo
            [void][IO.Directory]::CreateDirectory($env:TIIT_ACCOUNTS_TEST_ROOT)
            $env:TIIT_TEST_INSTALLED_ACCOUNTS = '1'
            [IO.File]::WriteAllText((Join-Path $env:TIIT_ACCOUNTS_TEST_ROOT 'isolate.py'), @'
import os
import socket
from pathlib import Path

from hermes_constants import get_default_hermes_root

fixture = Path(os.environ["TIIT_ACCOUNTS_TEST_ROOT"]).resolve(strict=True)
if fixture.name != ".hermes" or not fixture.parent.name.startswith("TIIT account flow "):
    raise RuntimeError("Unsafe native test fixture")
os.environ["HERMES_HOME"] = str(fixture)
if get_default_hermes_root().resolve() != fixture:
    raise RuntimeError("Unexpected effective Hermes root")

def deny_network(*args, **kwargs):
    raise RuntimeError("Network disabled for account regression")

socket.socket.connect = socket.socket.connect_ex = socket.socket.sendto = deny_network
'@, $utf8)

            $mode = if ((Get-TiitHermesPythonLayout $installed $python) -eq 'Managed') { 'required' } else { 'legacy' }
            $upstreamBootstrap = Get-TiitHermesBootstrapCode
            $entry = 'script = sys.argv.pop(1)'
            Assert-AccountFlow ($upstreamBootstrap.Contains($entry)) 'Cannot isolate the installed Hermes bootstrap.'
            $bootstrap = $upstreamBootstrap.Replace($entry, "runpy.run_path(os.path.join(os.environ['TIIT_ACCOUNTS_TEST_ROOT'], 'isolate.py')); $entry")
            $native = Invoke-TiitRuntimeProcess $python @(
                '-I', '-B', '-c', $bootstrap, $mode, $installed,
                (Join-Path $PSScriptRoot 'test_accounts_runtime.py')
            ) 60
            if ($native.ExitCode -ne 0) { Write-Output $native.Stderr }
            $receipt = [regex]::Match($native.Stdout, '(?m)^TIIT_NATIVE_ACCOUNTS version=(?<version>[0-9A-Za-z.+-]+) writable=(?<writable>[01])\r?$')
            Assert-AccountFlow ($native.Started -and !$native.TimedOut -and $native.ExitCode -eq 0 -and $receipt.Success) 'Installed Hermes gateway preference regression did not pass.'
            # Bootstrap the existing installation first. Starting Hermes with a brand new data root
            # can provision dependencies into it before our account helper has even been imported.
            Copy-Item -LiteralPath (Join-Path $repo 'accounts-runtime.py') -Destination $app
            [IO.File]::WriteAllText((Join-Path $app 'runtime.ps1'), @'
. (Join-Path $env:TIIT_ACCOUNTS_TEST_REPO 'runtime.ps1')
$upstreamBootstrap = Get-TiitHermesBootstrapCode
function Get-TiitHermesBootstrapCode {
    $entry = 'script = sys.argv.pop(1)'
    if (!$upstreamBootstrap.Contains($entry)) { throw 'Cannot isolate the installed Hermes bootstrap.' }
    return $upstreamBootstrap.Replace($entry, "runpy.run_path(os.path.join(os.environ['TIIT_ACCOUNTS_TEST_ROOT'], 'isolate.py')); $entry")
}
'@, $utf8)
            $missing = Invoke-AccountFacade $facade @('-Action','List') 0
            Assert-AccountFlow ($missing.state -eq 'missing_profile' -and !$missing.canPrefer) 'Missing profile was materialized.'

            $rootStore = @{version=1;providers=@{openrouter=@{api_key='synthetic-root-key'}};credential_pool=@{
                'openai-codex'=@(@{id='rootonly';label='Root';source='manual:loopback_pkce';priority=0;auth_type='oauth';access_token='synthetic-root-access';refresh_token='synthetic-root-refresh'})
            }}
            $rootStorePath = Join-Path $env:TIIT_ACCOUNTS_TEST_ROOT 'auth.json'
            [IO.File]::WriteAllText($rootStorePath, ($rootStore | ConvertTo-Json -Depth 6), $utf8)
            $rootFingerprint = (Get-FileHash -LiteralPath $rootStorePath).Hash

            $profile = Join-Path $env:TIIT_ACCOUNTS_TEST_ROOT 'profiles\tiit'
            [void][IO.Directory]::CreateDirectory($profile)
            [IO.File]::WriteAllText((Join-Path $profile 'config.yaml'), '{}', $utf8)
            $manifest = @{name='tiit';source=$app;version='0.6.3'} | ConvertTo-Json -Compress
            [IO.File]::WriteAllText((Join-Path $profile 'distribution.yaml'), $manifest, $utf8)
            $store = @{version=1; providers=@{nous=@{access_token='synthetic-nous'}};credential_pool=@{'openai-codex'=@(
                @{id='alpha';label='TBD';source='manual:loopback_pkce';priority=0;auth_type='oauth';access_token='synthetic-secret-A';refresh_token='grant-alpha'},
                @{id='beta';label='TBD';source='manual:loopback_pkce';priority=1;auth_type='oauth';access_token='synthetic-secret-B';refresh_token='grant-beta'}
            )}}
            $storePath = Join-Path $profile 'auth.json'
            [IO.File]::WriteAllText($storePath, ($store | ConvertTo-Json -Depth 6), $utf8)
            $fingerprint = (Get-FileHash -LiteralPath $storePath).Hash
            $listed = Invoke-AccountFacade $facade @('-Action','List','-ProfileDirectory',$profile) 0
            $nativeWritable = $receipt.Groups['writable'].Value -eq '1'
            Assert-AccountFlow ($listed.canPrefer -eq $nativeWritable -and $listed.accounts.Count -eq 2 -and
                (Get-FileHash -LiteralPath $storePath).Hash -eq $fingerprint) 'Native listing changed the store or lost accounts.'
            if (!$nativeWritable) {
                foreach ($operation in 'Prefer', 'Rename', 'Remove') {
                    $options = @('-Action', $operation, '-AccountId', 'beta', '-AccountScope', 'profile', '-ProfileDirectory', $profile)
                    if ($operation -eq 'Rename') { $options += @('-AccountLabel', 'Flow renamed') }
                    $blocked = Invoke-AccountFacade $facade $options 1
                    Assert-AccountFlow (!$blocked.ok -and (Get-FileHash -LiteralPath $storePath).Hash -eq $fingerprint -and
                        (Get-FileHash -LiteralPath $rootStorePath).Hash -eq $rootFingerprint -and
                        !(Test-Path -LiteralPath (Join-Path $profile '.tiit-account-labels.json'))) 'Unsupported native write changed the fixture.'
                }
                Write-Output ("Installed Hermes {0} passed gateway and read-only account facade checks against synthetic stores." -f $receipt.Groups['version'].Value)
                Write-Output 'Account facade contract passed.'
                return
            }
            $preferred = Invoke-AccountFacade $facade @('-Action','Prefer','-AccountId','beta','-AccountScope','profile') 0
            Assert-AccountFlow ($preferred.ok -and @($preferred.accounts | Where-Object preferred)[0].id -eq 'beta') 'Native preference was not confirmed.'
            $renamed = Invoke-AccountFacade $facade @('-Action','Rename','-AccountId','beta','-AccountScope','profile','-AccountLabel','Flow renamed') 0
            Assert-AccountFlow ($renamed.ok -and @($renamed.accounts | Where-Object id -eq 'beta')[0].label -eq 'Flow renamed') 'Native rename did not return the updated account.'
            $restarted = Invoke-AccountFacade $facade @('-Action','List','-ProfileDirectory',$profile) 0
            Assert-AccountFlow (@($restarted.accounts | Where-Object preferred).Count -eq 1 -and
                @($restarted.accounts | Where-Object preferred)[0].id -eq 'beta' -and
                @($restarted.accounts | Where-Object id -eq 'beta')[0].label -eq 'Flow renamed') 'Saved preference or custom label did not survive a fresh process.'
            $labelsPath = Join-Path $profile '.tiit-account-labels.json'
            [IO.File]::WriteAllText($labelsPath, (@{alpha='Keep alpha';beta='Remove beta'} | ConvertTo-Json -Compress), $utf8)
            $removed = Invoke-AccountFacade $facade @('-Action','Remove','-AccountId','beta','-AccountScope','profile') 0
            Assert-AccountFlow ($removed.ok -and $removed.accounts.Count -eq 1 -and
                $removed.accounts[0].id -eq 'alpha') 'Native removal did not retain the exact sibling.'
            Assert-AccountFlow ((Get-FileHash -LiteralPath $rootStorePath).Hash -eq $rootFingerprint) 'Native removal changed the root store.'
            $profileAfterRemoval = [IO.File]::ReadAllText($storePath) | ConvertFrom-Json
            Assert-AccountFlow ($profileAfterRemoval.providers.nous.access_token -eq 'synthetic-nous' -and
                $profileAfterRemoval.credential_pool.'openai-codex'.Count -eq 1) 'Native removal changed another provider or retained the deleted row.'
            $labelsAfterRemoval = [IO.File]::ReadAllText($labelsPath) | ConvertFrom-Json
            Assert-AccountFlow ($labelsAfterRemoval.alpha -eq 'Keep alpha' -and !$labelsAfterRemoval.beta) 'Native removal lost a sibling name or kept the deleted name.'
            $afterRemoval = (Get-FileHash -LiteralPath $storePath).Hash
            $repeatRemoval = Invoke-AccountFacade $facade @('-Action','Remove','-AccountId','beta','-AccountScope','profile') 1
            Assert-AccountFlow (!$repeatRemoval.ok -and (Get-FileHash -LiteralPath $storePath).Hash -eq $afterRemoval) 'Repeated removal changed the profile.'
            $listedAfterRemoval = Invoke-AccountFacade $facade @('-Action','List','-ProfileDirectory',$profile) 0
            Assert-AccountFlow ($listedAfterRemoval.accounts.Count -eq 1 -and
                $listedAfterRemoval.accounts[0].id -eq 'alpha' -and $listedAfterRemoval.accounts[0].preferred -and
                !$listedAfterRemoval.accounts[0].canRemove) 'A fresh process did not select and protect the remaining account.'
            Write-Output ("Installed Hermes {0} passed gateway and writable account facade checks against synthetic stores." -f $receipt.Groups['version'].Value)
    } else {
        if ($RequireNative -or (Get-Command hermes -CommandType Application -ErrorAction SilentlyContinue)) {
            throw 'Installed Hermes native regression could not resolve the Python runtime.'
        }
        Write-Output 'SKIP installed Hermes gateway and account facade (Hermes CLI unavailable).'
    }
    Write-Output 'Account facade contract passed.'
} finally {
    $env:Path = $originalPath
    $env:TIIT_TEST_INSTALLED_ACCOUNTS = $originalTest
    $env:TIIT_ACCOUNTS_TEST_ROOT = $originalRoot
    $env:TIIT_ACCOUNTS_TEST_REPO = $originalRepo
    $resolvedFixture = [IO.Path]::GetFullPath($fixture)
    if ([IO.Path]::GetDirectoryName($resolvedFixture) -eq $tempParent -and
        [IO.Path]::GetFileName($resolvedFixture) -match '^TIIT account flow [a-f0-9]{32}$' -and (Test-Path -LiteralPath $resolvedFixture)) {
        Remove-Item -LiteralPath $resolvedFixture -Recurse -Force
    }
}
