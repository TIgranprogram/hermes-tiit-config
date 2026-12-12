#requires -Version 5.1
[CmdletBinding()]
param([string]$OutputDirectory)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
if (!$OutputDirectory) { $OutputDirectory = Join-Path $root 'dist' }
$compiler = @('Framework64', 'Framework') | ForEach-Object {
    Join-Path $env:SystemRoot "Microsoft.NET\$_\v4.0.30319\csc.exe"
} | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
if (!$compiler) { throw 'The Windows .NET Framework C# compiler (csc.exe) was not found.' }

$OutputDirectory = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)
[void][IO.Directory]::CreateDirectory($OutputDirectory)
$output = Join-Path $OutputDirectory 'Hermes-TIIT-Setup.exe'
$sources = @('install.ps1', 'runtime.ps1', 'packaging\Launch.ps1', 'packaging\Uninstall.ps1',
    'packaging\Shortcuts.cs', 'packaging\DesktopShortcut.ps1', 'assets\Hermes-TIIT.ico')
$resources = foreach ($file in $sources) {
    $source = Join-Path $root $file
    if (!(Test-Path -LiteralPath $source -PathType Leaf)) { throw "Missing build input: $file" }
    '/resource:' + $source + ',' + [IO.Path]::GetFileName($file)
}
$staging = Join-Path $OutputDirectory ([guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($staging)
try {
    $image = Join-Path $staging ([IO.Path]::GetFileName($output))
    $icon = Join-Path $root 'assets\Hermes-TIIT.ico'
    & $compiler /nologo /target:winexe /platform:anycpu /optimize+ /codepage:65001 /reference:System.Windows.Forms.dll /reference:System.Drawing.dll "/win32icon:$icon" "/out:$image" @resources (Join-Path $PSScriptRoot 'Installer.cs')
    if ($LASTEXITCODE -ne 0) { throw "csc.exe failed with exit code $LASTEXITCODE." }
    Move-Item -LiteralPath $image -Destination $output -Force
} finally {
    if ([IO.File]::Exists($image)) { [IO.File]::Delete($image) }
    [IO.Directory]::Delete($staging)
}
Get-Item -LiteralPath $output
