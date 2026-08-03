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
        New-Item -ItemType File -Force -Path (Join-Path $tools.FullName 'ProjectCheckCore.psm1') | Out-Null
        New-Item -ItemType File -Force -Path (Join-Path $tools.FullName 'ProjectCheckManifestEngine.psm1') | Out-Null
        New-Item -ItemType File -Force -Path (Join-Path $tools.FullName 'ProjectCheckSafety.psm1') | Out-Null
        New-Item -ItemType File -Force -Path (Join-Path $tools.FullName 'AndroidProjectChecks.psm1') | Out-Null
        @'
param([string]$ProjectCheckCommand, [string]$Root, [Parameter(ValueFromRemainingArguments)]$Remaining)
[pscustomobject]@{ Type = 'Android'; Command = $ProjectCheckCommand; Root = $Root; Remaining = @($Remaining) } |
    ConvertTo-Json -Compress |
    Set-Content -LiteralPath $env:PROJECT_CHECK_CAPTURE
exit 0
'@ | Set-Content -LiteralPath (Join-Path $tools.FullName 'InvokeProjectCheck.ps1')
    }
    else {
        New-Item -ItemType File -Force -Path (Join-Path $tools.FullName 'WindowsProjectChecks.psm1') | Out-Null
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

    $aliasProject = New-TestDirectory 'routing-version-catalog-alias'
    $tempRoots.Add($aliasProject)
    New-Item -ItemType Directory -Force -Path (Join-Path $aliasProject 'app') | Out-Null
    New-Item -ItemType File -Force -Path (Join-Path $aliasProject 'gradlew.bat') | Out-Null
    Set-Content -LiteralPath (Join-Path $aliasProject 'settings.gradle.kts') -Value 'include(":app")'
    Set-Content -LiteralPath (Join-Path $aliasProject 'app\build.gradle.kts') -Value 'plugins { alias(libs.plugins.android.application) }'
    $aliasRoute = Resolve-ProjectCheckRoute -Root $aliasProject -Command 'lc' -AndroidCheckRoot $root -WindowsCheckRoot 'C:\missing'
    Assert-Equal 'Android' $aliasRoute.ProjectType 'Version catalog -plugin-aliasia ei tunnistettu Android-moduuliksi.'

    $conventionProject = New-TestDirectory 'routing-numeris-convention'
    $tempRoots.Add($conventionProject)
    New-Item -ItemType Directory -Force -Path (Join-Path $conventionProject 'feature') | Out-Null
    New-Item -ItemType File -Force -Path (Join-Path $conventionProject 'gradlew') | Out-Null
    Set-Content -LiteralPath (Join-Path $conventionProject 'settings.gradle.kts') -Value 'include(":feature")'
    Set-Content -LiteralPath (Join-Path $conventionProject 'feature\build.gradle.kts') -Value 'plugins { id("numeris.android.compose.library") }'
    $conventionRoute = Resolve-ProjectCheckRoute -Root $conventionProject -Command 'lc' -AndroidCheckRoot $root -WindowsCheckRoot 'C:\missing'
    Assert-Equal 'Android' $conventionRoute.ProjectType 'Numeris-convention-pluginia ei tunnistettu Android-moduuliksi.'

    $targetWorktreeRoot = Split-Path -Parent $root
    foreach ($projectName in @(
        'Anchor',
        'Android-kotlin-starter',
        'Corners_Apart_Android',
        'dBcheck',
        'DropHold',
        'KnitTools',
        'Numeris_Android',
        'fonecheck',
        'runcheck'
    )) {
        $targetRoot = Join-Path $targetWorktreeRoot $projectName
        Assert-True (Test-Path -LiteralPath $targetRoot -PathType Container) "Kohdeworktree $projectName puuttuu todellisesta resolver-testistä."
        $targetRoute = Resolve-ProjectCheckRoute -Root $targetRoot -Command 'lc' -AndroidCheckRoot $root -WindowsCheckRoot 'C:\missing'
        Assert-Equal 'Android' $targetRoute.ProjectType "Todellinen kohdeworktree $projectName ei luokittunut Androidiksi."
        Assert-Equal $targetRoot $targetRoute.Root "Todellisen kohdeworktreen $projectName juuri muuttui."
        Assert-Equal 0 $targetRoute.ExitCode "Todellisen kohdeworktreen $projectName resolveri ei onnistunut."
    }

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
        bc = 'build-check'
        tc = 'test-check'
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

    foreach ($projectLocalCommand in @('rs', 'rst')) {
        $missingLocalRoute = Resolve-ProjectCheckRoute -Root $android -Command $projectLocalCommand -AndroidCheckRoot $root -WindowsCheckRoot 'C:\Dev\Windows-check'
        Assert-Equal 'Android' $missingLocalRoute.ProjectType "Android-juuri katosi komennolla $projectLocalCommand."
        Assert-Equal 2 $missingLocalRoute.ExitCode "Puuttuva projektikomento $projectLocalCommand ei palauttanut ERROR/2:ta."
        Assert-Equal 'COMMAND_NOT_APPLICABLE' $missingLocalRoute.ReasonCode "Puuttuvan projektikomennon $projectLocalCommand syykoodi on väärä."
        Assert-True ([string]::IsNullOrWhiteSpace($missingLocalRoute.EntryPoint)) "Puuttuva projektikomento $projectLocalCommand sai entrypointin."
    }

    $localTools = New-Item -ItemType Directory -Force -Path (Join-Path $android 'tools')
    $localRsPath = Join-Path $localTools.FullName 'rs.ps1'
    Set-Content -LiteralPath $localRsPath -Value 'exit 0'
    $localRoute = Resolve-ProjectCheckRoute -Root $android -Command 'rs' -AndroidCheckRoot $root -WindowsCheckRoot 'C:\Dev\Windows-check'
    Assert-Equal 0 $localRoute.ExitCode 'Olemassa oleva projektikomento ei reitittynyt.'
    Assert-Equal $localRsPath $localRoute.EntryPoint 'Projektikomennon entrypoint on väärä.'
    Assert-Equal 'ProjectScript' $localRoute.InvocationStyle 'Projektikomennon invocation style on väärä.'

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

    $fallbackParent = New-TestDirectory 'routing-broken-sibling'
    $tempRoots.Add($fallbackParent)
    $brokenSibling = Join-Path $fallbackParent 'Android-check'
    New-Item -ItemType Directory -Force -Path (Join-Path $brokenSibling 'tools') | Out-Null
    New-Item -ItemType File -Force -Path (Join-Path $brokenSibling 'tools\ProjectCheckRouting.psm1') | Out-Null
    New-Item -ItemType File -Force -Path (Join-Path $brokenSibling 'tools\InvokeProjectCheck.ps1') | Out-Null
    $fallbackWindows = Join-Path $fallbackParent 'Windows-check'
    New-Item -ItemType Directory -Force -Path $fallbackWindows | Out-Null
    $validDefault = Join-Path $fallbackParent 'valid-default'
    New-FakeInstallation -Path $validDefault -Type Android -CapturePath ''
    $fallbackResult = Resolve-AndroidCheckInstallation -WindowsCheckRoot $fallbackWindows -DefaultRoot $validDefault
    Assert-Equal $validDefault $fallbackResult 'Rikkinäinen sisarus esti validoidun Android-check-oletuksen käytön.'

    $incompleteInstall = Join-Path $fallbackParent 'incomplete-install'
    New-Item -ItemType Directory -Force -Path (Join-Path $incompleteInstall 'tools') | Out-Null
    Copy-Item -LiteralPath $modulePath -Destination (Join-Path $incompleteInstall 'tools\ProjectCheckRouting.psm1')
    New-Item -ItemType File -Force -Path (Join-Path $incompleteInstall 'tools\InvokeProjectCheck.ps1') | Out-Null
    $incompleteRoute = Resolve-ProjectCheckRoute -Root $android -Command 'lc' -AndroidCheckRoot $incompleteInstall -WindowsCheckRoot 'C:\missing'
    Assert-Equal 2 $incompleteRoute.ExitCode 'Backend-moduuleiltaan vajaa Android-check-asennus hyväksyttiin.'
    Assert-Equal 'ANDROID_CHECK_ROOT_INVALID' $incompleteRoute.ReasonCode 'Vajaan asennuksen syykoodi on väärä.'

    $unsafeInstall = Join-Path $fallbackParent 'unsafe-install'
    New-FakeInstallation -Path $unsafeInstall -Type Android -CapturePath ''
    Remove-Item -LiteralPath (Join-Path $unsafeInstall 'tools\ProjectCheckSafety.psm1') -Force
    $unsafeRoute = Resolve-ProjectCheckRoute -Root $android -Command 'lc' -AndroidCheckRoot $unsafeInstall -WindowsCheckRoot 'C:\missing'
    Assert-Equal 2 $unsafeRoute.ExitCode 'Turvallisuusmoduuliltaan vajaa Android-check-asennus hyväksyttiin.'
    Assert-Equal 'ANDROID_CHECK_ROOT_INVALID' $unsafeRoute.ReasonCode 'Turvallisuusmoduuliltaan vajaan asennuksen syykoodi on väärä.'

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
    $profileResult = Invoke-ProfileRoute -ProjectRoot $profileAndroid -Command 'bc' -AndroidCheckRoot $fakeAndroid -WindowsCheckRoot $fakeWindows -CapturePath $capture
    Assert-Equal 0 $profileResult.ExitCode "Profiilin Android-bc-reitti epäonnistui: $($profileResult.Output)"
    $captureData = Get-Content -Raw -LiteralPath $capture | ConvertFrom-Json
    Assert-Equal 'Android' $captureData.Type 'Profiilin bc ei kutsunut Android-entrypointia.'
    Assert-Equal 'build-check' $captureData.Command 'Profiili välitti väärän Android bc -backendin.'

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
