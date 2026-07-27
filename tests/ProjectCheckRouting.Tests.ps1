$ErrorActionPreference = 'Stop'

$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$modulePath = Join-Path $root 'tools\ProjectCheckRouting.psm1'
$profilePath = 'C:\Users\emmah\Documents\PowerShell\Microsoft.PowerShell_profile.ps1'

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) {
        throw $Message
    }
}

function Assert-Equal {
    param($Expected, $Actual, [string]$Message)
    if ($Expected -ne $Actual) {
        throw "$Message Odotettu '$Expected', saatu '$Actual'."
    }
}

function New-TestDirectory {
    param([string]$Name)
    $path = Join-Path ([IO.Path]::GetTempPath()) "$Name-$([Guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Force -Path $path | Out-Null
    return $path
}

function New-AndroidProject {
    param([string]$Path)
    New-Item -ItemType Directory -Force -Path (Join-Path $Path 'app\src\main') | Out-Null
    New-Item -ItemType File -Force -Path (Join-Path $Path 'gradlew.bat') | Out-Null
    Set-Content -LiteralPath (Join-Path $Path 'settings.gradle.kts') -Value 'include(":app")'
    Set-Content -LiteralPath (Join-Path $Path 'app\build.gradle.kts') -Value 'plugins { id("com.android.application") }'
}

function New-WindowsProject {
    param([string]$Path)
    New-Item -ItemType Directory -Force -Path (Join-Path $Path 'src\App') | Out-Null
    Set-Content -LiteralPath (Join-Path $Path 'App.slnx') -Value '<Solution />'
}

function New-FakeInstallation {
    param(
        [string]$Path,
        [ValidateSet('Android', 'Windows')][string]$Type,
        [string]$CapturePath
    )

    $tools = New-Item -ItemType Directory -Force -Path (Join-Path $Path 'tools')
    if ($Type -eq 'Android') {
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $tools.FullName 'ProjectCheckRouting.psm1')
        @'
param([string]$ProjectCheckCommand, [string]$Root, [Parameter(ValueFromRemainingArguments)]$Remaining)
[pscustomobject]@{ Type = 'Android'; Command = $ProjectCheckCommand; Root = $Root; Remaining = @($Remaining) } |
    ConvertTo-Json -Compress |
    Set-Content -LiteralPath $env:PROJECT_CHECK_CAPTURE
exit 0
'@ | Set-Content -LiteralPath (Join-Path $tools.FullName 'InvokeProjectCheck.ps1')
    }
    else {
        @'
param([string]$Check, [string]$Root, [Parameter(ValueFromRemainingArguments)]$Remaining)
[pscustomobject]@{ Type = 'Windows'; Command = $Check; Root = $Root; Remaining = @($Remaining) } |
    ConvertTo-Json -Compress |
    Set-Content -LiteralPath $env:PROJECT_CHECK_CAPTURE
exit 0
'@ | Set-Content -LiteralPath (Join-Path $tools.FullName 'InvokeWindowsProjectCheck.ps1')
    }
}

