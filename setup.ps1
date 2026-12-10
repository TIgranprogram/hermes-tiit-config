[CmdletBinding()]
param(
    [switch]$Update,
    [switch]$Menu
)

$ErrorActionPreference = 'Stop'
Get-Command hermes -ErrorAction Stop | Out-Null

function Install-TiitIfMissing {
    & hermes profile info tiit 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) { return }

    & hermes profile install $PSScriptRoot --yes
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}

if (!$Menu) {
    if ($Update) {
        & hermes profile update tiit
    } else {
        & hermes profile install $PSScriptRoot
    }
    exit $LASTEXITCODE
}

Write-Host 'Hermes TIIT'
Write-Host '1. Open chat'
Write-Host '2. Set up model (first run)'
Write-Host '3. Get updates from GitHub'
$choice = Read-Host 'Choose 1, 2 or 3 (Enter = 1)'

switch ($choice) {
    { $_ -in '', '1' } {
        Install-TiitIfMissing
        & hermes -p tiit chat
        exit $LASTEXITCODE
    }
    '2' {
        Install-TiitIfMissing
        & hermes -p tiit setup
        exit $LASTEXITCODE
    }
    '3' {
        & git -C $PSScriptRoot pull --ff-only
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
        Install-TiitIfMissing
        & hermes profile update tiit --yes
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
        Read-Host 'Update complete. Press Enter to close' | Out-Null
    }
    default { throw 'Choose 1, 2 or 3.' }
}
