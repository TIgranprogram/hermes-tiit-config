[CmdletBinding()]
param(
    [switch]$Update
)

$ErrorActionPreference = 'Stop'
Get-Command hermes -ErrorAction Stop | Out-Null

if ($Update) {
    & hermes profile update tiit
} else {
    & hermes profile install $PSScriptRoot
}

if ($LASTEXITCODE -ne 0) {
    exit $LASTEXITCODE
}