function Invoke-ProfileRoute {
    param(
        [string]$ProjectRoot,
        [string]$Command,
        [string]$AndroidCheckRoot,
        [string]$WindowsCheckRoot,
        [string]$CapturePath
    )

    $escapedProfile = $profilePath.Replace("'", "''")
    $escapedRoot = $ProjectRoot.Replace("'", "''")
    $escapedCommand = $Command.Replace("'", "''")
    $script = @"
`$ErrorActionPreference = 'Stop'
. '$escapedProfile'
Set-Location -LiteralPath '$escapedRoot'
& '$escapedCommand' -ResolveOnly
`$routeExit = if (`$null -eq `$global:LASTEXITCODE) { 0 } else { [int]`$global:LASTEXITCODE }
exit `$routeExit
"@

    $previousAndroid = $env:ANDROID_CHECK_ROOT
    $previousWindows = $env:WINDOWS_CHECK_ROOT
    $previousCapture = $env:PROJECT_CHECK_CAPTURE
    try {
        $env:ANDROID_CHECK_ROOT = $AndroidCheckRoot
        $env:WINDOWS_CHECK_ROOT = $WindowsCheckRoot
        $env:PROJECT_CHECK_CAPTURE = $CapturePath
        $result = & pwsh.exe -NoProfile -Command $script 2>&1
        return [pscustomobject]@{
            ExitCode = $LASTEXITCODE
            Output = ($result | Out-String)
        }
    }
    finally {
        $env:ANDROID_CHECK_ROOT = $previousAndroid
        $env:WINDOWS_CHECK_ROOT = $previousWindows
        $env:PROJECT_CHECK_CAPTURE = $previousCapture
    }
}

$tempRoots = [Collections.Generic.List[string]]::new()
try {
    Assert-True (Test-Path -LiteralPath $modulePath) 'ProjectCheckRouting.psm1 puuttuu.'
    Import-Module $modulePath -Force

    $android = New-TestDirectory 'routing-android'
    $tempRoots.Add($android)
    New-AndroidProject -Path $android
    $nested = New-Item -ItemType Directory -Force -Path (Join-Path $android 'app\src\main\kotlin\example')

    $route = Resolve-ProjectCheckRoute -Root $nested.FullName -Command 'lc' -AndroidCheckRoot $root -WindowsCheckRoot 'C:\missing'
    Assert-Equal 'Android' $route.ProjectType 'Sisäkkäisen Android-hakemiston tyyppi on väärä.'
    Assert-Equal $android $route.Root 'Lähintä Android-juurta ei löytynyt.'
    Assert-Equal 'lint-check' $route.BackendCommand 'Androidin lc-komentokartta on väärä.'
    Assert-Equal (Join-Path $root 'tools\InvokeProjectCheck.ps1') $route.EntryPoint 'Android ei reitittynyt kanoniseen entrypointiin.'
    Assert-Equal 0 $route.ExitCode 'Kelvollisen Android-reitin exit-koodi on väärä.'

    $androidCommands = [ordered]@{
        lc = 'lint-check'
        sc = 'security-check'
        ac = 'android-check'
        dc = 'dependency-check'
        ss = 'secret-scan'
        ds = 'deep-sec'
        ms = 'mobsf-scan'
        os = 'osv-scan'
        ql = 'codeql-check'
        db = 'dependabot-check'
        pc = 'pmd-check'
        cs = 'compose-stability'
        cr = 'compose-rules'
        ga = 'google-android-security'
        sentry = 'sentry'
    }
    foreach ($command in $androidCommands.Keys) {
        $mapped = Resolve-ProjectCheckRoute -Root $android -Command $command -AndroidCheckRoot $root -WindowsCheckRoot 'C:\missing'
        Assert-Equal 'Android' $mapped.ProjectType "Android-komennon $command projektityyppi on väärä."
        Assert-Equal $androidCommands[$command] $mapped.BackendCommand "Android-komennon $command backend-kartta on väärä."
        Assert-Equal 0 $mapped.ExitCode "Android-komento $command ei ratkennut onnistuneesti."
    }

    foreach ($missing in @('wrapper', 'settings', 'module')) {
        $candidate = New-TestDirectory "routing-missing-$missing"
        $tempRoots.Add($candidate)
        New-AndroidProject -Path $candidate
        switch ($missing) {
            'wrapper' { Remove-Item -LiteralPath (Join-Path $candidate 'gradlew.bat') }
            'settings' { Remove-Item -LiteralPath (Join-Path $candidate 'settings.gradle.kts') }
            'module' { Remove-Item -LiteralPath (Join-Path $candidate 'app\build.gradle.kts') }
        }
        $invalid = Resolve-ProjectCheckRoute -Root $candidate -Command 'lc' -AndroidCheckRoot $root -WindowsCheckRoot 'C:\missing'
        Assert-Equal 'Unknown' $invalid.ProjectType "Android hyväksyttiin ilman merkkiä '$missing'."
        Assert-Equal 2 $invalid.ExitCode "Virheellinen Android-ehdokas ei palauttanut ERROR/2:ta ($missing)."
    }

    $generatedOnly = New-TestDirectory 'routing-generated-only'
    $tempRoots.Add($generatedOnly)
    New-Item -ItemType File -Force -Path (Join-Path $generatedOnly 'gradlew') | Out-Null
    Set-Content -LiteralPath (Join-Path $generatedOnly 'settings.gradle') -Value 'rootProject.name = "fake"'
    New-Item -ItemType Directory -Force -Path (Join-Path $generatedOnly 'build\fake') | Out-Null
    Set-Content -LiteralPath (Join-Path $generatedOnly 'build\fake\build.gradle.kts') -Value 'plugins { id("org.jetbrains.kotlin.jvm") }'
    $generatedRoute = Resolve-ProjectCheckRoute -Root $generatedOnly -Command 'lc' -AndroidCheckRoot $root -WindowsCheckRoot 'C:\missing'
    Assert-Equal 'Unknown' $generatedRoute.ProjectType 'Generoitu build-puu tulkittiin Kotlin-moduuliksi.'

    $windows = New-TestDirectory 'routing-windows'
    $tempRoots.Add($windows)
    New-WindowsProject -Path $windows
    $windowsRoute = Resolve-ProjectCheckRoute -Root (Join-Path $windows 'src\App') -Command 'bc' -AndroidCheckRoot $root -WindowsCheckRoot 'C:\Dev\Windows-check'
    Assert-Equal 'Windows' $windowsRoute.ProjectType 'Sisäkkäisen Windows-hakemiston tyyppi on väärä.'
    Assert-Equal $windows $windowsRoute.Root 'Lähintä Windows-juurta ei löytynyt.'
    Assert-Equal 'build' $windowsRoute.BackendCommand 'Windowsin bc-komentokartta on väärä.'

    $windowsCommands = [ordered]@{
        lc = 'lint'
        sc = 'security'
        bc = 'build'
        tc = 'test'
        dc = 'dependency'
        ss = 'secret'
        ql = 'codeql'
        db = 'dependabot'
    }
    foreach ($command in $windowsCommands.Keys) {
        $mapped = Resolve-ProjectCheckRoute -Root $windows -Command $command -AndroidCheckRoot $root -WindowsCheckRoot 'C:\Dev\Windows-check'
        Assert-Equal 'Windows' $mapped.ProjectType "Windows-komennon $command projektityyppi on väärä."
        Assert-Equal $windowsCommands[$command] $mapped.BackendCommand "Windows-komennon $command backend-kartta on väärä."
        Assert-Equal 0 $mapped.ExitCode "Windows-komento $command ei ratkennut onnistuneesti."
    }

    $noSolution = New-TestDirectory 'routing-no-solution'
    $tempRoots.Add($noSolution)
    New-Item -ItemType Directory -Force -Path (Join-Path $noSolution 'src') | Out-Null
    $noSolutionRoute = Resolve-ProjectCheckRoute -Root $noSolution -Command 'bc' -AndroidCheckRoot $root -WindowsCheckRoot 'C:\Dev\Windows-check'
    Assert-Equal 'Unknown' $noSolutionRoute.ProjectType 'Windows-projekti hyväksyttiin ilman solutionia.'
    Assert-Equal 2 $noSolutionRoute.ExitCode 'Tuntematon hakemisto ei palauttanut ERROR/2:ta.'

    foreach ($unsupported in @('bc', 'tc', 'rs', 'rst')) {
        $unsupportedRoute = Resolve-ProjectCheckRoute -Root $android -Command $unsupported -AndroidCheckRoot $root -WindowsCheckRoot 'C:\Dev\Windows-check'
        Assert-Equal 'Android' $unsupportedRoute.ProjectType "Android-juuri katosi komennolla $unsupported."
        Assert-Equal 2 $unsupportedRoute.ExitCode "Tukematon Android-komento $unsupported ei palauttanut ERROR/2:ta."
        Assert-True ([string]::IsNullOrWhiteSpace($unsupportedRoute.EntryPoint)) "Tukematon Android-komento $unsupported sai entrypointin."
    }

    $invalidAndroidInstall = Resolve-ProjectCheckRoute -Root $android -Command 'lc' -AndroidCheckRoot 'C:\missing-android-check' -WindowsCheckRoot 'C:\missing'
    Assert-Equal 2 $invalidAndroidInstall.ExitCode 'Virheellinen Android-check-juuri ei palauttanut ERROR/2:ta.'
    Assert-Equal 'ANDROID_CHECK_ROOT_INVALID' $invalidAndroidInstall.ReasonCode 'Virheellisen Android-check-juuren syykoodi on väärä.'

    $invalidWindowsInstall = Resolve-ProjectCheckRoute -Root $windows -Command 'bc' -AndroidCheckRoot $root -WindowsCheckRoot 'C:\missing-windows-check'
    Assert-Equal 2 $invalidWindowsInstall.ExitCode 'Virheellinen Windows-check-juuri ei palauttanut ERROR/2:ta.'
    Assert-Equal 'WINDOWS_CHECK_ROOT_INVALID' $invalidWindowsInstall.ReasonCode 'Virheellisen Windows-check-juuren syykoodi on väärä.'

    $installParent = New-TestDirectory 'routing-install-parent'
    $tempRoots.Add($installParent)
    $siblingAndroid = Join-Path $installParent 'Android-check'
    $siblingWindows = Join-Path $installParent 'Windows-check'
    New-FakeInstallation -Path $siblingAndroid -Type Android -CapturePath ''
    New-FakeInstallation -Path $siblingWindows -Type Windows -CapturePath ''
    $resolvedSibling = Resolve-AndroidCheckInstallation -WindowsCheckRoot $siblingWindows -DefaultRoot 'C:\missing-default'
    Assert-Equal $siblingAndroid $resolvedSibling 'Validoitua Android-check-sisarusta ei valittu.'

    $profileFixture = New-TestDirectory 'routing-profile'
    $tempRoots.Add($profileFixture)
    $fakeAndroid = Join-Path $profileFixture 'Android-check'
    $fakeWindows = Join-Path $profileFixture 'Windows-check'
    $capture = Join-Path $profileFixture 'capture.json'
    New-FakeInstallation -Path $fakeAndroid -Type Android -CapturePath $capture
    New-FakeInstallation -Path $fakeWindows -Type Windows -CapturePath $capture

    $profileAndroid = Join-Path $profileFixture 'android-project'
    New-AndroidProject -Path $profileAndroid
    $profileResult = Invoke-ProfileRoute -ProjectRoot $profileAndroid -Command 'lc' -AndroidCheckRoot $fakeAndroid -WindowsCheckRoot $fakeWindows -CapturePath $capture
    Assert-Equal 0 $profileResult.ExitCode "Profiilin Android-reitti epäonnistui: $($profileResult.Output)"
    $captureData = Get-Content -Raw -LiteralPath $capture | ConvertFrom-Json
    Assert-Equal 'Android' $captureData.Type 'Profiili ei kutsunut Android-entrypointia.'
    Assert-Equal 'lint-check' $captureData.Command 'Profiili välitti väärän Android-komennon.'
    Assert-Equal $profileAndroid $captureData.Root 'Profiili välitti väärän Android-juuren.'

    Remove-Item -LiteralPath $capture -Force
    $profileWindows = Join-Path $profileFixture 'windows-project'
    New-WindowsProject -Path $profileWindows
    $profileResult = Invoke-ProfileRoute -ProjectRoot $profileWindows -Command 'bc' -AndroidCheckRoot $fakeAndroid -WindowsCheckRoot $fakeWindows -CapturePath $capture
    Assert-Equal 0 $profileResult.ExitCode "Profiilin Windows-reitti epäonnistui: $($profileResult.Output)"
    $captureData = Get-Content -Raw -LiteralPath $capture | ConvertFrom-Json
    Assert-Equal 'Windows' $captureData.Type 'Profiili ei kutsunut Windows-entrypointia.'
    Assert-Equal 'build' $captureData.Command 'Profiili välitti väärän Windows-komennon.'

    Remove-Item -LiteralPath $capture -Force
    $profileUnknown = Join-Path $profileFixture 'unknown'
    New-Item -ItemType Directory -Force -Path $profileUnknown | Out-Null
    $profileResult = Invoke-ProfileRoute -ProjectRoot $profileUnknown -Command 'lc' -AndroidCheckRoot $fakeAndroid -WindowsCheckRoot $fakeWindows -CapturePath $capture
    Assert-Equal 2 $profileResult.ExitCode 'Profiilin unknown-reitti ei palauttanut ERROR/2:ta.'
    Assert-True ($profileResult.Output -match 'ERROR') 'Profiilin unknown-reitti ei tulostanut turvallista ERROR-viestiä.'
    Assert-True (-not (Test-Path -LiteralPath $capture)) 'Unknown-reitti kutsui analyysientrypointia.'

    Write-Host 'ProjectCheckRouting.Tests.ps1 OK'
}
finally {
    foreach ($path in $tempRoots) {
        if (Test-Path -LiteralPath $path) {
            Remove-Item -LiteralPath $path -Recurse -Force
        }
    }
}
