#Requires -Version 5.1

$ErrorActionPreference = "Stop"

$workspaceRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $workspaceRoot "tools\AndroidProjectChecks.psm1"
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("android-check-json-schema-" + [guid]::NewGuid().ToString("N"))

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
$fixtureSecret = "gitleaks-secret-" + [guid]::NewGuid().ToString("N")

try {
    New-Item -ItemType Directory -Force -Path $tempRoot | Out-Null

    $gitleaksCases = @(
        [pscustomobject]@{ Mode = "missing"; ExpectedState = "ERROR"; ExpectedExit = 2 },
        [pscustomobject]@{ Mode = "malformed"; ExpectedState = "ERROR"; ExpectedExit = 2 },
        [pscustomobject]@{ Mode = "inconsistent"; ExpectedState = "ERROR"; ExpectedExit = 2 },
        [pscustomobject]@{ Mode = "findings"; ExpectedState = "FINDINGS"; ExpectedExit = 1 },
        [pscustomobject]@{ Mode = "clean"; ExpectedState = "CLEAN"; ExpectedExit = 0 }
    )
    foreach ($case in $gitleaksCases) {
        $caseRoot = Join-Path $tempRoot ("gitleaks-" + $case.Mode)
        $reportsRoot = Join-Path $caseRoot "reports"
        New-Item -ItemType Directory -Force -Path $reportsRoot | Out-Null
        $context = [pscustomobject]@{
            Root = $caseRoot
            ReportsDir = $reportsRoot
            RunId = "gitleaks-$($case.Mode)"
            Config = [pscustomobject]@{ Name = "gitleaks-fixture" }
        }

        $result = & $androidModule {
            param($Context, $Mode, $FixtureSecret)

            $script:GitleaksFixtureMode = $Mode
            $script:GitleaksFixtureSecret = $FixtureSecret
            function Resolve-GitleaksExecutable {
                return "gitleaks-fixture.exe"
            }
            function Invoke-ManagedProcess {
                param($Executable, $Arguments, $WorkingDirectory, $Environment, $TimeoutSeconds, $StandardInput)

                $reportPathIndex = [Array]::IndexOf($Arguments, "--report-path")
                if ($reportPathIndex -lt 0) {
                    throw "fixture --report-path missing"
                }
                $rawPath = $Arguments[$reportPathIndex + 1]
                $finding = [ordered]@{
                    RuleID = "fixture-rule"
                    Description = "fixture"
                    File = "app/src/main/Fixture.kt"
                    StartLine = 7
                    EndLine = 7
                    Commit = ""
                    Secret = $script:GitleaksFixtureSecret
                    Match = "token=$($script:GitleaksFixtureSecret)"
                }
                switch ($script:GitleaksFixtureMode) {
                    "missing" {
                        $nativeExit = 0
                    }
                    "malformed" {
                        Set-Content -LiteralPath $rawPath -Encoding utf8 -Value "{"
                        $nativeExit = 0
                    }
                    "inconsistent" {
                        Set-Content -LiteralPath $rawPath -Encoding utf8 -Value (ConvertTo-Json -InputObject @($finding) -Depth 6)
                        $nativeExit = 0
                    }
                    "findings" {
                        Set-Content -LiteralPath $rawPath -Encoding utf8 -Value (ConvertTo-Json -InputObject @($finding) -Depth 6)
                        $nativeExit = 1
                    }
                    "clean" {
                        Set-Content -LiteralPath $rawPath -Encoding utf8 -Value "[]"
                        $nativeExit = 0
                    }
                    default {
                        throw "unknown fixture mode"
                    }
                }
                return [pscustomobject]@{
                    ExitCode = $nativeExit
                    TimedOut = $false
                    StandardOutput = ""
                    StandardError = ""
                }
            }

            Invoke-GitleaksScan -Context $Context
        } $context $case.Mode $fixtureSecret

        Assert-Equal $case.ExpectedState $result.State "Gitleaks-tilan skeemavalidointi epäonnistui tilassa $($case.Mode)."
        Assert-Equal $case.ExpectedExit $result.ExitCode "Gitleaks-exit epäonnistui tilassa $($case.Mode)."
        $publishedJsonPath = Join-Path $reportsRoot "gitleaks.json"
        Assert-True (Test-Path -LiteralPath $publishedJsonPath -PathType Leaf) "Gitleaks ei julkaissut turvallista JSON-yhteensopivuusraporttia tilassa $($case.Mode)."
        $publishedText = @(
            Get-ChildItem -LiteralPath $caseRoot -Recurse -File |
                ForEach-Object { Get-Content -Raw -LiteralPath $_.FullName -ErrorAction Stop }
        ) -join "`n"
        Assert-True (-not $publishedText.Contains($fixtureSecret)) "Gitleaks jätti raakasalaisuuden julkaistuun tai väliaikaiseen raporttiin tilassa $($case.Mode)."
    }

    $owaspCases = @(
        [pscustomobject]@{ Name = "empty"; Json = '{"dependencies":[]}'; Valid = $false },
        [pscustomobject]@{ Name = "finding"; Json = '{"dependencies":[{"fileName":"fixture.jar","packages":[{"id":"pkg:maven/fixture@1"}],"vulnerabilities":[{"name":"CVE-FIXTURE"}]}]}'; Valid = $true },
        [pscustomobject]@{ Name = "missing-dependencies"; Json = '{"unexpected":"schema"}'; Valid = $false },
        [pscustomobject]@{ Name = "null-dependencies"; Json = '{"dependencies":null}'; Valid = $false },
        [pscustomobject]@{ Name = "object-dependencies"; Json = '{"dependencies":{}}'; Valid = $false },
        [pscustomobject]@{ Name = "array-envelope"; Json = '[]'; Valid = $false },
        [pscustomobject]@{ Name = "null-dependency"; Json = '{"dependencies":[null]}'; Valid = $false }
    )
    foreach ($case in $owaspCases) {
        $valid = & $androidModule {
            param($Json)
            try {
                $data = $Json | ConvertFrom-Json -ErrorAction Stop
                Assert-OwaspDependencyReportSchema -Data $data
                $true
            }
            catch {
                $false
            }
        } $case.Json
        Assert-Equal $case.Valid $valid "OWASP-skeeman validointi epäonnistui tilassa $($case.Name)."
    }

    $mobSfCases = @(
        [pscustomobject]@{
            Name = "clean"
            Json = '{"mobsfscan_version":"0.4.5","results":{},"errors":[]}'
            Valid = $true
            Findings = 0
        },
        [pscustomobject]@{
            Name = "finding"
            Json = '{"mobsfscan_version":"0.4.5","results":{"android_fixture":{"files":[{"file_path":"app/src/main/Fixture.kt","line_number":7}]}},"errors":[]}'
            Valid = $true
            Findings = 1
        },
        [pscustomobject]@{
            Name = "informational-metadata-only"
            Json = '{"mobsfscan_version":"0.4.5","results":{"android_certificate_transparency":{"metadata":{"severity":"INFO"}}},"errors":[]}'
            Valid = $true
            Findings = 0
            Advisories = 1
        },
        [pscustomobject]@{
            Name = "null-results"
            Json = '{"mobsfscan_version":"0.4.5","results":null,"errors":[]}'
            Valid = $false
            Findings = 0
        },
        [pscustomobject]@{
            Name = "missing-version"
            Json = '{"results":{},"errors":[]}'
            Valid = $false
            Findings = 0
        },
        [pscustomobject]@{
            Name = "wrong-errors"
            Json = '{"mobsfscan_version":"0.4.5","results":{},"errors":"none"}'
            Valid = $false
            Findings = 0
        },
        [pscustomobject]@{
            Name = "malformed-result"
            Json = '{"mobsfscan_version":"0.4.5","results":{"android_fixture":{"files":[]}},"errors":[]}'
            Valid = $false
            Findings = 0
        }
    )
    foreach ($case in $mobSfCases) {
        $jsonPath = Join-Path $tempRoot ("mobsf-" + $case.Name + ".json")
        Set-Content -LiteralPath $jsonPath -Encoding utf8 -Value $case.Json
        $summary = & $androidModule {
            param($JsonPath, $Root)
            Get-MobSfJsonSummary -JsonPath $JsonPath -Root $Root
        } $jsonPath $tempRoot

        Assert-Equal $case.Valid $summary.Valid "MobSF-skeeman validointi epäonnistui tilassa $($case.Name)."
        Assert-Equal $case.Findings $summary.FindingCount "MobSF-löydösmäärä epäonnistui tilassa $($case.Name)."
        if ($case.PSObject.Properties.Name -contains "Advisories") {
            Assert-Equal $case.Advisories $summary.AdvisoryCount "MobSF INFO -ryhmän advisory-määrä epäonnistui tilassa $($case.Name)."
        }
    }

    $summaryContext = [pscustomobject]@{
        Root = $tempRoot
        ReportsDir = $tempRoot
        Config = [pscustomobject]@{ Name = "summary-fixture" }
    }
    $mobSfResult = [pscustomobject]@{
        Name = "mobsfscan"
        State = "CLEAN"
        Required = $true
        AdvisoryCount = 5
        Detail = ""
        Report = Join-Path $tempRoot "mobsfscan.txt"
    }
    $osvResult = [pscustomobject]@{
        Name = "osv-scanner"
        State = "CLEAN"
        Required = $true
        AdvisoryCount = 1
        Detail = ""
        Report = Join-Path $tempRoot "osv-scanner.txt"
    }

    $summaryOutput = & $androidModule {
        param($Context, $Results)
        Write-CheckSummary -Context $Context -Command "android-check" -Results $Results
    } $summaryContext @($mobSfResult, $osvResult) 6>&1

    $summaryText = @($summaryOutput | ForEach-Object { [string]$_ }) -join "`n"
    Assert-True ($summaryText -match 'mobsfscan: CLEAN \(5 informational advisories\)') "MobSF INFO -ryhmät pitää näyttää informatiivisina, ei varoituksina."
    Assert-True ($summaryText -match 'osv-scanner: WARNINGS \(1\)') "Muiden työkalujen advisory-poikkeusten pitää säilyä varoituksina."
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        $resolvedTempBase = (Resolve-Path -LiteralPath ([IO.Path]::GetTempPath())).Path
        $resolvedFixture = (Resolve-Path -LiteralPath $tempRoot).Path
        Assert-True ($resolvedFixture.StartsWith($resolvedTempBase, [StringComparison]::OrdinalIgnoreCase)) "Väliaikainen JSON-skeematestihakemisto ei ole temp-hakemiston alla."
        Remove-Item -LiteralPath $resolvedFixture -Recurse -Force
    }
}

Write-Output "JsonSchemaSafety.Tests.ps1 OK"
