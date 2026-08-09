#Requires -Version 5.1

$ErrorActionPreference = "Stop"
$env:ANDROID_CHECK_ALLOW_LEGACY_CONFIG = "1"

$workspaceRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $workspaceRoot "tools\AndroidProjectChecks.psm1"
$profilePath = Join-Path $HOME "Documents\PowerShell\Microsoft.PowerShell_profile.ps1"
$manifestProjectRoots = @(
    "C:\Dev\Anchor",
    "C:\Dev\Android-kotlin-starter",
    "C:\Dev\Corners_Apart_Android",
    "C:\Dev\dBcheck",
    "C:\Dev\DropHold",
    "C:\Dev\Duplicates-Android",
    "C:\Dev\KnitTools",
    "C:\Dev\Numeris_Android",
    "C:\Dev\fonecheck",
    "C:\Dev\runcheck"
)
$wrapperProjectRoots = @(
    "C:\Dev\Corners_Apart_Android",
    "C:\Dev\dBcheck",
    "C:\Dev\KnitTools",
    "C:\Dev\runcheck"
)
$codeQlWrapperProjectRoots = @(
    "C:\Dev\Anchor",
    "C:\Dev\Android-kotlin-starter",
    "C:\Dev\Corners_Apart_Android",
    "C:\Dev\dBcheck",
    "C:\Dev\DropHold",
    "C:\Dev\KnitTools",
    "C:\Dev\Numeris_Android",
    "C:\Dev\fonecheck",
    "C:\Dev\runcheck"
)
$osvWrapperProjectRoots = @(
    "C:\Dev\Anchor",
    "C:\Dev\Android-kotlin-starter",
    "C:\Dev\Corners_Apart_Android",
    "C:\Dev\dBcheck",
    "C:\Dev\DropHold",
    "C:\Dev\Duplicates-Android",
    "C:\Dev\KnitTools",
    "C:\Dev\Numeris_Android",
    "C:\Dev\fonecheck",
    "C:\Dev\runcheck"
)
$wrapperNames = @(
    "lc",
    "sc",
    "ac",
    "dc",
    "ss",
    "ds",
    "ms",
    "os",
    "ql",
    "db",
    "pc",
    "cs",
    "cr",
    "ga"
)
$removedWrapperNames = @(
    "lint-check",
    "security-check"
)

function Assert-True {
    param(
        [Parameter(Mandatory)][bool]$Condition,
        [Parameter(Mandatory)][string]$Message
    )

    if (-not $Condition) {
        throw $Message
    }
}

function Assert-Equal {
    param(
        [Parameter(Mandatory)]$Expected,
        [Parameter(Mandatory)]$Actual,
        [Parameter(Mandatory)][string]$Message
    )

    if ($Expected -ne $Actual) {
        throw "$Message Expected: '$Expected'. Actual: '$Actual'."
    }
}

function Get-CleanStaticAnalysisFixtureLines {
    param([Parameter(Mandatory)][string]$ModulePath)

    return @(
        '@echo off',
        "mkdir `"%~dp0$ModulePath\build\reports\ktlint\ktlintMainSourceSetCheck`" 2>nul",
        "type nul >`"%~dp0$ModulePath\build\reports\ktlint\ktlintMainSourceSetCheck\ktlintMainSourceSetCheck.txt`"",
        "mkdir `"%~dp0$ModulePath\build\reports\detekt`" 2>nul",
        "echo ^<?xml version=`"1.0`" encoding=`"UTF-8`"?^>^<checkstyle version=`"4.3`"^>^</checkstyle^>>`"%~dp0$ModulePath\build\reports\detekt\detekt.xml`""
    )
}

Assert-True (Test-Path -LiteralPath $modulePath) "Keskitetty AndroidProjectChecks.psm1 puuttuu."

Import-Module $modulePath -Force
Assert-True ([bool](Get-Command Invoke-AndroidProjectCheck -ErrorAction SilentlyContinue)) "Invoke-AndroidProjectCheck ei ole exportattu."

$moduleSource = Get-Content -Raw -LiteralPath $modulePath
$initializeEnvironmentStart = $moduleSource.IndexOf("function Initialize-AndroidCheckEnvironment")
$resolveRootStart = $moduleSource.IndexOf("function Resolve-AndroidProjectRoot")
Assert-True ($initializeEnvironmentStart -ge 0 -and $resolveRootStart -gt $initializeEnvironmentStart) "Initialize-AndroidCheckEnvironment-lohkoa ei loytynyt."
$initializeEnvironmentSource = $moduleSource.Substring($initializeEnvironmentStart, $resolveRootStart - $initializeEnvironmentStart)
Assert-True ($initializeEnvironmentSource -notmatch "NVD_API_KEY") "Yleinen init ei saa nostaa NVD_API_KEY-salaisuutta kaikkiin Gradle-komentoihin."

$owaspStart = $moduleSource.IndexOf("function Invoke-OwaspDependencyCheck")
$dependencyCommandStart = $moduleSource.IndexOf("function Invoke-DependencyCheckCommand")
Assert-True ($owaspStart -ge 0 -and $dependencyCommandStart -gt $owaspStart) "Invoke-OwaspDependencyCheck-lohkoa ei loytynyt."
$owaspSource = $moduleSource.Substring($owaspStart, $dependencyCommandStart - $owaspStart)
Assert-True ($owaspSource -match "NVD_API_KEY") "NVD_API_KEY pitää rajata OWASP dependency-check -ajon ympäristöön."
Assert-True ($owaspSource -match '\$envMap\["NVD_API_KEY"\]\s*=\s*\$null') "Avaimeton OWASP-ajo ei saa välittää tyhjää NVD_API_KEY-arvoa."

$tempRootBase = [System.IO.Path]::GetTempPath()
$maskedNvdRoot = Join-Path $tempRootBase "android-check-mask-nvd-$([guid]::NewGuid().ToString('N'))"
$previousNvdApiKey = [Environment]::GetEnvironmentVariable("NVD_API_KEY", "Process")
try {
    New-Item -ItemType Directory -Force -Path (Join-Path $maskedNvdRoot "app") | Out-Null
    Set-Content -LiteralPath (Join-Path $maskedNvdRoot "settings.gradle.kts") -Encoding utf8 -Value 'pluginManagement { repositories { google(); mavenCentral(); gradlePluginPortal() } }'
    Set-Content -LiteralPath (Join-Path $maskedNvdRoot "app\build.gradle.kts") -Encoding utf8 -Value ''
    Set-Content -LiteralPath (Join-Path $maskedNvdRoot "gradlew.bat") -Encoding ascii -Value ((Get-CleanStaticAnalysisFixtureLines -ModulePath "app") + @(
        '@echo off',
        'echo task=%*',
        'echo NVD_API_KEY=%NVD_API_KEY%',
        'echo NVD_API_KEY=%NVD_API_KEY%>>"%~dp0nvd-env.txt"',
        'exit /b 0'
    ))

    [Environment]::SetEnvironmentVariable("NVD_API_KEY", "android-check-secret-test", "Process")
    Invoke-AndroidProjectCheck -Command "lint-check" -Root $maskedNvdRoot | Out-Null
    $maskedNvdEnvironmentText = Get-Content -Raw -LiteralPath (Join-Path $maskedNvdRoot "nvd-env.txt")
    Assert-True ($maskedNvdEnvironmentText.Contains("NVD_API_KEY=")) "Fake Gradle ei kirjoittanut odotettua NVD_API_KEY-rivia."
    Assert-True (-not $maskedNvdEnvironmentText.Contains("android-check-secret-test")) "lint-check ei saa valittaa NVD_API_KEY-salaisuutta Gradle-prosessille."
}
finally {
    [Environment]::SetEnvironmentVariable("NVD_API_KEY", $previousNvdApiKey, "Process")
    if (Test-Path -LiteralPath $maskedNvdRoot) {
        $resolvedTempRootBase = (Resolve-Path -LiteralPath $tempRootBase).Path
        $resolvedMaskedNvdRoot = (Resolve-Path -LiteralPath $maskedNvdRoot).Path
        Assert-True ($resolvedMaskedNvdRoot.StartsWith($resolvedTempRootBase, [System.StringComparison]::OrdinalIgnoreCase)) "Valiaikainen testihakemisto ei ole temp-hakemiston alla."
        Remove-Item -LiteralPath $resolvedMaskedNvdRoot -Recurse -Force
    }
}

