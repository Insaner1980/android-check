#Requires -Version 5.1

$ErrorActionPreference = "Stop"

$workspaceRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $workspaceRoot "tools\AndroidProjectChecks.psm1"
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("android-check-google-security-" + [guid]::NewGuid().ToString("N"))
$previousLegacyConfig = [Environment]::GetEnvironmentVariable("ANDROID_CHECK_ALLOW_LEGACY_CONFIG", "Process")

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) {
        throw $Message
    }
}

function Assert-Equal {
    param($Expected, $Actual, [string]$Message)
    if ($Expected -ne $Actual) {
        throw "$Message Expected '$Expected', got '$Actual'."
    }
}

function New-LintReportWriter {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$IssueId,
        [Parameter(Mandatory)][string]$Severity,
        [int]$ExitCode = 0
    )

    Set-Content -LiteralPath $Path -Encoding ascii -Value @(
        '@echo off',
        'echo invoked>"%~dp0gradle-invoked.txt"',
        'mkdir "%~dp0app\build\reports" 2>nul',
        "echo ^<?xml version=`"1.0`"?^>^<issues format=`"6`"^>^<issue id=`"$IssueId`" severity=`"$Severity`" message=`"Fixture finding`"^>^<location file=`"C:\fixture\MainActivity.kt`" line=`"1`" /^>^</issue^>^</issues^>>`"%~dp0app\build\reports\lint-results-debug.xml`"",
        $(if ($ExitCode -ne 0) { 'echo Lint found 1 errors and 0 warnings.' } else { $null }),
        "exit /b $ExitCode"
    )
}

Import-Module $modulePath -Force

