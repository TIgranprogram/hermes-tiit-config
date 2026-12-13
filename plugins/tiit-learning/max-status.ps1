#requires -Version 5.1
using namespace System.Windows.Automation

# This probe is invoked in a separate process with a timeout. Its only output
# is one status code. Never query titles, text, chat lists or input values.
function Test-TiitMaxProcess([string]$Command, [string]$Dedicated) {
    if (!$Command -or !$Dedicated) { return $false }
    $tokens = @(foreach ($token in [regex]::Matches($Command, '(?:[^\s"]+|"[^"]*")+')) {
        $value = $token.Value.Replace('"', '')
        if ($value -ceq '--') { break }
        $value
    })
    if ($tokens -match '^--type(?:=|$)') { return $false }
    $profiles = @($tokens -match '^--user-data-dir(?:=|$)')
    if ($profiles.Count -ne 1) { return $false }
    return [string]::Equals($profiles[0].TrimEnd('\'), ('--user-data-dir=' + $Dedicated),
                            [StringComparison]::OrdinalIgnoreCase)
}

function Test-TiitMaxAddress([string]$Address) {
    return $Address -match '\Ahttps://web\.max\.ru(?:[/?#][^\x00-\x20\\]*)?\z'
}

function Resolve-TiitMaxStatus([string[]]$States) {
    if (!$States.Count) { return 'missing' }
    if ($States.Count -gt 1) { return 'ambiguous' }
    return $States[0]
}

function Get-TiitMaxControls($Document) {
    $button = [PropertyCondition]::new([AutomationElement]::ControlTypeProperty, [ControlType]::Button)
    $names = [Condition[]]@(
        foreach ($label in @('Чаты','Контакты','Звонки','Настройки','Войти по номеру телефона',
                             'Войти по QR-коду','Войти по QR','Войти по телефону','Войти по номеру')) {
            [PropertyCondition]::new([AutomationElement]::NameProperty, $label)
        }
    )
    $filter = [AndCondition]::new($button, [OrCondition]::new($names))
    $found = @{}
    foreach ($control in $Document.FindAll([TreeScope]::Descendants, $filter)) {
        if (!$control.Current.IsOffscreen) { $found[$control.Current.Name] = $true }
    }
    $menu = @('Чаты','Контакты','Звонки','Настройки' | Where-Object { $found[$_] })
    $login = @($found.Keys -like 'Войти по *')
    if ($login.Count -and $menu.Count) { return 'ambiguous' }
    if ($login.Count) { return 'login' }
    if ($menu.Count -ge 3) { return 'active' }
    return 'unknown'
}

function Get-TiitMaxWindowStates($Walker, $Window) {
    $page = $Walker.GetFirstChild($Window)
    while ($page) {
        if ($page.Current.ControlType -eq [ControlType]::Document -and !$page.Current.IsOffscreen -and
            (Test-TiitMaxAddress $page.GetCurrentPropertyValue([ValuePattern]::ValueProperty))) {
            $result = Get-TiitMaxControls $page
            if (!(Test-TiitMaxAddress $page.GetCurrentPropertyValue([ValuePattern]::ValueProperty))) { $result = 'unknown' }
            $result
        }
        $page = $Walker.GetNextSibling($page)
    }
}

function Get-TiitMaxStatus {
    if (!$env:LOCALAPPDATA) { return 'unknown' }
    $directory = Join-Path $env:LOCALAPPDATA 'Hermes-TIIT\MaxBrowser'
    if (!(Test-Path -LiteralPath $directory -PathType Container -ErrorAction Stop)) { return 'missing' }
    foreach ($item in @($directory, (Split-Path -Parent $directory))) {
        if ((Get-Item -LiteralPath $item -Force -ErrorAction Stop).Attributes -band [IO.FileAttributes]::ReparsePoint) { return 'unknown' }
    }
    $browsers = Get-CimInstance -ClassName Win32_Process -Filter "Name='chrome.exe' OR Name='msedge.exe'" -Property ProcessId,CommandLine -ErrorAction Stop
    $allowed = @{}
    foreach ($browser in $browsers) {
        if (Test-TiitMaxProcess $browser.CommandLine $directory) { $allowed[[int]$browser.ProcessId] = $true }
    }
    if (!$allowed.Count) { return 'missing' }
    Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes -ErrorAction Stop
    $chrome = [PropertyCondition]::new([AutomationElement]::ClassNameProperty, 'Chrome_WidgetWin_1')
    $document = [PropertyCondition]::new([AutomationElement]::ControlTypeProperty, [ControlType]::Document)
    $states = @()
    foreach ($window in [AutomationElement]::RootElement.FindAll([TreeScope]::Children, $chrome)) {
        if (!$allowed[$window.Current.ProcessId]) { continue }
        try {
            # Chrome exposes several empty document placeholders. Include the
            # window in the walk condition so siblings never cross its boundary.
            $boundary = [PropertyCondition]::new([AutomationElement]::NativeWindowHandleProperty, $window.Current.NativeWindowHandle)
            $walker = [TreeWalker]::new([OrCondition]::new($document, $boundary))
            $states += @(Get-TiitMaxWindowStates $walker $window)
        } catch { $states += 'unknown' }
    }
    if (!(Test-Path -LiteralPath $directory -PathType Container -ErrorAction Stop)) { return 'unknown' }
    return Resolve-TiitMaxStatus $states
}

if ($MyInvocation.InvocationName -ne '.') {
    $ErrorActionPreference = 'Stop'
    $WarningPreference = 'SilentlyContinue'
    $ProgressPreference = 'SilentlyContinue'
    try { Get-TiitMaxStatus } catch { 'unknown' }
}