$tempRootBase = [System.IO.Path]::GetTempPath()
$existingDependencyCheckDbRoot = Join-Path $tempRootBase "android-check-existing-odc-db-$([guid]::NewGuid().ToString('N'))"
$previousDependencyCheckAutoUpdate = [Environment]::GetEnvironmentVariable("DEPENDENCY_CHECK_AUTO_UPDATE", "Process")
$previousDependencyCheckDataDirectory = [Environment]::GetEnvironmentVariable("DEPENDENCY_CHECK_DATA_DIRECTORY", "Process")
try {
    New-Item -ItemType Directory -Force -Path (Join-Path $existingDependencyCheckDbRoot "app") | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $existingDependencyCheckDbRoot "gradle") | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $existingDependencyCheckDbRoot ".gradle\dependency-check-data") | Out-Null
    Set-Content -LiteralPath (Join-Path $existingDependencyCheckDbRoot "settings.gradle.kts") -Encoding utf8 -Value 'pluginManagement { repositories { google(); mavenCentral(); gradlePluginPortal() } }'
    Set-Content -LiteralPath (Join-Path $existingDependencyCheckDbRoot "app\build.gradle.kts") -Encoding utf8 -Value ''
    Set-Content -LiteralPath (Join-Path $existingDependencyCheckDbRoot "gradle\libs.versions.toml") -Encoding utf8 -Value @(
        '[versions]',
        'owaspDependencyCheck = "12.2.2"'
    )
    Set-Content -LiteralPath (Join-Path $existingDependencyCheckDbRoot "gradle\verification-metadata.xml") -Encoding utf8 -Value '<verification-metadata />'
    Set-Content -LiteralPath (Join-Path $existingDependencyCheckDbRoot "gradle\osv-scanner.toml") -Encoding utf8 -Value @(
        '[[PackageOverrides]]',
        'ecosystem = "Maven"',
        'ignore = true'
    )
    Set-Content -LiteralPath (Join-Path $existingDependencyCheckDbRoot ".gradle\dependency-check-data\odc.mv.db") -Encoding utf8 -Value 'fake db'
    Set-Content -LiteralPath (Join-Path $existingDependencyCheckDbRoot "gradlew.bat") -Encoding ascii -Value @(
        '@echo off',
        'echo autoUpdate=%DEPENDENCY_CHECK_AUTO_UPDATE%>>"%~dp0dependency-check-env.txt"',
        'echo dataDirectory=%DEPENDENCY_CHECK_DATA_DIRECTORY%>>"%~dp0dependency-check-env.txt"',
        'if not "%DEPENDENCY_CHECK_TASK%"=="" echo taskOverride=%DEPENDENCY_CHECK_TASK%>>"%~dp0dependency-check-env.txt"',
        'echo %* | findstr /c:"dependencyCheckAnalyze" >nul',
        'if %errorlevel%==0 (',
        '  mkdir "%~dp0reports" 2>nul',
        '  echo {"dependencies":[{"fileName":"clean.jar","packages":[],"vulnerabilities":[]}]}>"%~dp0reports\dependency-check-report.json"',
        ')',
        'exit /b 0'
    )

    [Environment]::SetEnvironmentVariable("DEPENDENCY_CHECK_AUTO_UPDATE", $null, "Process")
    [Environment]::SetEnvironmentVariable("DEPENDENCY_CHECK_DATA_DIRECTORY", $null, "Process")
    Invoke-AndroidProjectCheck -Command "dependency-check" -Root $existingDependencyCheckDbRoot 6>&1 | Out-Null
    $dependencyCheckEnvironmentText = Get-Content -Raw -LiteralPath (Join-Path $existingDependencyCheckDbRoot "dependency-check-env.txt")
    $dependencyCheckSummaryText = Get-Content -Raw -LiteralPath (Join-Path $existingDependencyCheckDbRoot "reports\security-deps.txt")
    $expectedSharedDataDirectory = Join-Path (
        [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
    ) "AndroidCheck\dependency-check-data\12.2.2"
    Assert-True (-not $dependencyCheckEnvironmentText.Contains("autoUpdate=false")) "OWASP Dependency-Check ei saa pakottaa autoUpdate=false vain siksi, etta paikallinen tietokanta on olemassa."
    Assert-True ($dependencyCheckEnvironmentText.Contains("dataDirectory=$expectedSharedDataDirectory")) "OWASP Dependency-Checkin pitää käyttää versiokohtaista yhteistä paikallista tietokantaa."
    Assert-True ($dependencyCheckSummaryText.Contains("Ei loydoksia.")) "OWASP-wrapperin pitaa parsia nykyajon projektin reports-hakemistoon tuottama JSON staging-ajoon."
    Assert-True ($dependencyCheckSummaryText.Contains("OWASP-taskit: :app:dependencyCheckAnalyze")) "OWASP-raportista puuttuu toteutunut Gradle-taskirajaus."
    Assert-True ($dependencyCheckSummaryText.Contains("Gradle-konfiguraatiot: debugRuntimeClasspath, releaseRuntimeClasspath")) "OWASP-raportista puuttuu toteutunut Gradle-konfiguraatiorajaus."
    $dependencyCheckLatest = Get-Content -Raw -LiteralPath (Join-Path $existingDependencyCheckDbRoot "reports\latest.json") | ConvertFrom-Json
    $dependencyCheckManifest = Get-Content -Raw -LiteralPath (Join-Path $existingDependencyCheckDbRoot "reports\$($dependencyCheckLatest.relativeRunPath)\manifest.json") | ConvertFrom-Json
    $owaspManifestResult = @($dependencyCheckManifest.results | Where-Object { $_.name -eq "owasp dependency-check" }) | Select-Object -First 1
    Assert-True ($null -ne $owaspManifestResult) "OWASP-tulos puuttuu dependency-check-ajon manifestista."
    Assert-True (@($owaspManifestResult.scope) -contains "Gradle task: :app:dependencyCheckAnalyze") "OWASP-manifestin taskikattavuus puuttuu."
    Assert-True (@($owaspManifestResult.scope) -contains "Gradle configuration: debugRuntimeClasspath") "OWASP-manifestin konfiguraatiokattavuus puuttuu."

    Set-Content -LiteralPath (Join-Path $existingDependencyCheckDbRoot "gradlew.bat") -Encoding ascii -Value @(
        '@echo off',
        'echo %* | findstr /c:"dependencyCheckAnalyze" >nul',
        'if %errorlevel%==0 (',
        '  mkdir "%~dp0reports" 2>nul',
        '  echo {"dependencies":[{"fileName":"vulnerable.jar","packages":[{"id":"pkg:maven/example/vulnerable@1.0"}],"vulnerabilities":[{"name":"CVE-2099-0001"}]}]}>"%~dp0reports\dependency-check-report.json"',
        '  exit /b 1',
        ')',
        'exit /b 0'
    )
    Invoke-AndroidProjectCheck -Command "dependency-check" -Root $existingDependencyCheckDbRoot 6>&1 | Out-Null
    $findingDependencyCheckLatest = Get-Content -Raw -LiteralPath (Join-Path $existingDependencyCheckDbRoot "reports\latest.json") | ConvertFrom-Json
    $findingDependencyCheckManifest = Get-Content -Raw -LiteralPath (Join-Path $existingDependencyCheckDbRoot "reports\$($findingDependencyCheckLatest.relativeRunPath)\manifest.json") | ConvertFrom-Json
    $findingOwaspResult = @($findingDependencyCheckManifest.results | Where-Object { $_.name -eq "owasp dependency-check" }) | Select-Object -First 1
    Assert-Equal "FINDINGS" $findingOwaspResult.state "Kelvollista OWASP-loydosraporttia ei saa luokitella tekniseksi virheeksi."
    Assert-Equal 1 $findingOwaspResult.findingCount "OWASP-manifestin pitaa kirjata loydospakettien maara."

    Set-Content -LiteralPath (Join-Path $existingDependencyCheckDbRoot "gradlew.bat") -Encoding ascii -Value @(
        '@echo off',
        'echo %* | findstr /c:"dependencyCheckAnalyze" >nul',
        'if %errorlevel%==0 (',
        '  mkdir "%~dp0reports" 2>nul',
        '  echo {"dependencies":[]}>"%~dp0reports\dependency-check-report.json"',
        ')',
        'exit /b 0'
    )
    Invoke-AndroidProjectCheck -Command "dependency-check" -Root $existingDependencyCheckDbRoot 6>&1 | Out-Null
    $emptyDependencyCheckSummaryText = Get-Content -Raw -LiteralPath (Join-Path $existingDependencyCheckDbRoot "reports\security-deps.txt")
    Assert-Equal 2 $global:AndroidProjectCheckLastExitCode "Tyhjä OWASP-riippuvuusjoukko pitää palauttaa teknisenä virheenä."
    Assert-True ($emptyDependencyCheckSummaryText.Contains("OWASP_REPORT_EMPTY")) "Tyhjä OWASP-raportti ei saa päätyä CLEAN-tilaan."
}
finally {
    [Environment]::SetEnvironmentVariable("DEPENDENCY_CHECK_AUTO_UPDATE", $previousDependencyCheckAutoUpdate, "Process")
    [Environment]::SetEnvironmentVariable("DEPENDENCY_CHECK_DATA_DIRECTORY", $previousDependencyCheckDataDirectory, "Process")
    if (Test-Path -LiteralPath $existingDependencyCheckDbRoot) {
        $resolvedTempRootBase = (Resolve-Path -LiteralPath $tempRootBase).Path
        $resolvedExistingDependencyCheckDbRoot = (Resolve-Path -LiteralPath $existingDependencyCheckDbRoot).Path
        Assert-True ($resolvedExistingDependencyCheckDbRoot.StartsWith($resolvedTempRootBase, [System.StringComparison]::OrdinalIgnoreCase)) "Valiaikainen testihakemisto ei ole temp-hakemiston alla."
        Remove-Item -LiteralPath $resolvedExistingDependencyCheckDbRoot -Recurse -Force
    }
}

