#Requires -Version 5.1

$ErrorActionPreference = "Stop"
$env:ANDROID_CHECK_ALLOW_LEGACY_CONFIG = "1"

$workspaceRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $workspaceRoot "tools\AndroidProjectChecks.psm1"
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("android-check-lint-xml-" + [guid]::NewGuid().ToString("N"))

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

Import-Module $modulePath -Force
$androidModule = Get-Module AndroidProjectChecks

try {
    New-Item -ItemType Directory -Force -Path $tempRoot | Out-Null
    $emptyXmlPath = Join-Path $tempRoot "empty.xml"
    $findingXmlPath = Join-Path $tempRoot "finding.xml"
    $malformedXmlPath = Join-Path $tempRoot "malformed.xml"
    Set-Content -LiteralPath $emptyXmlPath -Encoding utf8 -Value '<?xml version="1.0" encoding="UTF-8"?><issues format="6" by="lint 8.0" />'
    Set-Content -LiteralPath $findingXmlPath -Encoding utf8 -Value @'
<?xml version="1.0" encoding="UTF-8"?>
<issues format="6" by="lint 8.0">
  <issue id="DataExtractionRules" severity="Warning" message="Backup rules are missing">
    <location file="C:\fixture\app\src\main\AndroidManifest.xml" line="12" column="5" />
  </issue>
</issues>
'@
    Set-Content -LiteralPath $malformedXmlPath -Encoding utf8 -Value '<issues><issue id="DataExtractionRules"></issues>'

    $xmlResults = & $androidModule {
        param($EmptyPath, $FindingPath, $MalformedPath)

        $malformedRejected = $false
        try {
            Read-AndroidLintXmlFindings -ReportPath $MalformedPath | Out-Null
        }
        catch {
            $malformedRejected = $_.Exception.Message -match "REPORT_INVALID"
        }
        [pscustomobject]@{
            Empty = @(Read-AndroidLintXmlFindings -ReportPath $EmptyPath)
            Findings = @(Read-AndroidLintXmlFindings -ReportPath $FindingPath)
            MalformedRejected = $malformedRejected
        }
    } $emptyXmlPath $findingXmlPath $malformedXmlPath
    Assert-Equal 0 $xmlResults.Empty.Count "Validin tyhjän Android Lint XML:n pitää merkitä nollaa löydöstä."
    Assert-Equal 1 $xmlResults.Findings.Count "Android Lint XML -löydös puuttuu."
    Assert-Equal "DataExtractionRules" $xmlResults.Findings[0].IssueId "Android Lint XML -sääntötunnus ei säilynyt."
    Assert-True $xmlResults.MalformedRejected "Virheellinen Android Lint XML pitää hylätä REPORT_INVALID-tilaan."

    $staleRoot = Join-Path $tempRoot "stale fixture"
    New-Item -ItemType Directory -Force -Path (Join-Path $staleRoot "app\build\reports") | Out-Null
    Set-Content -LiteralPath (Join-Path $staleRoot "settings.gradle.kts") -Encoding utf8 -Value 'include(":app")'
    Set-Content -LiteralPath (Join-Path $staleRoot "app\build.gradle.kts") -Encoding utf8 -Value ''
    Set-Content -LiteralPath (Join-Path $staleRoot "app\build\reports\lint-results-debug.xml") -Encoding utf8 -Value '<?xml version="1.0"?><issues format="6" />'
    Set-Content -LiteralPath (Join-Path $staleRoot "gradlew.bat") -Encoding ascii -Value @(
        '@echo off',
        'exit /b 0'
    )
    Invoke-AndroidProjectCheck -Command "lint-check" -Root $staleRoot 6>&1 | Out-Null
    Assert-Equal 2 $global:AndroidProjectCheckLastExitCode "Vanha XML ilman nykyajon uutta XML:ää pitää tulkita REPORT_MISSING-virheeksi."
    $staleReport = Get-Content -Raw -LiteralPath (Join-Path $staleRoot "reports\lint.txt")
    Assert-True ($staleReport -match "REPORT_MISSING|current-run Android lint XML") "Puuttuvan nykyajo-XML:n syy ei näy raportissa."

    $duplicateRoot = Join-Path $tempRoot "duplicate fixture"
    New-Item -ItemType Directory -Force -Path (Join-Path $duplicateRoot "app") | Out-Null
    Set-Content -LiteralPath (Join-Path $duplicateRoot "settings.gradle.kts") -Encoding utf8 -Value 'include(":app")'
    Set-Content -LiteralPath (Join-Path $duplicateRoot "app\build.gradle.kts") -Encoding utf8 -Value ''
    Set-Content -LiteralPath (Join-Path $duplicateRoot "gradlew.bat") -Encoding ascii -Value @(
        '@echo off',
        'echo %* | findstr /c:":app:ktlintCheck" >nul',
        'if %errorlevel%==0 (',
        '  mkdir "%~dp0app\build\reports\ktlint\ktlintMainSourceSetCheck" 2>nul',
        '  type nul >"%~dp0app\build\reports\ktlint\ktlintMainSourceSetCheck\ktlintMainSourceSetCheck.txt"',
        ')',
        'echo %* | findstr /c:":app:detekt" >nul',
        'if %errorlevel%==0 (',
        '  mkdir "%~dp0app\build\reports\detekt" 2>nul',
        '  echo ^<?xml version="1.0" encoding="UTF-8"?^>^<checkstyle version="4.3"^>^</checkstyle^>>"%~dp0app\build\reports\detekt\detekt.xml"',
        ')',
        'echo %* | findstr /c:":app:lint" >nul',
        'if %errorlevel%==0 (',
        '  mkdir "%~dp0app\build\reports" 2>nul',
        '  mkdir "%~dp0app\build\intermediates\lint_intermediate_text_report\debug\lintReportDebug" 2>nul',
        '  echo ^<?xml version="1.0" encoding="UTF-8"?^>^<issues format="6"^>^<issue id="PluralsCandidate" severity="Warning" message="Use plurals"^>^<location file="C:\fixture\strings.xml" line="5" /^>^</issue^>^</issues^>>"%~dp0app\build\reports\lint-results-debug.xml"',
        '  echo C:\fixture\strings.xml:5: Warning: Use plurals [PluralsCandidate]>"%~dp0app\build\reports\lint-results-debug.txt"',
        '  echo 0 errors, 1 warnings>>"%~dp0app\build\reports\lint-results-debug.txt"',
        '  copy /y "%~dp0app\build\reports\lint-results-debug.txt" "%~dp0app\build\intermediates\lint_intermediate_text_report\debug\lintReportDebug\lint-results-debug.txt" >nul',
        ')',
        'exit /b 0'
    )
    $duplicateSummary = Invoke-AndroidProjectCheck -Command "lint-check" -Root $duplicateRoot 6>&1 | Out-String
    Assert-True ($duplicateSummary -match "android lint: WARNINGS \(1\)") "XML:n ja tekstiraportin rinnakkaiset kopiot eivät saa monistaa löydösmäärää."
    Assert-Equal 0 $global:AndroidProjectCheckLastExitCode "Ei-blokkaavan XML-löydöksen pitää säilyä neuvovana."
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        $resolvedTempBase = (Resolve-Path -LiteralPath ([IO.Path]::GetTempPath())).Path
        $resolvedFixture = (Resolve-Path -LiteralPath $tempRoot).Path
        Assert-True ($resolvedFixture.StartsWith($resolvedTempBase, [StringComparison]::OrdinalIgnoreCase)) "Väliaikainen Android Lint XML -testihakemisto ei ole temp-hakemiston alla."
        Remove-Item -LiteralPath $resolvedFixture -Recurse -Force
    }
}

Write-Output "AndroidLintXml.Tests.ps1 OK"
