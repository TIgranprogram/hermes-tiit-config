#requires -Version 5.1
using namespace System.Windows.Automation

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'plugins\tiit-learning\max-status.ps1')

function Assert-MaxFixture([bool]$Condition, [string]$Reason) {
    if (!$Condition) { throw $Reason }
}

$folder = 'C:\Users\Fixture User\AppData\Local\Hermes-TIIT\MaxBrowser'
$browser = '"C:\Program Files\Chrome\chrome.exe" '
$dedicated = '--user-data-dir="' + $folder + '"'
foreach ($flag in @($dedicated, ('"--user-data-dir=' + $folder + '"'), $dedicated.ToUpperInvariant())) {
    Assert-MaxFixture (Test-TiitMaxProcess ($browser + $flag + ' https://web.max.ru') $folder) 'Missed dedicated profile.'
}
foreach ($flag in @('', ('--other="' + $folder + '"'), ('--user-data-dir="' + $folder + '2"'),
        ('--user-data-dir="' + $folder + '\child"'), ('--type=renderer ' + $dedicated),
        ('-- ' + $dedicated), ($dedicated + ' --user-data-dir=C:\Other'))) {
    Assert-MaxFixture (!(Test-TiitMaxProcess ($browser + $flag) $folder)) 'Unrelated process accepted.'
}
Assert-MaxFixture (!(Test-TiitMaxProcess $browser '')) 'Ordinary browser accepted without dedicated profile.'
& {
    $previous = $env:LOCALAPPDATA
    try {
        $env:LOCALAPPDATA = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
        function Get-CimInstance { throw 'Must not enumerate browsers before dedicated profile exists.' }
        Assert-MaxFixture ((Get-TiitMaxStatus) -eq 'missing') 'Missing profile should never inspect the normal browser.'
    } finally { $env:LOCALAPPDATA = $previous }
}
Assert-MaxFixture (!(Test-TiitMaxProcess '' $folder)) 'Unavailable command line must not match.'

foreach ($url in @('https://web.max.ru', 'https://WEB.MAX.RU/', 'https://web.max.ru/path?example=1#section')) {
    Assert-MaxFixture (Test-TiitMaxAddress $url) 'Exact HTTPS site rejected.'
}
foreach ($url in @('', 'http://web.max.ru', 'https://web.max.ru.invalid/', 'https://web.max.ru@host.invalid/',
        'https://web.max.ru:8443/', 'https://host.invalid/?target=https://web.max.ru',
        'https://web.max.ru\@host.invalid/', ('https://web.max.ru/' + [char]10 + 'other'))) {
    Assert-MaxFixture (!(Test-TiitMaxAddress $url)) 'Incorrect site accepted.'
}

function New-MaxDocument([string]$Address, [string[]]$Labels, [switch]$Hidden) {
    $page = [pscustomobject]@{
        Current = @{ ControlType = [ControlType]::Document; IsOffscreen = [bool]$Hidden }
        Address = $Address; After = $Address; Labels = $Labels
        Queries = 0; Next = $null
    }
    $page | Add-Member ScriptMethod GetCurrentPropertyValue {
        param($Property)
        if ($Property -ne [ValuePattern]::ValueProperty) { throw 'Unexpected document property.' }
        if ($this.Queries) { return $this.After }
        return $this.Address
    }
    $page | Add-Member ScriptMethod FindAll {
        param($Scope, $Filter)
        if ($Scope -ne [TreeScope]::Descendants -or $Filter -isnot [AndCondition]) { throw 'Missing filter.' }
        $conditions = $Filter.GetConditions()
        if ($conditions[0].Property -ne [AutomationElement]::ControlTypeProperty -or
            $conditions[0].Value -ne [ControlType]::Button.Id) { throw 'Only buttons may be queried.' }
        $this.Queries++
        foreach ($property in $conditions[1].GetConditions()) {
            if ($property.Property -ne [AutomationElement]::NameProperty) { throw 'Unexpected control query.' }
            if ($property.Value -cin $this.Labels) {
                [pscustomobject]@{ Current = @{ IsOffscreen = $false; Name = $property.Value } }
            }
        }
    }
    return $page
}

$walker = [pscustomobject]@{}
$walker | Add-Member ScriptMethod GetFirstChild { param($window) return $window.First }
$walker | Add-Member ScriptMethod GetNextSibling { param($document) return $document.Next }
$address = 'https://web.max.ru/'
$menu = @('Контакты', 'Звонки', 'Настройки')
$empty = New-MaxDocument '' @()
$other = New-MaxDocument 'https://web.max.ru.invalid' $menu
$hidden = New-MaxDocument $address $menu -Hidden
$active = New-MaxDocument $address $menu
$login = New-MaxDocument $address @('Войти по номеру телефона')
$empty.Next = $other
$other.Next = $hidden
$window = @{ First = $empty }
Assert-MaxFixture ((Resolve-TiitMaxStatus @(Get-TiitMaxWindowStates $walker $window)) -ceq 'missing') 'Missing tab.'
$hidden.Next = $active
Assert-MaxFixture ((Resolve-TiitMaxStatus @(Get-TiitMaxWindowStates $walker $window)) -ceq 'active') 'Missed active MAX after placeholders.'
Assert-MaxFixture (!$empty.Queries -and !$other.Queries -and !$hidden.Queries) 'Unrelated document queried.'
$active.Next = $login
Assert-MaxFixture ((Resolve-TiitMaxStatus @(Get-TiitMaxWindowStates $walker $window)) -ceq 'ambiguous') 'Multiple MAX tabs.'
Assert-MaxFixture ((Get-TiitMaxControls $login) -ceq 'login') 'Login controls not recognized.'
$conflict = New-MaxDocument $address ($menu + 'Войти по номеру телефона')
Assert-MaxFixture ((Get-TiitMaxControls $conflict) -ceq 'ambiguous') 'Conflicting indicators.'
$incomplete = New-MaxDocument $address @('Настройки','Контакты')
Assert-MaxFixture ((Get-TiitMaxControls $incomplete) -ceq 'unknown') 'Insufficient indicators.'
$changing = New-MaxDocument $address $menu
$changing.After = 'https://host.invalid/'
Assert-MaxFixture ((Get-TiitMaxWindowStates $walker @{First=$changing}) -ceq 'unknown') 'Document changed during probe.'
'MAX status checks passed with synthetic browser processes and UI Automation controls.'