$tempRootBase = [System.IO.Path]::GetTempPath()
$staleDependencyCheckReportRoot = Join-Path $tempRootBase "android-check-stale-odc-report-$([guid]::NewGuid().ToString('N'))"
try {
    New-Item -ItemType Directory -Force -Path (Join-Path $staleDependencyCheckReportRoot "app") | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $staleDependencyCheckReportRoot "gradle") | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $staleDependencyCheckReportRoot "reports") | Out-Null
    Set-Content -LiteralPath (Join-Path $staleDependencyCheckReportRoot "settings.gradle.kts") -Encoding utf8 -Value 'pluginManagement { repositories { google(); mavenCentral(); gradlePluginPortal() } }'
    Set-Content -LiteralPath (Join-Path $staleDependencyCheckReportRoot "app\build.gradle.kts") -Encoding utf8 -Value ''
    Set-Content -LiteralPath (Join-Path $staleDependencyCheckReportRoot "gradle\verification-metadata.xml") -Encoding utf8 -Value '<verification-metadata />'
    Set-Content -LiteralPath (Join-Path $staleDependencyCheckReportRoot "gradle\osv-scanner.toml") -Encoding utf8 -Value @(
        '[[PackageOverrides]]',
        'ecosystem = "Maven"',
        'ignore = true'
    )
    Set-Content -LiteralPath (Join-Path $staleDependencyCheckReportRoot "reports\dependency-check-report.json") -Encoding utf8 -Value '{"dependencies":[{"fileName":"stale.jar","packages":[{"id":"pkg:maven/stale@1.0"}],"vulnerabilities":[{"name":"STALE-CVE"}]}]}'
    Set-Content -LiteralPath (Join-Path $staleDependencyCheckReportRoot "gradlew.bat") -Encoding ascii -Value @(
        '@echo off',
        'echo %* | findstr /c:"dependencyCheckAnalyze" >nul',
        'if %errorlevel%==0 exit /b 1',
        'exit /b 0'
    )

    Invoke-AndroidProjectCheck -Command "dependency-check" -Root $staleDependencyCheckReportRoot 6>&1 | Out-Null
    $dependencyCheckReport = Get-Content -Raw -LiteralPath (Join-Path $staleDependencyCheckReportRoot "reports\security-deps.txt")
    Assert-True (-not $dependencyCheckReport.Contains("STALE-CVE")) "Epaonnistunut OWASP-ajo ei saa parsia vanhaa dependency-check-report.json-tiedostoa."
    Assert-Equal 2 $global:AndroidProjectCheckLastExitCode "Epaonnistunut OWASP-ajo pitaa palauttaa teknisena virheena."
}
finally {
    if (Test-Path -LiteralPath $staleDependencyCheckReportRoot) {
        $resolvedTempRootBase = (Resolve-Path -LiteralPath $tempRootBase).Path
        $resolvedStaleDependencyCheckReportRoot = (Resolve-Path -LiteralPath $staleDependencyCheckReportRoot).Path
        Assert-True ($resolvedStaleDependencyCheckReportRoot.StartsWith($resolvedTempRootBase, [System.StringComparison]::OrdinalIgnoreCase)) "Valiaikainen testihakemisto ei ole temp-hakemiston alla."
        Remove-Item -LiteralPath $resolvedStaleDependencyCheckReportRoot -Recurse -Force
    }
}

$tempRootBase = [System.IO.Path]::GetTempPath()
$highRiskLintRoot = Join-Path $tempRootBase "android-check-high-risk-lint-$([guid]::NewGuid().ToString('N'))"
try {
    New-Item -ItemType Directory -Force -Path (Join-Path $highRiskLintRoot "app") | Out-Null
    Set-Content -LiteralPath (Join-Path $highRiskLintRoot "settings.gradle.kts") -Encoding utf8 -Value 'pluginManagement { repositories { google(); mavenCentral(); gradlePluginPortal() } }'
    Set-Content -LiteralPath (Join-Path $highRiskLintRoot "app\build.gradle.kts") -Encoding utf8 -Value ''
    Set-Content -LiteralPath (Join-Path $highRiskLintRoot "gradlew.bat") -Encoding ascii -Value ((Get-CleanStaticAnalysisFixtureLines -ModulePath "app") + @(
        '@echo off',
        'mkdir "%~dp0app\build\reports" 2>nul',
        'echo ^<?xml version="1.0"?^>^<issues format="6"^>^<issue id="DataExtractionRules" severity="Warning" message="Backup rules are missing"^>^<location file="C:\fake\app\src\main\AndroidManifest.xml" line="1" /^>^</issue^>^</issues^>>"%~dp0app\build\reports\lint-results-debug.xml"',
        'echo C:\fake\app\src\main\AndroidManifest.xml: Warning: Backup rules are missing [DataExtractionRules]>"%~dp0app\build\reports\lint-results-debug.txt"',
        'echo 0 errors, 1 warnings>>"%~dp0app\build\reports\lint-results-debug.txt"',
        'echo task=%*',
        'exit /b 0'
    ))

    Invoke-AndroidProjectCheck -Command "lint-check" -Root $highRiskLintRoot 6>&1 | Out-Null
    $highRiskLintReportPath = Join-Path $highRiskLintRoot "reports\lint.txt"
    Assert-True (Test-Path -LiteralPath $highRiskLintReportPath) "lint-check ei kirjoita Android lint -raporttia."
    $highRiskLintReport = Get-Content -Raw -LiteralPath $highRiskLintReportPath
    Assert-True ($highRiskLintReport -match "Android lint authoritative XML") "lint-check ei liita Android Lint XML -provenienssia wrapper-raporttiin."
    Assert-True ($highRiskLintReport -match "DataExtractionRules") "lint-check ei nayta korkean riskin lint-ID:ta raportissa."
    Assert-Equal 1 $global:AndroidProjectCheckLastExitCode "lint-check ei palauta virhetta korkean riskin lint-loydoksesta."
    $highRiskLatest = Get-Content -Raw -LiteralPath (Join-Path $highRiskLintRoot "reports\latest.json") | ConvertFrom-Json
    $highRiskManifest = Get-Content -Raw -LiteralPath (Join-Path $highRiskLintRoot "reports\$($highRiskLatest.relativeRunPath)\manifest.json") | ConvertFrom-Json
    foreach ($result in @($highRiskManifest.results)) {
        Assert-True (-not [string]::IsNullOrWhiteSpace([string]$result.tool)) "Run manifestin tool-provenienssi puuttuu tulokselta '$($result.name)'."
        Assert-True (-not [string]::IsNullOrWhiteSpace([string]$result.toolVersion)) "Run manifestin toolVersion-provenienssi puuttuu tulokselta '$($result.name)'."
        Assert-True (-not [string]::IsNullOrWhiteSpace([string]$result.command)) "Run manifestin command-provenienssi puuttuu tulokselta '$($result.name)'."
        Assert-True (@($result.scope).Count -gt 0) "Run manifestin scope-provenienssi puuttuu tulokselta '$($result.name)'."
    }
}
finally {
    if (Test-Path -LiteralPath $highRiskLintRoot) {
        $resolvedTempRootBase = (Resolve-Path -LiteralPath $tempRootBase).Path
        $resolvedHighRiskLintRoot = (Resolve-Path -LiteralPath $highRiskLintRoot).Path
        Assert-True ($resolvedHighRiskLintRoot.StartsWith($resolvedTempRootBase, [System.StringComparison]::OrdinalIgnoreCase)) "Valiaikainen testihakemisto ei ole temp-hakemiston alla."
        Remove-Item -LiteralPath $resolvedHighRiskLintRoot -Recurse -Force
    }
}

