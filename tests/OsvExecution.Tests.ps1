#Requires -Version 5.1

$ErrorActionPreference = "Stop"

$workspaceRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $workspaceRoot "tools\AndroidProjectChecks.psm1"
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("android-check-osv-execution-" + [guid]::NewGuid().ToString("N"))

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
    $context = [pscustomobject]@{
        Root = $tempRoot
        ReportsDir = Join-Path $tempRoot "reports"
        RunId = "osv-fixture"
        Config = [pscustomobject]@{ Name = "osv-fixture" }
    }

    $plan = & $androidModule { param($Context) Get-CheckPlan -Command "osv-scan" -Context $Context } $context
    $planText = $plan -join "`n"
    Assert-True ($planText -match [regex]::Escape($tempRoot)) "OSV-suunnitelma ei kerro ratkaistua projektijuurta."
    Assert-True ($planText -match [regex]::Escape("reports/osv.json")) "OSV-suunnitelma ei kerro raakaa JSON-raporttia."
    Assert-True ($planText -match [regex]::Escape("reports/osv-filtered.json")) "OSV-suunnitelma ei kerro suodatettua JSON-raporttia."
    Assert-True ($planText -match [regex]::Escape("gradle/verification-metadata.xml")) "OSV-suunnitelma ei kerro Android-riippuvuusmetadatan kattavuutta."

    function Invoke-OsvFixtureCase {
        param(
            [Parameter(Mandatory)][string]$Case,
            [Parameter(Mandatory)]$Context,
            [Parameter(Mandatory)]$Module
        )

        $configDirectory = Join-Path $Context.Root "gradle"
        $configPath = Join-Path $configDirectory "osv-scanner.toml"
        if (Test-Path -LiteralPath $Context.ReportsDir) {
            Remove-Item -LiteralPath $Context.ReportsDir -Recurse -Force
        }
        New-Item -ItemType Directory -Force -Path $configDirectory | Out-Null
        Remove-Item -LiteralPath $configPath -Force -ErrorAction SilentlyContinue
        if ($Case -eq "package-override-hidden") {
            Set-Content -LiteralPath $configPath -Encoding utf8 -Value @(
                '[[PackageOverrides]]',
                'name = "fixture:package"',
                'version = "1.0.0"',
                'ecosystem = "Maven"',
                'vulnerability.ignore = true',
                'effectiveUntil = 2099-12-31',
                'reason = "Bounded fixture."'
            )
        }
        elseif ($Case -eq "ignored-vuln-hidden") {
            Set-Content -LiteralPath $configPath -Encoding utf8 -Value @(
                '[[IgnoredVulns]]',
                'id = "GHSA-fixture"',
                'ignoreUntil = 2099-12-31',
                'reason = "Bounded advisory fixture."'
            )
        }
        elseif ($Case -eq "filtered-extra") {
            Set-Content -LiteralPath $configPath -Encoding utf8 -Value '# Empty project config fixture.'
        }

        return & $Module {
            param($Context, $Case)

            $script:OsvExecutionFixtureCase = $Case
            function Resolve-OsvScannerExecutable {
                return "osv-scanner-fixture.exe"
            }
            function Invoke-OsvNativeReport {
                param($Executable, $Arguments, $WorkingDirectory, $ReportPath, $Context)

                if ($Arguments -notcontains "--allow-no-lockfiles") {
                    throw "fixture --allow-no-lockfiles missing"
                }
                if ($Arguments -notcontains "--all-packages") {
                    throw "fixture --all-packages missing"
                }
                $exclusions = for ($index = 0; $index -lt $Arguments.Count - 1; $index++) {
                    if ($Arguments[$index] -eq "--experimental-exclude") {
                        [string]$Arguments[$index + 1]
                    }
                }
                if ($exclusions -contains "gradle") {
                    throw "fixture Gradle metadata directory must be scanned"
                }
                New-Item -ItemType Directory -Force -Path $Context.ReportsDir | Out-Null
                Set-Content -LiteralPath $ReportPath -Encoding utf8 -Value "fixture"
                $outputIndex = [array]::IndexOf([object[]]$Arguments, "--output-file")
                if ($outputIndex -lt 0 -or $outputIndex + 1 -ge $Arguments.Count) {
                    throw "fixture output path missing"
                }
                $fixtureJsonPath = [string]$Arguments[$outputIndex + 1]
                $isFilteredView = [IO.Path]::GetFileName($fixtureJsonPath) -eq "osv-filtered.json"
                $findingJson = '{"results":[{"source":{"path":"gradle/verification-metadata.xml","type":"lockfile"},"packages":[{"package":{"name":"fixture:package","version":"1.0.0","ecosystem":"Maven"},"groups":[{"ids":["GHSA-fixture"],"aliases":["CVE-2099-0001","GHSA-fixture"]}],"vulnerabilities":[]}]}]}'
                switch ($script:OsvExecutionFixtureCase) {
                    "exit0-findings" {
                        Set-Content -LiteralPath $fixtureJsonPath -Encoding utf8 -Value $findingJson
                        return [pscustomobject]@{ ExitCode = 0; FilteredCount = 0; TimedOut = $false }
                    }
                    "exit1-empty" {
                        Set-Content -LiteralPath $fixtureJsonPath -Encoding utf8 -Value '{"results":[]}'
                        return [pscustomobject]@{ ExitCode = 1; FilteredCount = 0; TimedOut = $false }
                    }
                    "null-results-clean" {
                        Set-Content -LiteralPath $fixtureJsonPath -Encoding utf8 -Value '{"results":null}'
                        return [pscustomobject]@{ ExitCode = 0; FilteredCount = 0; TimedOut = $false }
                    }
                    "buildscript-only-clean" {
                        Set-Content -LiteralPath $fixtureJsonPath -Encoding utf8 -Value '{"results":[{"source":{"path":"buildscript-gradle.lockfile","type":"lockfile"},"packages":[{"package":{"name":"fixture:plugin","version":"1.0.0","ecosystem":"Maven"}}]}]}'
                        return [pscustomobject]@{ ExitCode = 0; FilteredCount = 0; TimedOut = $false }
                    }
                    "covered-clean" {
                        Set-Content -LiteralPath $fixtureJsonPath -Encoding utf8 -Value '{"results":[{"source":{"path":"gradle/verification-metadata.xml","type":"lockfile"},"packages":[{"package":{"name":"fixture:runtime","version":"1.0.0","ecosystem":"Maven"}},{"package":{"name":"fixture:transitive","version":"2.0.0","ecosystem":"Maven"}}]}]}'
                        return [pscustomobject]@{ ExitCode = 0; FilteredCount = 0; TimedOut = $false }
                    }
                    "exit1-no-json" {
                        return [pscustomobject]@{ ExitCode = 1; FilteredCount = 0; TimedOut = $false }
                    }
                    "package-override-hidden" {
                        Set-Content -LiteralPath $fixtureJsonPath -Encoding utf8 -Value $(if ($isFilteredView) { '{"results":[]}' } else { $findingJson })
                        return [pscustomobject]@{ ExitCode = $(if ($isFilteredView) { 0 } else { 1 }); FilteredCount = 0; TimedOut = $false }
                    }
                    "ignored-vuln-hidden" {
                        Set-Content -LiteralPath $fixtureJsonPath -Encoding utf8 -Value $(if ($isFilteredView) { '{"results":[]}' } else { $findingJson })
                        return [pscustomobject]@{ ExitCode = $(if ($isFilteredView) { 0 } else { 1 }); FilteredCount = $(if ($isFilteredView) { 1 } else { 0 }); TimedOut = $false }
                    }
                    "filtered-extra" {
                        Set-Content -LiteralPath $fixtureJsonPath -Encoding utf8 -Value $(if ($isFilteredView) { $findingJson } else { '{"results":[]}' })
                        return [pscustomobject]@{ ExitCode = $(if ($isFilteredView) { 1 } else { 0 }); FilteredCount = 0; TimedOut = $false }
                    }
                    default {
                        throw "unknown fixture case"
                    }
                }
            }

            Invoke-OsvScanCommand -Context $Context
        } $Context $Case
    }

    $missingJsonResult = Invoke-OsvFixtureCase -Case "exit1-no-json" -Context $context -Module $androidModule
    Assert-Equal "ERROR" $missingJsonResult.State "OSV exit 1 ilman JSON-raporttia ei saa muuttua löydökseksi."
    Assert-Equal 2 $missingJsonResult.ExitCode "OSV exit 1 ilman JSON-raporttia pitää normalisoida tekniseksi virheeksi."

    $findingResult = Invoke-OsvFixtureCase -Case "exit0-findings" -Context $context -Module $androidModule
    Assert-Equal "FINDINGS" $findingResult.State "Validin OSV-JSONin löydökset eivät saa muuttua CLEAN-tulokseksi native exit 0:lla."
    Assert-Equal 1 $findingResult.ExitCode "OSV-JSON-löydöksen semanttisen exit-koodin pitää olla 1."
    Assert-Equal 1 $findingResult.FindingCount "OSV-löydösten määrän pitää välittyä koneelliseen tulokseen."

    $inconsistentResult = Invoke-OsvFixtureCase -Case "exit1-empty" -Context $context -Module $androidModule
    Assert-Equal "ERROR" $inconsistentResult.State "OSV exit 1 ja tyhjä validi JSON pitää tulkita ristiriitaiseksi virheeksi."
    Assert-Equal 2 $inconsistentResult.ExitCode "Ristiriitaisen OSV-tuloksen semanttisen exit-koodin pitää olla 2."

    $nullResultsResult = Invoke-OsvFixtureCase -Case "null-results-clean" -Context $context -Module $androidModule
    Assert-Equal "ERROR" $nullResultsResult.State "OSV:n tyhjä no-lockfile-raportti ei saa muuttua CLEAN-tulokseksi."
    Assert-Equal "COVERAGE_INCOMPLETE" $nullResultsResult.ReasonCode "Tyhjän OSV-raportin pitää kertoa puutteellisesta kattavuudesta."

    $buildscriptOnlyResult = Invoke-OsvFixtureCase -Case "buildscript-only-clean" -Context $context -Module $androidModule
    Assert-Equal "ERROR" $buildscriptOnlyResult.State "Pelkkä buildscript-lukitus ei saa todistaa Android-sovelluksen riippuvuuksia puhtaiksi."
    Assert-Equal "COVERAGE_INCOMPLETE" $buildscriptOnlyResult.ReasonCode "Puuttuvan Android-riippuvuusmetadatan pitää näkyä kattavuusvirheenä."

    $coveredCleanResult = Invoke-OsvFixtureCase -Case "covered-clean" -Context $context -Module $androidModule
    Assert-Equal "CLEAN" $coveredCleanResult.State "OSV-ajon pitää olla CLEAN, kun Android-riippuvuusmetadata skannattiin ilman löydöksiä."
    $coveredCleanReport = Get-Content -Raw -LiteralPath (Join-Path $context.ReportsDir "osv.txt")
    Assert-True ($coveredCleanReport.Contains("Poikkeuksettomat skannatut paketit: 2")) "OSV-raportti ei kerro skannattujen pakettien kokonaismäärää."

    $packageOverrideResult = Invoke-OsvFixtureCase -Case "package-override-hidden" -Context $context -Module $androidModule
    Assert-Equal "FINDINGS" $packageOverrideResult.State "PackageOverrides ei saa muuttaa raakaskannin löydöstä CLEAN-tilaksi."
    Assert-Equal 1 $packageOverrideResult.ExitCode "Pakettipoikkeuksella piilotetun löydöksen pitää palauttaa semanttinen exit 1."
    $packageOverrideReport = Get-Content -Raw -LiteralPath (Join-Path $context.ReportsDir "osv.txt")
    Assert-True ($packageOverrideReport.Contains("Poikkeuksettomat OSV-loydokset: 1")) "OSV-raportti ei näytä raakaskannin löydösmäärää."
    Assert-True ($packageOverrideReport.Contains("PackageOverrides-saantojen piilottamia estavia loydoksia: 1")) "Pakettipoikkeuksen piilottama löydös ei tullut näkyviin estävänä."
    Assert-True ($packageOverrideReport.Contains("fixture:package@1.0.0")) "Pakettipoikkeuksen piilottaman löydöksen pakettitieto puuttuu raportista."
    Assert-True (Test-Path -LiteralPath (Join-Path $context.ReportsDir "osv-filtered.json")) "Poikkeuksilla suodatettua JSON-näkymää ei julkaistu erikseen."

    $ignoredVulnResult = Invoke-OsvFixtureCase -Case "ignored-vuln-hidden" -Context $context -Module $androidModule
    Assert-Equal "CLEAN" $ignoredVulnResult.State "Täsmällinen advisory-poikkeus saa säilyä ei-estävänä, kun raakaskanni julkaistaan."
    Assert-Equal 1 $ignoredVulnResult.AdvisoryCount "Toteutunut advisory-poikkeus pitää säilyttää varoituksena."
    $ignoredVulnReport = Get-Content -Raw -LiteralPath (Join-Path $context.ReportsDir "osv.txt")
    Assert-True ($ignoredVulnReport.Contains("Advisory-kohtaisesti hyvaksyttyja loydoksia: 1")) "Toteutunut advisory-poikkeus ei näy raportissa."
    Assert-True ($ignoredVulnReport.Contains("PackageOverrides-saantojen piilottamia estavia loydoksia: 0")) "Advisory-poikkeus luokiteltiin virheellisesti pakettipoikkeukseksi."

    $filteredExtraResult = Invoke-OsvFixtureCase -Case "filtered-extra" -Context $context -Module $androidModule
    Assert-Equal "ERROR" $filteredExtraResult.State "Suodatettu OSV-näkymä ei saa sisältää poikkeuksettomasta tuloksesta puuttuvia löydöksiä."
    Assert-Equal 2 $filteredExtraResult.ExitCode "Poikkeuksettoman ja suodatetun OSV-tuloksen ristiriidan pitää palauttaa tekninen exit 2."

    $nativeReportPath = Join-Path $context.ReportsDir "osv-native.txt"
    $startFailure = & $androidModule {
        param($Context, $ReportPath)

        function Invoke-ManagedProcess {
            throw "fixture start failure"
        }

        Invoke-OsvNativeReport `
            -Executable "missing-osv-fixture.exe" `
            -Arguments @("scan") `
            -WorkingDirectory $Context.Root `
            -ReportPath $ReportPath `
            -Context $Context
    } $context $nativeReportPath
    Assert-Equal 2 $startFailure.ExitCode "OSV-prosessin käynnistysvirheen pitää palauttaa tekninen exit 2."
    Assert-True (-not $startFailure.TimedOut) "Käynnistysvirhettä ei saa merkitä aikakatkaisuksi."

    $timeoutResult = & $androidModule {
        param($Context, $ReportPath)

        function Invoke-ManagedProcess {
            return [pscustomobject]@{
                ExitCode = 2
                TimedOut = $true
                StandardOutput = ""
                StandardError = "fixture timeout"
            }
        }

        Invoke-OsvNativeReport `
            -Executable "osv-timeout-fixture.exe" `
            -Arguments @("scan") `
            -WorkingDirectory $Context.Root `
            -ReportPath $ReportPath `
            -Context $Context
    } $context $nativeReportPath
    Assert-Equal 2 $timeoutResult.ExitCode "OSV-aikakatkaisun pitää palauttaa tekninen exit 2."
    Assert-True $timeoutResult.TimedOut "OSV-aikakatkaisumetadatan pitää säilyä."
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        $resolvedTempBase = (Resolve-Path -LiteralPath ([IO.Path]::GetTempPath())).Path
        $resolvedFixture = (Resolve-Path -LiteralPath $tempRoot).Path
        Assert-True ($resolvedFixture.StartsWith($resolvedTempBase, [StringComparison]::OrdinalIgnoreCase)) "Väliaikainen OSV-testihakemisto ei ole temp-hakemiston alla."
        Remove-Item -LiteralPath $resolvedFixture -Recurse -Force
    }
}

Write-Output "OsvExecution.Tests.ps1 OK"