try {
    [Environment]::SetEnvironmentVariable("ANDROID_CHECK_ALLOW_LEGACY_CONFIG", "1", "Process")

    $aliasOnlyRoot = Join-Path $tempRoot "alias-only"
    New-Item -ItemType Directory -Force -Path (Join-Path $aliasOnlyRoot "app") | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $aliasOnlyRoot "gradle") | Out-Null
    Set-Content -LiteralPath (Join-Path $aliasOnlyRoot "settings.gradle.kts") -Encoding utf8 -Value 'include(":app")'
    Set-Content -LiteralPath (Join-Path $aliasOnlyRoot "app\build.gradle.kts") -Encoding utf8 -Value 'dependencies { implementation("androidx.core:core-ktx:1.0.0") }'
    Set-Content -LiteralPath (Join-Path $aliasOnlyRoot "gradle\libs.versions.toml") -Encoding utf8 -Value 'android-security-lints = { module = "com.android.security.lint:lint", version = "1.0.4" }'
    New-LintReportWriter -Path (Join-Path $aliasOnlyRoot "gradlew.bat") -IssueId "InsecureLegacyExternalStorage" -Severity "Warning"

    Invoke-AndroidProjectCheck -Command "google-android-security" -Root $aliasOnlyRoot 6>&1 | Out-Null
    Assert-Equal 1 $global:AndroidProjectCheckLastExitCode "Pelkkä version catalog -alias ei saa kelvata lintChecks-kytkennäksi."
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $aliasOnlyRoot "gradle-invoked.txt"))) "Gradlea ei pidä käynnistää, jos app-moduulin lintChecks-kytkentä puuttuu."
    $aliasOnlyReport = Get-Content -Raw -LiteralPath (Join-Path $aliasOnlyRoot "reports\google-android-security.txt")
    Assert-True ($aliasOnlyReport -match "lintChecks -riippuvuutta ei ole konfiguroitu") "Puuttuva lintChecks-kytkentä pitää selittää raportissa."

    $unrelatedErrorRoot = Join-Path $tempRoot "unrelated-error"
    New-Item -ItemType Directory -Force -Path (Join-Path $unrelatedErrorRoot "app") | Out-Null
    Set-Content -LiteralPath (Join-Path $unrelatedErrorRoot "settings.gradle.kts") -Encoding utf8 -Value 'include(":app")'
    Set-Content -LiteralPath (Join-Path $unrelatedErrorRoot "app\build.gradle.kts") -Encoding utf8 -Value 'dependencies { lintChecks("com.android.security.lint:lint:1.0.4") }'
    New-LintReportWriter -Path (Join-Path $unrelatedErrorRoot "gradlew.bat") -IssueId "UnrelatedAndroidLintError" -Severity "Error" -ExitCode 1

    Invoke-AndroidProjectCheck -Command "google-android-security" -Root $unrelatedErrorRoot 6>&1 | Out-Null
    Assert-Equal 0 $global:AndroidProjectCheckLastExitCode "Muun Android Lint -säännön löydös ei saa muuttua Google Security Lints -löydökseksi."
    $unrelatedErrorReport = Get-Content -Raw -LiteralPath (Join-Path $unrelatedErrorRoot "reports\google-android-security.txt")
    Assert-True ($unrelatedErrorReport -match "Blocking findings: 0") "Google Security -politiikan pitää rajata blokkaavat löydökset Googlen omiin sääntötunnuksiin."

    $multiModuleRoot = Join-Path $tempRoot "multi-module"
    foreach ($relativePath in @("app\src\main", "game\src\main", "config")) {
        New-Item -ItemType Directory -Force -Path (Join-Path $multiModuleRoot $relativePath) | Out-Null
    }
    Set-Content -LiteralPath (Join-Path $multiModuleRoot "settings.gradle.kts") -Encoding utf8 -Value 'include(":app", ":game")'
    Set-Content -LiteralPath (Join-Path $multiModuleRoot "build.gradle.kts") -Encoding utf8 -Value ''
    Set-Content -LiteralPath (Join-Path $multiModuleRoot "app\build.gradle.kts") -Encoding utf8 -Value @(
        'android { lint { checkDependencies = true } }',
        'dependencies { lintChecks("com.android.security.lint:lint:1.0.4") }'
    )
    Set-Content -LiteralPath (Join-Path $multiModuleRoot "game\build.gradle.kts") -Encoding utf8 -Value ''
    Set-Content -LiteralPath (Join-Path $multiModuleRoot "config\semgrep.yml") -Encoding utf8 -Value 'rules: []'
    Set-Content -LiteralPath (Join-Path $multiModuleRoot "config\check-exceptions.json") -Encoding utf8 -Value '{"schemaVersion":1,"exceptions":[]}'
    Set-Content -LiteralPath (Join-Path $multiModuleRoot "config\android-check.json") -Encoding utf8 -Value @'
{
  "schemaVersion": 1,
  "exceptionsFile": "config/check-exceptions.json",
  "projectId": "google-security-multi-module-fixture",
  "modules": [
    { "path": ":app", "relativePath": "app", "kind": "android-application", "required": true, "variants": ["debug"], "sourceSets": ["main"] },
    { "path": ":game", "relativePath": "game", "kind": "android-library", "required": true, "variants": ["debug"], "sourceSets": ["main"] }
  ],
  "buildTasks": [":app:assembleDebug", ":game:assembleDebug"],
  "testTasks": [":app:testDebugUnitTest", ":game:testDebugUnitTest"],
  "includedBuilds": [],
  "checks": {
    "ktlintTasks": [":app:ktlintCheck", ":game:ktlintCheck"],
    "detektTasks": [":app:detekt", ":game:detekt"],
    "lintTasks": [":app:lintDebug", ":game:lintDebug"],
    "stabilityTasks": [":app:stabilityCheck"],
    "dependencyConfigurations": ["debugRuntimeClasspath"],
    "dependencyCheckTasks": [":app:dependencyCheckAggregate"],
    "semgrepConfig": "config/semgrep.yml"
  }
}
'@
    New-LintReportWriter -Path (Join-Path $multiModuleRoot "gradlew.bat") -IssueId "PluralsCandidate" -Severity "Warning"

    $multiModulePlan = Invoke-AndroidProjectCheck -Command "google-android-security" -Root $multiModuleRoot -PlanOnly 6>&1 | Out-String
    Assert-True ($multiModulePlan -match [regex]::Escape(":app:lintDebug")) "Google Android Security -suunnitelma ei kerro ajettavaa debug-lint-tehtävää."
    Assert-True ($multiModulePlan -match "current-run") "Google Android Security -suunnitelma ei vaadi nykyajon raporttia."

    Invoke-AndroidProjectCheck -Command "google-android-security" -Root $multiModuleRoot 6>&1 | Out-Null
    Assert-Equal 0 $global:AndroidProjectCheckLastExitCode "App-moduulin checkDependencies-ajo ei saa vaatia erillistä XML-raporttia jokaiselta lintTasks-listan moduulilta."
    $multiModuleReport = Get-Content -Raw -LiteralPath (Join-Path $multiModuleRoot "reports\google-android-security.txt")
    Assert-True ($multiModuleReport -match "Blocking findings: 0") "Monimoduuliprojektin ei-Google-varoituksen pitää säilyä neuvovana."
}
finally {
    [Environment]::SetEnvironmentVariable("ANDROID_CHECK_ALLOW_LEGACY_CONFIG", $previousLegacyConfig, "Process")
    if (Test-Path -LiteralPath $tempRoot) {
        $resolvedTempBase = (Resolve-Path -LiteralPath ([IO.Path]::GetTempPath())).Path
        $resolvedFixture = (Resolve-Path -LiteralPath $tempRoot).Path
        Assert-True ($resolvedFixture.StartsWith($resolvedTempBase, [StringComparison]::OrdinalIgnoreCase)) "Väliaikaisen Google Security Lints -testihakemiston pitää olla temp-hakemiston alla."
        Remove-Item -LiteralPath $resolvedFixture -Recurse -Force
    }
}

Write-Output "GoogleAndroidSecurity.Tests.ps1 OK"