$tempRootBase = [System.IO.Path]::GetTempPath()
$googleSecurityLintRoot = Join-Path $tempRootBase "android-check-google-security-lint-$([guid]::NewGuid().ToString('N'))"
try {
    New-Item -ItemType Directory -Force -Path (Join-Path $googleSecurityLintRoot "app") | Out-Null
    Set-Content -LiteralPath (Join-Path $googleSecurityLintRoot "settings.gradle.kts") -Encoding utf8 -Value 'pluginManagement { repositories { google(); mavenCentral(); gradlePluginPortal() } }'
    Set-Content -LiteralPath (Join-Path $googleSecurityLintRoot "app\build.gradle.kts") -Encoding utf8 -Value 'dependencies { lintChecks("com.android.security.lint:lint:1.0.4") }'
    Set-Content -LiteralPath (Join-Path $googleSecurityLintRoot "gradlew.bat") -Encoding ascii -Value @(
        '@echo off',
        'mkdir "%~dp0app\build\reports" 2>nul',
        'echo ^<?xml version="1.0"?^>^<issues format="6"^>^<issue id="InsecureLegacyExternalStorage" severity="Warning" message="Legacy external storage is enabled"^>^<location file="C:\fake\app\src\main\AndroidManifest.xml" line="12" /^>^</issue^>^</issues^>>"%~dp0app\build\reports\lint-results-debug.xml"',
        'echo C:\fake\app\src\main\AndroidManifest.xml:12: Warning: Legacy external storage is enabled [InsecureLegacyExternalStorage]>"%~dp0app\build\reports\lint-results-debug.txt"',
        'echo 0 errors, 1 warnings>>"%~dp0app\build\reports\lint-results-debug.txt"',
        'echo task=%*',
        'exit /b 0'
    )

    Invoke-AndroidProjectCheck -Command "google-android-security" -Root $googleSecurityLintRoot 6>&1 | Out-Null
    $googleSecurityLintReportPath = Join-Path $googleSecurityLintRoot "reports\google-android-security.txt"
    Assert-True (Test-Path -LiteralPath $googleSecurityLintReportPath) "google-android-security ei kirjoita raporttia."
    $googleSecurityLintReport = Get-Content -Raw -LiteralPath $googleSecurityLintReportPath
    Assert-True ($googleSecurityLintReport -match "InsecureLegacyExternalStorage") "google-android-security ei nayta Google security lint -ID:ta raportissa."
    Assert-Equal 1 $global:AndroidProjectCheckLastExitCode "google-android-security ei palauta virhetta Google security lint -loydoksesta."
}
finally {
    if (Test-Path -LiteralPath $googleSecurityLintRoot) {
        $resolvedTempRootBase = (Resolve-Path -LiteralPath $tempRootBase).Path
        $resolvedGoogleSecurityLintRoot = (Resolve-Path -LiteralPath $googleSecurityLintRoot).Path
        Assert-True ($resolvedGoogleSecurityLintRoot.StartsWith($resolvedTempRootBase, [System.StringComparison]::OrdinalIgnoreCase)) "Valiaikainen testihakemisto ei ole temp-hakemiston alla."
        Remove-Item -LiteralPath $resolvedGoogleSecurityLintRoot -Recurse -Force
    }
}

foreach ($root in $manifestProjectRoots) {
    $nestedRoot = Join-Path $root "app\src"
    $resolved = Invoke-AndroidProjectCheck -Command "lint-check" -Root $nestedRoot -ResolveOnly
    Assert-Equal $root $resolved "$root ei resolvoidu oikein sisaisesta hakemistosta."

    $plan = Invoke-AndroidProjectCheck -Command "security-check" -Root $root -PlanOnly -Full 6>&1 | Out-String
    Assert-True ($plan -match "dependency-check") "$root security-check -Full ei sisalla dependency-checkia."
    Assert-True ($plan -match "secret-scan") "$root security-check -Full ei sisalla secret-scania."
    Assert-True ($plan -match "android-check") "$root security-check -Full ei sisalla android-checkia."
    Assert-True ($plan -match "DeepSec/external AI is never included") "$root security-check -Full ei kerro DeepSec/AI-rajauksesta."

    $dependencyPlan = Invoke-AndroidProjectCheck -Command "dependency-check" -Root $root -PlanOnly 6>&1 | Out-String
    Assert-True ($dependencyPlan -match "every declared required module/variant") "$root dependency-check ei kerro required-moduuli/variantti-rajausta."
    Assert-True ($dependencyPlan -match "OWASP aggregate tasks") "$root dependency-check ei kerro OWASP aggregate -tehtäviä."

    $codeqlPlan = Invoke-AndroidProjectCheck -Command "codeql-check" -Root $root -PlanOnly 6>&1 | Out-String
    Assert-True ($codeqlPlan -match "current Java/Kotlin and Gradle working-tree inputs") "$root codeql-check ei kerro paikallisen tyopuun kattavuudesta."
    Assert-True ($codeqlPlan -match "automatically runs the pinned CodeQL CLI") "$root codeql-check ei lupaa automaattista paikallisanalyysia."
    Assert-True ($codeqlPlan -match "ANDROID_CHECK_CODEQL_LICENSED_USE=1") "$root codeql-check ei kerro paikallisen CodeQL CLI:n kayttooikeusrajasta."

    $stabilityPlan = Invoke-AndroidProjectCheck -Command "compose-stability" -Root $root -PlanOnly 6>&1 | Out-String
    Assert-True ($stabilityPlan -match "test sources are not included implicitly") "$root compose-stability ei kerro test source -rajauksesta."
    Assert-True ($stabilityPlan -match "stabilityDump is never run implicitly") "$root compose-stability ei kerro baseline-kirjoitusrajauksesta."
}

foreach ($root in $codeQlWrapperProjectRoots) {
    $wrapperPath = Join-Path $root "tools\ql.ps1"
    Assert-True (Test-Path -LiteralPath $wrapperPath -PathType Leaf) "$wrapperPath puuttuu."
    $wrapperSource = Get-Content -Raw -LiteralPath $wrapperPath
    Assert-True ($wrapperSource -match 'codeql-check') "$wrapperPath ei delegoi codeql-check-komentoon."
    Assert-True ($wrapperSource -match 'InvokeProjectCheck|Invoke-RuncheckProjectCheck') "$wrapperPath ei delegoi yhteiseen Android-checkiin."
}

foreach ($root in $osvWrapperProjectRoots) {
    $wrapperPath = Join-Path $root "tools\os.ps1"
    Assert-True (Test-Path -LiteralPath $wrapperPath -PathType Leaf) "$wrapperPath puuttuu."
    $wrapperSource = Get-Content -Raw -LiteralPath $wrapperPath
    Assert-True ($wrapperSource -match 'ProjectCheckCommand\s*=\s*["'']osv-scan["'']') "$wrapperPath ei delegoi osv-scan-komentoon."
    Assert-True ($wrapperSource -match '\$PSScriptRoot') "$wrapperPath ei johda projektijuurta omasta sijainnistaan."
    Assert-True ($wrapperSource -match '\-Root\s+\$ProjectRoot') "$wrapperPath ei välitä omaa projektijuurtaan yhteiselle tarkistukselle."
}

foreach ($root in $wrapperProjectRoots) {
    foreach ($wrapperName in $wrapperNames) {
        $wrapperPath = Join-Path $root "tools\$wrapperName.ps1"
        Assert-True (Test-Path -LiteralPath $wrapperPath) "$wrapperPath puuttuu."
    }

    foreach ($wrapperName in $removedWrapperNames) {
        $wrapperPath = Join-Path $root "tools\$wrapperName.ps1"
        Assert-True (-not (Test-Path -LiteralPath $wrapperPath)) "$wrapperPath ei saa olla kaytossa; kayta kaksikirjaimista wrapperia."
    }
}

