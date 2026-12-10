[CmdletBinding()]
param(
    [switch]$Update,
    [ValidateSet('Install', 'Chat', 'Nous', 'Model', 'Tools', 'Mcp', 'Gateway', 'Sync')]
    [string]$Action = 'Install',
    [switch]$Yolo,
    [switch]$Pause
)

$ErrorActionPreference = 'Stop'

function Install-TiitIfMissing {
    $ErrorActionPreference = 'Continue'
    & hermes profile info tiit 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) { return }

    $ErrorActionPreference = 'Stop'
    & hermes profile install $PSScriptRoot --yes
    if ($LASTEXITCODE -ne 0) { throw 'TIIT profile installation failed.' }
}

$result = 0
try {
    Get-Command hermes -ErrorAction Stop | Out-Null
    if ($Update) {
        & hermes profile update tiit
    } elseif ($Action -eq 'Install') {
        & hermes profile install $PSScriptRoot
    } else {
        if ($Action -eq 'Sync') {
            & git -C $PSScriptRoot pull --ff-only
            if ($LASTEXITCODE -ne 0) { throw 'Git update failed.' }
        }
        Install-TiitIfMissing
        switch ($Action) {
            'Chat' {
                $chatOptions = @('--cli', '--in', (Get-Location).ProviderPath)
                if ($Yolo) { $chatOptions += '--yolo' }
                & hermes -p tiit @chatOptions
            }
            'Nous' { & hermes -p tiit portal login }
            'Model' { & hermes -p tiit model }
            'Tools' { & hermes -p tiit setup tools }
            'Mcp' { & hermes -p tiit mcp picker }
            'Gateway' { & hermes -p tiit setup gateway }
            'Sync' { & hermes profile update tiit --yes }
        }
    }
    $result = $LASTEXITCODE
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    $result = 1
}
if ($Pause -and ($Action -eq 'Sync' -or $result -ne 0)) {
    Read-Host 'Press Enter to close' | Out-Null
}
exit $result
