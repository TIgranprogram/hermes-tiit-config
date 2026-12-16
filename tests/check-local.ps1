#requires -Version 5.1
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$source = Split-Path -Parent $PSScriptRoot
$root = Join-Path ([IO.Path]::GetTempPath()) ('tc-' + [IO.Path]::GetRandomFileName())
$copy = Join-Path $root 'src'
$counts = @{ PASS = 0; SKIP = 0; FAIL = 0 }
$created = $false
$oldEncoding = [Console]::OutputEncoding

# Только публичные входы CI. Не обходить дерево checkout, даже если Git недоступен.
$flows = @('runtime-discovery', 'task-runtime', 'offer/panel', 'update-flow', 'experience-flow', 'panel-startup',
    'prepare-flow', 'tools-flow', 'accounts-flow', 'desktop-shortcut', 'learning-flow', 'max-status')
$units = @('test_experience_data.py', 'test_learning.py', 'test_accounts_runtime.py',
    'test_project_study.py', 'test_study_batches.py', 'test_study_materials.py',
    'test_skill_history.py', 'test_study_advice.py', 'test_profile_transfer.py', 'test_vault.py',
    'test_browser_login.py', 'test_check_history.py', 'test_mcp_library.py', 'test_web_session.py',
    'test_max_chat.py', 'test_max_files.py')
$files = @(
    'AGENTS.md', 'Check-TIIT.cmd', 'Hermes-TIIT.cmd', 'Hermes-TIIT.vbs', 'SOUL.md', 'accounts-runtime.py', 'accounts.ps1',
    'assets/Hermes-TIIT.ico', 'config.yaml', 'distribution.yaml', 'experience-data.py', 'mcp-library.py',
    'experience.ps1', 'install.ps1', 'learning-profile.py', 'packaging/DesktopShortcut.ps1',
    'packaging/Launch.ps1', 'packaging/Shortcuts.cs', 'packaging/Uninstall.ps1',
    'packaging/build.ps1', 'panel-skills.ps1', 'panel-tasks.ps1', 'task-runtime.ps1', 'panel-transfer.ps1', 'panel.ps1', 'plugins/tiit-learning/__init__.py',
    'plugins/tiit-learning/plugin.yaml', 'plugins/tiit-learning/check_history.py', 'plugins/tiit-learning/max-status.ps1',
    'plugins/tiit-learning/web_session.py', 'plugins/tiit-learning/max_chat.py', 'plugins/tiit-learning/max_files.py',
    'max-browser.ps1', 'tools/offer/prepare.py','tools/offer/site.py','tools/offer/README.md',
    'tests/offer/test_prepare.py','tests/offer/test_site.py','skills/tiit-offer-prep/SKILL.md','docs/offer-016.md',
    'prepare.ps1', 'profile-transfer.py', 'project-study.py', 'prompts/study-project.md', 'runtime.ps1',
    'setup.ps1', 'skill-catalog.py', 'skills/project-start/SKILL.md', 'status.ps1', 'study-advice.py', 'study-materials.py',
    'tests/installer-flow.ps1', 'tests/check-local.ps1', 'update.ps1', 'vault.py', 'tiit-browser-login.py'
)
foreach ($flow in $flows) { $files += "tests/$flow.ps1" }
foreach ($unit in $units) { $files += "tests/$unit" }

function Write-Result($Status, $Name) {
    $counts[$Status]++
    Write-Host "[$Status] $Name"
}

function Invoke-Check($Name, $Executable, $Arguments, $InputText = $null) {
    if (!$Executable) { Write-Result SKIP "$Name (нет интерпретатора)"; return }
    Write-Host "[RUN] $Name"
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = $Executable
    $start.WorkingDirectory = $copy
    $start.Arguments = $Arguments
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $true
    $start.EnvironmentVariables.Clear()
    foreach ($key in $environment.Keys) { $start.EnvironmentVariables[$key] = $environment[$key] }
    $process = [Diagnostics.Process]::Start($start)
    try {
        if ($InputText) { $process.StandardInput.WriteLine($InputText) }
        $process.StandardInput.Close()
        $process.WaitForExit()
        if ($process.ExitCode -eq 0) { Write-Result PASS $Name }
        elseif ($process.ExitCode -eq 77 -and $Name -eq 'YAML') { Write-Result SKIP 'YAML (нет PyYAML)' }
        else { Write-Result FAIL "$Name (exit $($process.ExitCode))" }
    } finally { $process.Dispose() }
}