Assert-True ($moduleSource -match "Resolve-OsvScannerExecutable") "OSV-resoluutio ei käytä lukittua työkalua."
Assert-True ($moduleSource -match "Resolve-LockedToolExecutable") "Tarkistustyökalujen yhteinen versiolukitus puuttuu."
Assert-True ($moduleSource -match "config\\tools\.lock\.json") "Tarkistustyökalujen lukitustiedostoa ei lueta."
Assert-True ($moduleSource -match "Test-OsvFilteredPackageLine") "OSV:n filtered package -rivit eivat suodatu terminaalista."
Assert-True ($moduleSource -match "Invoke-OsvNativeReport") "OSV-ajo ei kaappaa stdout/stderr-virtoja puhtaana tekstina."
Assert-True ($moduleSource -match "OSV-yhteenveto") "OSV-ajo ei kirjoita JSON-pohjaista yhteenvetoa."
Assert-True ($moduleSource -match "Test-OsvConfigHasBroadPackageIgnore") "OSV-konfigin liian laajaa package-ignorea ei tunnisteta."
Assert-True ($moduleSource.Contains('"--experimental-exclude", ".worktrees"')) "OSV-ajo ei rajaa projektin paikallisia worktree-hakemistoja."
Assert-True ($moduleSource.Contains('"--experimental-exclude", "caches"')) "OSV-ajo ei rajaa projektin paikallista caches-hakemistoa."
Assert-True ($moduleSource -match "Resolve-GitleaksExecutable") "Gitleaks-resoluutio ei tue projektikohtaista tyokalua."
Assert-True ($moduleSource -match "Resolve-TruffleHogExecutable") "TruffleHog-resoluutio ei tue projektikohtaista tyokalua."
Assert-True ($moduleSource -match "Resolve-PmdExecutable") "PMD-resoluutio ei tue projektikohtaista tyokalua."
Assert-True (-not $moduleSource.Contains("releases/latest")) "Tavallinen tarkistusajo ei saa hakea muuttuvaa latest-releasea."
Assert-True (-not $moduleSource.Contains("Invoke-WebRequest")) "Tavallinen tarkistusajo ei saa asentaa työkaluja verkosta."
Assert-True ($moduleSource -match "Get-SecretScanExcludePatterns") "Secret scanin rajattua ajonaikaisten polkujen suojausta ei ole."
Assert-True (-not $moduleSource.Contains('(^|[\\/])caches([\\/]|$)')) "Perusteellinen secret scan ei saa ohittaa yleistä caches-hakemistoa."
Assert-True (-not $moduleSource.Contains('(^|[\\/])jdks([\\/]|$)')) "Perusteellinen secret scan ei saa ohittaa yleistä jdks-hakemistoa."
Assert-True ($moduleSource.Contains('(^|[\\/])reports([\\/]|$)')) "Secret scanin pitää rajata aiemmat tarkistusraportit pois."
Assert-True ($moduleSource.Contains('(^|[\\/])node_modules([\\/]|$)')) "Secret scanin pitää rajata kolmannen osapuolen node_modules-puut."
Assert-True (-not $moduleSource.Contains('(^|[\\/])debug\.credentials\.properties$')) "Secret scan ei saa ohittaa koko debug.credentials.properties-tiedostoa."
Assert-True (-not $moduleSource.Contains('(^|[\\/])app[\\/]google-services\.json$')) "Secret scan ei saa ohittaa koko google-services.json-tiedostoa."

$fixtureSecret = "fixture-secret-" + [guid]::NewGuid().ToString("N")
$truffleTestRoot = "C:\Dev\dBcheck"
$truffleFixture = [ordered]@{
    DetectorName = "FixtureDetector"
    DetectorType = 999
    SourceType = 15
    Verified = $false
    Raw = $fixtureSecret
    RawV2 = $fixtureSecret
    Redacted = "fixture"
    ExtraData = @{ token = $fixtureSecret }
    SourceMetadata = @{
        Data = @{
            Filesystem = @{
                file = Join-Path $truffleTestRoot "app\src\main\Fixture.kt"
                line = 42
            }
        }
    }
} | ConvertTo-Json -Compress -Depth 8
$androidModule = Get-Module AndroidProjectChecks
$safeTruffleResults = @(& $androidModule {
    param($JsonLines, $Root)
    ConvertTo-SafeTruffleHogResults -JsonLines $JsonLines -Root $Root
} $truffleFixture $truffleTestRoot)
$safeTruffleJson = $safeTruffleResults | ConvertTo-Json -Depth 8
Assert-Equal 1 $safeTruffleResults.Count "TruffleHog-fixturen turvallinen löydös puuttuu."
Assert-True (-not $safeTruffleJson.Contains($fixtureSecret)) "TruffleHog-sanitaatio vuotaa raakasecretin."
Assert-True ($safeTruffleJson -notmatch '"Raw(V2)?"') "TruffleHog-sanitaatio säilyttää raakakentän."

$unknownTruffleSchemaRejected = $false
try {
    & $androidModule {
        param($JsonLines, $Root)
        ConvertTo-SafeTruffleHogResults -JsonLines $JsonLines -Root $Root
    } '{"unexpected":"schema"}' $truffleTestRoot | Out-Null
}
catch {
    $unknownTruffleSchemaRejected = $_.Exception.Message -match "TRUFFLEHOG_OUTPUT_INVALID"
}
Assert-True $unknownTruffleSchemaRejected "Tuntematon TruffleHog-JSONL-skeema ei saa muuttua tyhjäksi CLEAN-tulokseksi."

$truffleScanErrorRoot = Join-Path $tempRootBase "android-check-truffle-error-$([guid]::NewGuid().ToString('N'))"
try {
    $truffleScanErrorReports = Join-Path $truffleScanErrorRoot "reports"
    New-Item -ItemType Directory -Force -Path $truffleScanErrorReports | Out-Null
    $truffleScanErrorContext = [pscustomobject]@{
        Root = $truffleScanErrorRoot
        ReportsDir = $truffleScanErrorReports
        RunId = "fixture-run"
        Config = [pscustomobject]@{ Name = "fixture" }
    }

    $truffleScanErrorResult = & $androidModule {
        param($Context)

        function Resolve-TruffleHogExecutable {
            return "trufflehog-fixture.exe"
        }
        function Invoke-ManagedProcess {
            param($Executable, $Arguments, $WorkingDirectory, $Environment, $TimeoutSeconds, $StandardInput)

            $failClosed = $Arguments -contains "--fail-on-scan-errors"
            return [pscustomobject]@{
                ExitCode = if ($failClosed) { 2 } else { 0 }
                TimedOut = $false
                StandardOutput = ""
                StandardError = "fixture scan error"
            }
        }

        Invoke-TruffleHogScan -Context $Context
    } $truffleScanErrorContext
    Assert-Equal "ERROR" $truffleScanErrorResult.State "TruffleHogin sisäinen skannausvirhe ei saa muuttua CLEAN-tulokseksi."
}
finally {
    if (Test-Path -LiteralPath $truffleScanErrorRoot) {
        $resolvedTempRootBase = (Resolve-Path -LiteralPath $tempRootBase).Path
        $resolvedTruffleScanErrorRoot = (Resolve-Path -LiteralPath $truffleScanErrorRoot).Path
        Assert-True ($resolvedTruffleScanErrorRoot.StartsWith($resolvedTempRootBase, [System.StringComparison]::OrdinalIgnoreCase)) "Väliaikainen TruffleHog-testihakemisto ei ole temp-hakemiston alla."
        Remove-Item -LiteralPath $resolvedTruffleScanErrorRoot -Recurse -Force
    }
}

Assert-Equal $wrapperNames.Count (@($wrapperNames | Sort-Object -Unique).Count) "Komentolyhenteissa on duplikaatti."
$planTestRoot = "C:\Dev\dBcheck"
foreach ($commandName in @("pmd-check", "compose-stability", "compose-rules", "google-android-security")) {
    $plan = Invoke-AndroidProjectCheck -Command $commandName -Root $planTestRoot -PlanOnly 6>&1 | Out-String
    Assert-True (-not [string]::IsNullOrWhiteSpace($plan)) "$commandName ei tuota ajosuunnitelmaa."
}

$extraPlan = Invoke-AndroidProjectCheck -Command "pmd-check" -Root $planTestRoot -PlanOnly 6>&1 | Out-String
Assert-True ($extraPlan -match "PMD CPD") "pmd-check ei sisalla PMD CPD -ajoa."

$composeStabilityPlan = Invoke-AndroidProjectCheck -Command "compose-stability" -Root $planTestRoot -PlanOnly 6>&1 | Out-String
Assert-True ($composeStabilityPlan -match "stabilityCheck") "compose-stability ei sisalla stabilityCheck-ajoa."

$composeRulesPlan = Invoke-AndroidProjectCheck -Command "compose-rules" -Root $planTestRoot -PlanOnly 6>&1 | Out-String
Assert-True ($composeRulesPlan -match "ktlint|detekt") "compose-rules ei aja ktlint/detekt-polkuja."

$googleSecurityPlan = Invoke-AndroidProjectCheck -Command "google-android-security" -Root $planTestRoot -PlanOnly 6>&1 | Out-String
Assert-True ($googleSecurityPlan -match "Android Lint") "google-android-security ei aja Android Lintia."

$tempRootBase = [System.IO.Path]::GetTempPath()
$missingStabilityRoot = Join-Path $tempRootBase "android-check-missing-stability-$([guid]::NewGuid().ToString('N'))"
try {
    New-Item -ItemType Directory -Force -Path (Join-Path $missingStabilityRoot "app") | Out-Null
    Set-Content -LiteralPath (Join-Path $missingStabilityRoot "settings.gradle.kts") -Encoding utf8 -Value 'pluginManagement { repositories { google(); mavenCentral(); gradlePluginPortal() } }'
    Set-Content -LiteralPath (Join-Path $missingStabilityRoot "app\build.gradle.kts") -Encoding utf8 -Value ''
    Set-Content -LiteralPath (Join-Path $missingStabilityRoot "gradlew.bat") -Encoding utf8 -Value ''

    $composeStabilityMissingConfig = Invoke-AndroidProjectCheck -Command "compose-stability" -Root $missingStabilityRoot 6>&1 | Out-String
    Assert-True ($composeStabilityMissingConfig -match "Compose Stability Analyzer Gradle -pluginia ei ole konfiguroitu") "compose-stability ei raportoi puuttuvaa pluginia selkeasti."
}
finally {
    if (Test-Path -LiteralPath $missingStabilityRoot) {
        $resolvedTempRootBase = (Resolve-Path -LiteralPath $tempRootBase).Path
        $resolvedMissingStabilityRoot = (Resolve-Path -LiteralPath $missingStabilityRoot).Path
        Assert-True ($resolvedMissingStabilityRoot.StartsWith($resolvedTempRootBase, [System.StringComparison]::OrdinalIgnoreCase)) "Valiaikainen testihakemisto ei ole temp-hakemiston alla."
        Remove-Item -LiteralPath $resolvedMissingStabilityRoot -Recurse -Force
    }
}

$tempRootBase = [System.IO.Path]::GetTempPath()
$broadOsvRoot = Join-Path $tempRootBase "android-check-broad-osv-$([guid]::NewGuid().ToString('N'))"
try {
    New-Item -ItemType Directory -Force -Path (Join-Path $broadOsvRoot "gradle") | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $broadOsvRoot "app") | Out-Null
    Set-Content -LiteralPath (Join-Path $broadOsvRoot "settings.gradle.kts") -Encoding utf8 -Value 'pluginManagement { repositories { google(); mavenCentral(); gradlePluginPortal() } }'
    Set-Content -LiteralPath (Join-Path $broadOsvRoot "app\build.gradle.kts") -Encoding utf8 -Value ''
    Set-Content -LiteralPath (Join-Path $broadOsvRoot "gradlew.bat") -Encoding utf8 -Value ''
    Set-Content -LiteralPath (Join-Path $broadOsvRoot "gradle\osv-scanner.toml") -Encoding utf8 -Value @(
        '[[PackageOverrides]]',
        'ecosystem = "Maven"',
        'ignore = true'
    )

    Invoke-AndroidProjectCheck -Command "osv-scan" -Root $broadOsvRoot 6>&1 | Out-Null
    $broadOsvReportPath = Join-Path $broadOsvRoot "reports\osv.txt"
    Assert-True (Test-Path -LiteralPath $broadOsvReportPath) "osv-scan ei kirjoita raporttia liian laajasta Maven-ignoreesta."
    $broadOsvReport = Get-Content -Raw -LiteralPath $broadOsvReportPath
    Assert-True ($broadOsvReport -match "liian laajan") "osv-scan ei pysahdy liian laajaan Maven-ignoreen."
    Assert-Equal 2 $global:AndroidProjectCheckLastExitCode "osv-scan ei palauta teknista virhetta liian laajasta Maven-ignoresta."
}
finally {
    if (Test-Path -LiteralPath $broadOsvRoot) {
        $resolvedTempRootBase = (Resolve-Path -LiteralPath $tempRootBase).Path
        $resolvedBroadOsvRoot = (Resolve-Path -LiteralPath $broadOsvRoot).Path
        Assert-True ($resolvedBroadOsvRoot.StartsWith($resolvedTempRootBase, [System.StringComparison]::OrdinalIgnoreCase)) "Valiaikainen testihakemisto ei ole temp-hakemiston alla."
        Remove-Item -LiteralPath $resolvedBroadOsvRoot -Recurse -Force
    }
}

$ignoredVulnConfigPath = Join-Path $tempRootBase "android-check-osv-ignored-$([guid]::NewGuid().ToString('N')).toml"
try {
    Set-Content -LiteralPath $ignoredVulnConfigPath -Encoding utf8 -Value @(
        '[[IgnoredVulns]]',
        'id = "GHSA-example-expiring"',
        'reason = "Bounded regression fixture."'
    )
    $missingExpiryError = & $androidModule {
        param($Path)
        Get-OsvIgnoredVulnConfigError -Path $Path
    } $ignoredVulnConfigPath
    Assert-True ($missingExpiryError -match "ignoreUntil") "OSV IgnoredVulns -poikkeus ilman maarapaivaa ei pysay fail-closed."

    Set-Content -LiteralPath $ignoredVulnConfigPath -Encoding utf8 -Value @(
        '[[IgnoredVulns]]',
        'id = "GHSA-example-expiring"',
        'ignoreUntil = 2099-12-31',
        'reason = "Bounded regression fixture."'
    )
    $validIgnoredVulnError = & $androidModule {
        param($Path)
        Get-OsvIgnoredVulnConfigError -Path $Path
    } $ignoredVulnConfigPath
    Assert-True ([string]::IsNullOrWhiteSpace([string]$validIgnoredVulnError)) "Voimassa oleva ja perusteltu OSV IgnoredVulns -poikkeus hylattiin."

    $advisoryFilterLineDetected = & $androidModule {
        Test-OsvFilteredPackageLine -Line "GHSA-example-expiring and 1 alias have been filtered out because: bounded fixture"
    }
    Assert-True $advisoryFilterLineDetected "OSV:n advisory-kohtainen filtered out -rivi ei kasvata suodatettujen loydosten maaraa."
}
finally {
    if (Test-Path -LiteralPath $ignoredVulnConfigPath) {
        Remove-Item -LiteralPath $ignoredVulnConfigPath -Force
    }
}

$profile = Get-Content -Raw -LiteralPath $profilePath
foreach ($functionName in @("lc", "sc", "ac", "dc", "ss", "ds", "ms", "os", "ql", "db", "pc", "cs", "cr", "ga", "sentry", "lint-check", "security-check", "android-check", "dependency-check", "secret-scan", "deep-sec", "mobsf-scan", "osv-scan", "codeql-check", "dependabot-check", "pmd-check", "compose-stability", "compose-rules", "google-android-security", "sentry-check")) {
    Assert-True ($profile -match "function\s+$([regex]::Escape($functionName))\b") "PowerShell-profiilista puuttuu funktio $functionName."
}
Assert-True ($profile -match 'Import-ProjectCheckRouting') "PowerShell-profiili ei lataa keskitettyä projektireititystä."
Assert-True ($profile -match "Invoke-ProjectCheckCommand -Command 'lc'") "lint-check/lc ei käytä keskitettyä reititystä."
Assert-True ($profile -match "Invoke-ProjectCheckCommand -Command 'sc'") "security-check/sc ei käytä keskitettyä reititystä."
Assert-True ($profile -match "Invoke-ProjectCheckCommand -Command 'pc'") "pmd-check/pc ei käytä keskitettyä reititystä."
Assert-True ($profile -match "Invoke-ProjectCheckCommand -Command 'cs'") "compose-stability/cs ei käytä keskitettyä reititystä."
Assert-True ($profile -match "Invoke-ProjectCheckCommand -Command 'cr'") "compose-rules/cr ei käytä keskitettyä reititystä."
Assert-True ($profile -match "Invoke-ProjectCheckCommand -Command 'ga'") "google-android-security/ga ei käytä keskitettyä reititystä."
Assert-True ($profile -match "Invoke-ProjectCheckCommand -Command 'sentry'") "sentry-check/sentry ei käytä keskitettyä reititystä."
Assert-True ($profile -match "Alias:ac") "PowerShell-profiili ei poista vanhaa ac-aliasta."

$regressionFailures = [System.Collections.Generic.List[string]]::new()
function Assert-Regression {
    param(
        [Parameter(Mandatory)][bool]$Condition,
        [Parameter(Mandatory)][string]$Message
    )

    if (-not $Condition) {
        $regressionFailures.Add($Message)
    }
}