try {
    [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
    $null = New-Item -ItemType Directory -Path $root
    $created = $true
    foreach ($file in $files) {
        $path = $source
        foreach ($part in $file.Split('/')) {
            $path = Join-Path $path $part
            if ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint) {
                throw "Ссылка вместо файла поставки: $file"
            }
        }
        $target = Join-Path $copy $file
        $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
        [IO.File]::Copy($path, $target)
    }
    $shells = @('powershell.exe', 'pwsh.exe')
    $tools = @{}
    $dirs = @("$env:SystemRoot\System32", $env:SystemRoot)
    foreach ($name in ($shells + 'git.exe' + 'python.exe')) {
        $programs = @(Get-Command $name -CommandType Application -All -ErrorAction SilentlyContinue |
            Where-Object { $_.Source -notlike '*\Microsoft\WindowsApps\*' })
        if ($programs.Count) {
            $tools[$name] = $programs[0].Source
            # Не добавлять настоящий CLI Hermes из venv в PATH тестовых заглушек.
            foreach ($program in $programs) {
                $dir = Split-Path -Parent $program.Source
                if (!(Test-Path -LiteralPath "$dir\hermes.exe") -and !(Test-Path -LiteralPath "$dir\hermes.cmd")) {
                    $dirs += $dir
                    break
                }
            }
        }
    }
    if (!$tools['python.exe']) {
        # Use only a verified Python from the Hermes managed runtime as the isolated test Python.
        # Do not add the Hermes executable directory to the child PATH.
        . (Join-Path $source 'runtime.ps1')
        $hermesCommand = Get-Command hermes -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($hermesCommand) {
            $installDirectory = Get-TiitHermesInstallDirectory $hermesCommand.Source
            $managedPython = if ($installDirectory) { Get-TiitHermesPython $installDirectory } else { $null }
            if ($managedPython -and !(Test-Path -LiteralPath (Join-Path (Split-Path -Parent $managedPython) 'hermes.exe')) -and
                !(Test-Path -LiteralPath (Join-Path (Split-Path -Parent $managedPython) 'hermes.cmd'))) {
                $managedPythonDirectory = Split-Path -Parent $managedPython
                $tools['python.exe'] = $managedPython
                $dirs += $managedPythonDirectory
                Write-Host '[INFO] Using the verified Hermes managed Python for isolated tests.'
            }
        }
    }
    $environment = @{
        PATH = $dirs -join ';'; HOME = "$root\home"; USERPROFILE = "$root\home"
        LOCALAPPDATA = "$root\local"; APPDATA = "$root\app"; HERMES_HOME = "$root\home\hermes"
        TEMP = $root; TMP = $root; TMPDIR = $root; GIT_CONFIG_NOSYSTEM = '1'
        GIT_CONFIG_GLOBAL = "$root\gitconfig"; GIT_ALLOW_PROTOCOL = 'file'; GIT_TERMINAL_PROMPT = '0'
        PYTHONDONTWRITEBYTECODE = '1'; PYTHONNOUSERSITE = '1'; PIP_NO_INDEX = '1'
        POWERSHELL_TELEMETRY_OPTOUT = '1'; POWERSHELL_UPDATECHECK = 'Off'; DOTNET_CLI_TELEMETRY_OPTOUT = '1'
    }
    foreach ($key in 'SystemRoot','windir','ComSpec','PATHEXT','ProgramFiles','ProgramFiles(x86)','ProgramData','SystemDrive','PROCESSOR_ARCHITECTURE','NUMBER_OF_PROCESSORS') {
        $value = [Environment]::GetEnvironmentVariable($key)
        if ($value) { $environment[$key] = $value }
    }
    foreach ($key in 'LOCALAPPDATA','APPDATA','HERMES_HOME') { $null = [IO.Directory]::CreateDirectory($environment[$key]) }
    $flags = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass'
    foreach ($shell in $shells) {
        Invoke-Check "$shell parse" $tools[$shell] ($flags + ' -Command "$ErrorActionPreference = ''Stop''; Get-ChildItem -File -Recurse -Filter *.ps1 | ForEach-Object { [void][scriptblock]::Create((Get-Content -LiteralPath $_.FullName -Raw)) }"')
        Write-Result SKIP "$shell installer-flow.ps1 (реестр)"
        foreach ($flow in $flows) {
            if ($flow -in 'update-flow','experience-flow' -and !$tools['git.exe']) {
                Write-Result SKIP "$shell $flow (нет Git)"; continue
            }
            # PS 5.1 иначе декодирует UTF-8 дочерних сценариев в кодировке OEM.
            $run = '[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false); & .\tests\{0}.ps1; if (!$?) {{ exit 1 }}' -f $flow
            Invoke-Check "$shell $flow" $tools[$shell] ($flags + ' -Command "' + $run + '"')
        }
    }
    Write-Result SKIP 'packaging/build.ps1 (сборка установщика)'
    Write-Result SKIP 'PSScriptAnalyzer (установка только в CI)'
    $python = $tools['python.exe']
    foreach ($unit in $units) { Invoke-Check $unit $python "-I -B -m unittest discover -s tests -p $unit" }
    Invoke-Check 'offer site' $python '-I -B -X utf8 tests/offer/test_site.py'
    Invoke-Check 'offer prepare' $python '-I -B -X utf8 -' @'
from importlib.util import find_spec
import runpy
if not find_spec('PIL'):
    raise SystemExit(77)
runpy.run_path('tests/offer/test_prepare.py', run_name='__main__')
'@
    Invoke-Check 'Python AST' $python '-I -B -' @'
import ast, pathlib
for p in pathlib.Path('.').rglob('*.py'):
    ast.parse(p.read_text(encoding='utf-8'), filename=str(p))
'@
    Invoke-Check 'YAML' $python '-I -B -' @'
from pathlib import Path
from importlib.util import find_spec
if not find_spec('yaml'):
    raise SystemExit(77)
import yaml
def load(name):
    data = yaml.safe_load(Path(name).read_text(encoding='utf-8-sig'))
    if not isinstance(data, dict) or not data:
        raise ValueError(name)
    return data
load('config.yaml')
manifest = load('distribution.yaml')
owned = ['SOUL.md', 'config.yaml', 'skills/project-start', 'plugins/tiit-learning/__init__.py',
         'plugins/tiit-learning/check_history.py', 'plugins/tiit-learning/max-status.ps1', 'plugins/tiit-learning/web_session.py',
         'plugins/tiit-learning/max_chat.py', 'plugins/tiit-learning/max_files.py', 'plugins/tiit-learning/plugin.yaml', 'distribution.yaml']
if manifest.get('version') != '0.16.1' or manifest.get('distribution_owned') != owned:
    raise ValueError('distribution.yaml: version or distribution_owned')
plugin = load('plugins/tiit-learning/plugin.yaml')
if plugin.get('name') != 'tiit-learning' or not {'pre_llm_call', 'pre_tool_call', 'post_llm_call'}.issubset(plugin.get('provides_hooks', [])):
    raise ValueError('plugin.yaml: name or provides_hooks')
'@
} catch {
    Write-Result FAIL $_.Exception.Message
} finally {
    try { if ($created) { Remove-Item -LiteralPath $root -Recurse -Force } }
    catch { Write-Result FAIL "Очистка: $($_.Exception.Message)" }
    [Console]::OutputEncoding = $oldEncoding
}
Write-Host "PASS: $($counts.PASS)  SKIP: $($counts.SKIP)  FAIL: $($counts.FAIL)"
if ($counts.FAIL -or !$counts.PASS) { exit 1 }
exit 0