$semgrepStart = $moduleSource.IndexOf("function Invoke-SemgrepScan")
$projectSemgrepStart = $moduleSource.IndexOf("function Invoke-ProjectSemgrep")
Assert-Regression ($semgrepStart -ge 0 -and $projectSemgrepStart -gt $semgrepStart) "Invoke-SemgrepScan-lohkoa ei loytynyt."
if ($semgrepStart -ge 0 -and $projectSemgrepStart -gt $semgrepStart) {
    $semgrepSource = $moduleSource.Substring($semgrepStart, $projectSemgrepStart - $semgrepStart)
    Assert-Regression ($semgrepSource.Contains('"--error"')) "Semgrep-loydosten pitaa palauttaa virhe --error-valitsimella."
    Assert-Regression ($semgrepSource.Contains('"--strict"')) "Semgrep-konfiguraatiovirheiden pitaa palauttaa virhe --strict-valitsimella."
    Assert-Regression ($semgrepSource -match "semgrepSummary\.FindingCount") "Semgrep-JSON-loydokset pitaa varmistaa exit-koodista riippumatta."
}

$mobSfStart = $moduleSource.IndexOf("function Invoke-MobSfScanCommand")
$deepSecStart = $moduleSource.IndexOf("function Invoke-DeepSecCommand")
Assert-Regression ($mobSfStart -ge 0 -and $deepSecStart -gt $mobSfStart) "Invoke-MobSfScanCommand-lohkoa ei loytynyt."
if ($mobSfStart -ge 0 -and $deepSecStart -gt $mobSfStart) {
    $mobSfSource = $moduleSource.Substring($mobSfStart, $deepSecStart - $mobSfStart)
    Assert-Regression ($mobSfSource.Contains('"--exit-warning"')) "MobSFscan-loydosten pitaa palauttaa virhe --exit-warning-valitsimella."
    Assert-Regression ($mobSfSource -match "mobSfSummary\.FindingCount") "MobSFscan-JSON-loydokset pitaa varmistaa exit-koodista riippumatta."
    Assert-Regression ($mobSfSource -match "Raw finding groups") "MobSF-raportin pitaa erottaa raakaloydot suppressioiden jalkeisista löydöksistä."
    Assert-Regression ($mobSfSource -match "Blocking finding groups") "MobSF-raportin pitaa nimetä estävät löytöryhmät erikseen."
    Assert-Regression ($mobSfSource -match 'SuppressionCount \$mobSfSummary\.SuppressedCount') "MobSF-suppressioiden pitaa sailyä semanttisessa tuloksessa ilman varoitusluokitusta."
    Assert-Regression ($mobSfSource -match 'Scope \$scanPaths') "MobSF-run-manifestin pitaa julkaista todelliset source-set-polut."
    Assert-Regression ($mobSfSource -match 'JSON: mobsfscan\.json') "MobSF-raportti ei saa viitata julkaisemisen jalkeen kadonneeseen staging-polkuun."
}
Assert-Regression ($owaspSource -match '"REPORT_MISSING"') "Puuttuvan OWASP JSON -raportin pitaa muuttua tekniseksi raporttivirheeksi."
if ($deepSecStart -ge 0) {
    $androidCheckStart = $moduleSource.IndexOf("function Invoke-AndroidCheckCommand")
    if ($androidCheckStart -gt $deepSecStart) {
        $deepSecSource = $moduleSource.Substring($deepSecStart, $androidCheckStart - $deepSecStart)
        Assert-Regression ($deepSecSource -match "existing analyses") "DeepSec-raportin pitaa kertoa, kun aiemmat analyysit kaytetaan uudelleen."
    }
}

$summaryStart = $moduleSource.IndexOf("function Write-CheckSummary")
$invokeStart = $moduleSource.IndexOf("function Invoke-AndroidProjectCheck")
Assert-Regression ($summaryStart -ge 0 -and $invokeStart -gt $summaryStart) "Write-CheckSummary-lohkoa ei loytynyt."
if ($summaryStart -ge 0 -and $invokeStart -gt $summaryStart) {
    $summarySource = $moduleSource.Substring($summaryStart, $invokeStart - $summaryStart)
    Assert-Regression ($summarySource -match 'Get-AggregateCheckState') "Yhteenvedon pitää käyttää semanttista tilaprioriteettia."
}

$codeQlStart = $moduleSource.IndexOf("function Get-CodeQlGitState")
$dependabotStart = $moduleSource.IndexOf("function Invoke-DependabotCheckCommand")
Assert-Regression ($codeQlStart -ge 0 -and $dependabotStart -gt $codeQlStart) "Invoke-CodeQlCheckCommand-lohkoa ei loytynyt."
if ($codeQlStart -ge 0 -and $dependabotStart -gt $codeQlStart) {
    $codeQlSource = $moduleSource.Substring($codeQlStart, $dependabotStart - $codeQlStart)
    Assert-Regression ($codeQlSource -match "codeql[.]yaml") "CodeQL-tarkistuksen pitaa tunnistaa myos codeql.yaml-workflow."
    Assert-Regression ($codeQlSource.Contains('"--branch"')) "CodeQL-oletustarkistus pitaa rajata GitHubin oletushaaraan."
    Assert-Regression ($codeQlSource.Contains('"--commit"')) "CodeQL-tarkistuksen -CurrentCommit-tilan pitaa rajata nykyiseen commit-SHA:han."
    Assert-Regression ($codeQlSource -match "defaultBranchRef") "CodeQL-tarkistuksen pitaa ratkaista GitHubin oletushaara."
    Assert-Regression ($codeQlSource -match "expectedSha") "CodeQL-tuloksen SHA pitaa tarkistaa valittua commitia vasten."
    Assert-Regression ($codeQlSource -match "status.+porcelain") "CodeQL-tarkistuksen pitaa tunnistaa likainen paikallinen tyopuu."
    Assert-Regression ($codeQlSource -match 'database.+create') "CodeQL-tarkistuksen pitaa luoda paikallinen tietokanta, kun remote-ajo ei kata tyopuuta."
    Assert-Regression ($codeQlSource -match 'database.+analyze') "CodeQL-tarkistuksen pitaa analysoida paikallinen tietokanta."
    Assert-Regression ($codeQlSource -match 'codeql[.]sarif') "CodeQL-tarkistuksen pitaa julkaista paikallinen SARIF-raportti."
    Assert-Regression ($codeQlSource.Contains('"--paginate"')) "CodeQL-alerttien kaikki sivut pitaa hakea."
    Assert-Regression ($codeQlSource.Contains('"--slurp"')) "CodeQL-alerttisivut pitaa yhdistaa JSON-taulukoksi."
    Assert-Regression ($codeQlSource -match 'LOCAL_COVERED_BY_REMOTE') "CodeQL-tarkistuksen pitaa valttaa turha paikallisajo remote-SHA:n kattaessa puhtaan HEADin."
    Assert-Regression ($codeQlSource -match 'Get-CodeQlInputFingerprint') "CodeQL-tarkistuksen pitaa sitoa valimuisti nykyisiin inputteihin."
}
if ($dependabotStart -ge 0) {
    $securityCheckStart = $moduleSource.IndexOf("function Invoke-SecurityCheckCommand")
    if ($securityCheckStart -gt $dependabotStart) {
        $dependabotSource = $moduleSource.Substring($dependabotStart, $securityCheckStart - $dependabotStart)
        Assert-Regression ($dependabotSource.Contains('"--paginate"')) "Dependabot-alerttien kaikki sivut pitaa hakea."
        Assert-Regression ($dependabotSource.Contains('"--slurp"')) "Dependabot-alerttien sivut pitaa yhdistaa JSON-taulukoksi."
    }
}
Assert-Regression ($moduleSource -notmatch 'stability-analyzer.+version = `?"0[.]8[.]0') "Compose Stability Analyzer -ohjeessa ei saa olla vanhentunutta 0.8.0-versiota."
Assert-Regression ($moduleSource -notmatch 'compose[.]rules.+0[.]5[.]8') "Compose Rules -ohjeessa ei saa olla vanhentunutta 0.5.8-versiota."

$tempRootBase = [System.IO.Path]::GetTempPath()
$customModuleRoot = Join-Path $tempRootBase "android-check-custom-module-$([guid]::NewGuid().ToString('N'))"
$customToolRoot = Join-Path $tempRootBase "android-check-custom-tools-$([guid]::NewGuid().ToString('N'))"
$previousPath = [Environment]::GetEnvironmentVariable("PATH", "Process")
$previousPmdTestLog = [Environment]::GetEnvironmentVariable("PMD_TEST_LOG", "Process")
try {
    New-Item -ItemType Directory -Force -Path (Join-Path $customModuleRoot "mobile\src\main\java") | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $customModuleRoot "mobile\src\main\kotlin") | Out-Null
    New-Item -ItemType Directory -Force -Path $customToolRoot | Out-Null
    Set-Content -LiteralPath (Join-Path $customModuleRoot "settings.gradle") -Encoding utf8 -Value "include ':mobile'"
    Set-Content -LiteralPath (Join-Path $customModuleRoot "mobile\build.gradle") -Encoding utf8 -Value "plugins { id 'com.android.application' }"
    Set-Content -LiteralPath (Join-Path $customModuleRoot "mobile\src\main\java\Example.java") -Encoding utf8 -Value "class Example {}"
    Set-Content -LiteralPath (Join-Path $customModuleRoot "mobile\src\main\kotlin\Example.kt") -Encoding utf8 -Value "class Example"
    Set-Content -LiteralPath (Join-Path $customModuleRoot "gradlew.bat") -Encoding ascii -Value ((Get-CleanStaticAnalysisFixtureLines -ModulePath "mobile") + @(
        '@echo off',
        'echo %*>>"%~dp0gradle-args.txt"',
        'exit /b 0'
    ))
    Set-Content -LiteralPath (Join-Path $customToolRoot "pmd.cmd") -Encoding ascii -Value @(
        '@echo off',
        'if "%1"=="--version" (',
        '  echo PMD 7.26.0',
        '  exit /b 0',
        ')',
        'echo %*>>"%PMD_TEST_LOG%"',
        'exit /b 0'
    )

    [Environment]::SetEnvironmentVariable("PATH", "$customToolRoot;$previousPath", "Process")
    [Environment]::SetEnvironmentVariable("PMD_TEST_LOG", (Join-Path $customModuleRoot "pmd-args.txt"), "Process")

    $resolvedCustomModuleRoot = Invoke-AndroidProjectCheck -Command "lint-check" -Root (Join-Path $customModuleRoot "mobile\src") -ResolveOnly
    Assert-Regression ($resolvedCustomModuleRoot -eq $customModuleRoot) "Groovy DSL -projektijuurta ei tunnisteta mukautetusta moduulista."

    Invoke-AndroidProjectCheck -Command "lint-check" -Root $customModuleRoot 6>&1 | Out-Null
    $gradleArgsPath = Join-Path $customModuleRoot "gradle-args.txt"
    $gradleArgs = if (Test-Path -LiteralPath $gradleArgsPath) { Get-Content -Raw -LiteralPath $gradleArgsPath } else { "" }
    Assert-Regression ($gradleArgs -match ":mobile:ktlintCheck") "lint-check ei kayta loydetyn sovellusmoduulin ktlint-tehtavaa."
    Assert-Regression ($gradleArgs -match ":mobile:detekt") "lint-check ei kayta loydetyn sovellusmoduulin detekt-tehtavaa."
    Assert-Regression ($gradleArgs -match ":mobile:lint") "lint-check ei kayta loydetyn sovellusmoduulin lint-tehtavaa."

    Invoke-AndroidProjectCheck -Command "pmd-check" -Root $customModuleRoot 6>&1 | Out-Null
    $pmdArgsPath = Join-Path $customModuleRoot "pmd-args.txt"
    $pmdArgs = if (Test-Path -LiteralPath $pmdArgsPath) { Get-Content -LiteralPath $pmdArgsPath } else { @() }
    Assert-Regression (@($pmdArgs | Where-Object { $_ -match "--language kotlin" }).Count -eq 1) "PMD CPD ei aja Kotlin-tiedostoja erillisella kieliajolla."
    Assert-Regression (@($pmdArgs | Where-Object { $_ -match "--language java" }).Count -eq 1) "PMD CPD ei aja Java-tiedostoja erillisella kieliajolla."
    Assert-Regression (($pmdArgs -join "`n") -match "mobile[\\/]src[\\/]main") "PMD CPD ei skannaa mukautetun sovellusmoduulin lahteita."
}
catch {
    $regressionFailures.Add("Mukautetun Android-moduulin regressiotesti epaonnistui: $($_.Exception.Message)")
}
finally {
    [Environment]::SetEnvironmentVariable("PATH", $previousPath, "Process")
    [Environment]::SetEnvironmentVariable("PMD_TEST_LOG", $previousPmdTestLog, "Process")
    foreach ($path in @($customModuleRoot, $customToolRoot)) {
        if (Test-Path -LiteralPath $path) {
            $resolvedTempRootBase = (Resolve-Path -LiteralPath $tempRootBase).Path
            $resolvedPath = (Resolve-Path -LiteralPath $path).Path
            Assert-True ($resolvedPath.StartsWith($resolvedTempRootBase, [System.StringComparison]::OrdinalIgnoreCase)) "Valiaikainen testihakemisto ei ole temp-hakemiston alla."
            Remove-Item -LiteralPath $resolvedPath -Recurse -Force
        }
    }
}

$tempRootBase = [System.IO.Path]::GetTempPath()
$advisoryLintRoot = Join-Path $tempRootBase "android-check-advisory-lint-$([guid]::NewGuid().ToString('N'))"
try {
    New-Item -ItemType Directory -Force -Path (Join-Path $advisoryLintRoot "app") | Out-Null
    Set-Content -LiteralPath (Join-Path $advisoryLintRoot "settings.gradle.kts") -Encoding utf8 -Value 'include(":app")'
    Set-Content -LiteralPath (Join-Path $advisoryLintRoot "app\build.gradle.kts") -Encoding utf8 -Value ''
    Set-Content -LiteralPath (Join-Path $advisoryLintRoot "gradlew.bat") -Encoding ascii -Value ((Get-CleanStaticAnalysisFixtureLines -ModulePath "app") + @(
        '@echo off',
        'echo %* | findstr /c:":app:lint" >nul',
        'if %errorlevel%==0 (',
        '  mkdir "%~dp0app\build\reports" 2>nul',
        '  mkdir "%~dp0app\build\intermediates\lint_intermediate_text_report\debug\lintReportDebug" 2>nul',
        '  echo ^<?xml version="1.0"?^>^<issues format="6"^>^<issue id="PluralsCandidate" severity="Warning" message="Use plurals"^>^<location file="C:\fake\app\src\main\res\values\strings.xml" line="5" /^>^</issue^>^</issues^>>"%~dp0app\build\reports\lint-results-debug.xml"',
        '  echo C:\fake\app\src\main\res\values\strings.xml: Warning: Use plurals [PluralsCandidate]>"%~dp0app\build\reports\lint-results-debug.txt"',
        '  echo 0 errors, 1 warnings>>"%~dp0app\build\reports\lint-results-debug.txt"',
        '  copy /y "%~dp0app\build\reports\lint-results-debug.txt" "%~dp0app\build\intermediates\lint_intermediate_text_report\debug\lintReportDebug\lint-results-debug.txt" >nul',
        ')',
        'exit /b 0'
    ))

    $advisorySummary = Invoke-AndroidProjectCheck -Command "lint-check" -Root $advisoryLintRoot 6>&1 | Out-String
    Assert-Regression ($advisorySummary -match "android lint: WARNINGS \(1\)") "Samaa Android Lint -loydosta ei saa laskea kahdesti Gradlen rinnakkaisista raporttipoluista."
    Assert-Regression ($global:AndroidProjectCheckLastExitCode -eq 0) "Ei-blokkaavat Android Lint -varoitukset eivat saa muuttaa exit-koodia."
}
catch {
    $regressionFailures.Add("Android Lint -varoitusyhteenvedon regressiotesti epaonnistui: $($_.Exception.Message)")
}
finally {
    if (Test-Path -LiteralPath $advisoryLintRoot) {
        $resolvedTempRootBase = (Resolve-Path -LiteralPath $tempRootBase).Path
        $resolvedAdvisoryLintRoot = (Resolve-Path -LiteralPath $advisoryLintRoot).Path
        Assert-True ($resolvedAdvisoryLintRoot.StartsWith($resolvedTempRootBase, [System.StringComparison]::OrdinalIgnoreCase)) "Valiaikainen testihakemisto ei ole temp-hakemiston alla."
        Remove-Item -LiteralPath $resolvedAdvisoryLintRoot -Recurse -Force
    }
}

if ($regressionFailures.Count -gt 0) {
    throw ("Regressiot puuttuvat:`n- " + ($regressionFailures -join "`n- "))
}

Write-Output "AndroidProjectChecks.Tests.ps1 OK"
