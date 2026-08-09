#Requires -Version 5.1

$ErrorActionPreference = "Stop"

$workspaceRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $workspaceRoot "tools\AndroidProjectChecks.psm1"
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("android-check-secret-report-" + [guid]::NewGuid().ToString("N"))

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
$fixtureSecret = "semgrep-secret-" + [guid]::NewGuid().ToString("N")

try {
    $reportsRoot = Join-Path $tempRoot "reports"
    $configRoot = Join-Path $tempRoot "config"
    $appRoot = Join-Path $tempRoot "app"
    New-Item -ItemType Directory -Force -Path $reportsRoot, $configRoot, $appRoot | Out-Null
    Set-Content -LiteralPath (Join-Path $tempRoot "settings.gradle.kts") -Encoding utf8 -Value 'include(":app")'
    Set-Content -LiteralPath (Join-Path $tempRoot "gradlew.bat") -Encoding ascii -Value '@exit /b 0'
    Set-Content -LiteralPath (Join-Path $appRoot "build.gradle.kts") -Encoding utf8 -Value 'plugins { id("com.android.application") }'
    Set-Content -LiteralPath (Join-Path $configRoot "android-check.json") -Encoding utf8 -Value '{"schemaVersion":1,"projectId":"secret-report-fixture","modules":[]}'

    $previousLegacyConfig = $env:ANDROID_CHECK_ALLOW_LEGACY_CONFIG
    $env:ANDROID_CHECK_ALLOW_LEGACY_CONFIG = $null
    try {
        $secretPlan = Invoke-AndroidProjectCheck -Command "secret-scan" -Root $tempRoot -PlanOnly 6>&1 | Out-String
    }
    finally {
        $env:ANDROID_CHECK_ALLOW_LEGACY_CONFIG = $previousLegacyConfig
    }
    Assert-True (-not $secretPlan.Contains("CONFIG_INVALID")) "Secret-scan riippuu virheellisesti muiden Android-tarkistinten täydellisestä konfiguraatiosta."
    Assert-True ($secretPlan.Contains("secret-scan")) "Secret-scan-suunnitelma puuttuu, kun muun Android-check-konfiguraation kenttiä ei ole."

    $context = [pscustomobject]@{
        Root = $tempRoot
        ReportsDir = $reportsRoot
        RunId = "semgrep-fixture"
        Config = [pscustomobject]@{ Name = "semgrep-fixture" }
    }

    $supportFiles = & $androidModule {
        param($Context)
        New-SecretScanSupportFiles -Context $Context
    } $context
    foreach ($supportFile in @($supportFiles.GitleaksConfig, $supportFiles.TruffleHogExcludePaths)) {
        $supportFileBytes = [IO.File]::ReadAllBytes($supportFile)
        $hasUtf8Bom =
            $supportFileBytes.Length -ge 3 -and
            $supportFileBytes[0] -eq 0xEF -and
            $supportFileBytes[1] -eq 0xBB -and
            $supportFileBytes[2] -eq 0xBF
        Assert-True (-not $hasUtf8Bom) "Generoitu salaisuusskannauksen tukitiedosto sisältää UTF-8 BOMin: $supportFile"
    }
    $excludePatterns = @(Get-Content -LiteralPath $supportFiles.TruffleHogExcludePaths)
    Assert-True ($excludePatterns -contains '(^|[\\/])reports([\\/]|$)') "Skannerin aiemmat raportit ja staging-polku pitää rajata rekursion estämiseksi."
    Assert-True ($excludePatterns -contains '(^|[\\/])\.gradle([\\/]|$)') "Gradlen generoitu cache- ja työkaludata pitää rajata working tree -secret-scanista."
    Assert-True ($excludePatterns -contains '(^|[\\/])build([\\/]|$)') "Generoidut build-hakemistot pitää rajata working tree -secret-scanista."
    Assert-True ($excludePatterns -contains '(^|[\\/])\.deepsec[\\/]data([\\/]|$)') "DeepSecin generoitu analyysidata pitää rajata working tree -secret-scanista."

    $gitleaksResult = & $androidModule {
        param($Context)

        function Resolve-GitleaksExecutable {
            return "gitleaks-fixture.exe"
        }
        function Invoke-ManagedProcess {
            param($Executable, $Arguments, $WorkingDirectory, $Environment, $TimeoutSeconds, $StandardInput)
            $argumentText = $Arguments -join " "
            if ($argumentText -notmatch '(?:^|\s)--max-archive-depth\s+2(?:\s|$)') {
                throw "Gitleaks-fixture: arkistosyvyys puuttuu."
            }
            if ($argumentText -notmatch '(?:^|\s)--max-decode-depth\s+2(?:\s|$)') {
                throw "Gitleaks-fixture: dekoodaussyvyys puuttuu."
            }
            $reportIndex = [Array]::IndexOf($Arguments, "--report-path")
            if ($reportIndex -lt 0) {
                throw "Gitleaks-fixture: --report-path puuttuu."
            }
            Set-Content -LiteralPath $Arguments[$reportIndex + 1] -Encoding utf8 -Value "[]"
            return [pscustomobject]@{
                ExitCode = 0
                TimedOut = $false
                StandardOutput = ""
                StandardError = ""
            }
        }

        Invoke-GitleaksScan -Context $Context
    } $context
    Assert-Equal "CLEAN" $gitleaksResult.State "Gitleaksin perusteellisen working tree -fixturen pitää valmistua puhtaana."

    $truffleHogResult = & $androidModule {
        param($Context)

        function Resolve-TruffleHogExecutable {
            return "trufflehog-fixture.exe"
        }
        function Invoke-ManagedProcess {
            param($Executable, $Arguments, $WorkingDirectory, $Environment, $TimeoutSeconds, $StandardInput)
            $argumentText = $Arguments -join " "
            if ($argumentText -match '--force-skip-(binaries|archives)') {
                throw "TruffleHog-fixture: binääri- tai arkisto-ohitus on yhä käytössä."
            }
            return [pscustomobject]@{
                ExitCode = 0
                TimedOut = $false
                StandardOutput = ""
                StandardError = ""
            }
        }

        Invoke-TruffleHogScan -Context $Context
    } $context
    Assert-Equal "CLEAN" $truffleHogResult.State "TruffleHogin perusteellisen working tree -fixturen pitää valmistua puhtaana."

    $semgrepResult = & $androidModule {
        param($Context, $FixtureSecret)

        $script:SemgrepSecretFixture = $FixtureSecret
        function Resolve-LockedToolExecutable {
            return "semgrep-fixture.exe"
        }
        function Write-SemgrepFixtureJson {
            param([string[]]$Arguments)

            $outputIndex = [Array]::IndexOf($Arguments, "--output")
            if ($outputIndex -lt 0) {
                throw "fixture --output missing"
            }
            $outputPath = $Arguments[$outputIndex + 1]
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $outputPath) | Out-Null
            $fixture = [ordered]@{
                results = @(
                    [ordered]@{
                        check_id = "fixture.secret"
                        path = (Join-Path $Context.Root "app\src\main\Secret.kt")
                        start = @{ line = 7; col = 1 }
                        end = @{ line = 7; col = 40 }
                        extra = @{
                            message = "Leaked $script:SemgrepSecretFixture"
                            lines = "val token = `"$script:SemgrepSecretFixture`""
                            metavars = @{
                                '$SECRET' = @{ abstract_content = $script:SemgrepSecretFixture }
                            }
                        }
                    }
                )
                errors = @()
            }
            Set-Content -LiteralPath $outputPath -Encoding utf8 -Value ($fixture | ConvertTo-Json -Depth 10)
        }
        function Invoke-NativeReport {
            param($Executable, $Arguments, $WorkingDirectory, $ReportPath, $Title, $Context)
            Write-SemgrepFixtureJson -Arguments $Arguments
            Set-Content -LiteralPath $ReportPath -Encoding utf8 -Value "fixture"
            return 1
        }
        function Invoke-ManagedProcess {
            param($Executable, $Arguments, $WorkingDirectory, $Environment, $TimeoutSeconds, $StandardInput)
            $argumentText = $Arguments -join " "
            if ($argumentText -notmatch '(?:^|\s)--no-git-ignore(?:\s|$)') {
                throw "Semgrep-fixture: --no-git-ignore puuttuu."
            }
            foreach ($requiredExclude in @(".gradle", "build", "reports", ".deepsec/data", ".superpowers", "gradle/verification-metadata.xml")) {
                if ($argumentText -notmatch "--exclude\s+$([regex]::Escape($requiredExclude))(?:\s|$)") {
                    throw "Semgrep-fixture: generoitu polku '$requiredExclude' ei ole rajattu pois."
                }
            }
            Write-SemgrepFixtureJson -Arguments $Arguments
            return [pscustomobject]@{
                ExitCode = 1
                TimedOut = $false
                StandardOutput = ""
                StandardError = ""
            }
        }

        Invoke-SemgrepScan `
            -Context $Context `
            -Name "semgrep secrets" `
            -ConfigArgs @("p/secrets") `
            -ReportName "semgrep-secrets.txt" `
            -JsonReportName "semgrep-secrets.json" `
            -ComprehensiveSecretScope
    } $context $fixtureSecret

    Assert-Equal "FINDINGS" $semgrepResult.State "Semgrep-löydöksen semanttinen tila pitää säilyttää sanitoinnin jälkeen."
    Assert-Equal 1 $semgrepResult.ExitCode "Semgrep-löydöksen semanttisen exit-koodin pitää olla 1."
    $publishedText = @(
        Get-ChildItem -LiteralPath $tempRoot -Recurse -File |
            ForEach-Object { Get-Content -Raw -LiteralPath $_.FullName -ErrorAction Stop }
    ) -join "`n"
    Assert-True (-not $publishedText.Contains($fixtureSecret)) "Semgrep-raportit eivät saa sisältää raakaa löydösarvoa, extra.lines-dataa tai metavaria."
    $safeJson = Get-Content -Raw -LiteralPath (Join-Path $reportsRoot "semgrep-secrets.json") | ConvertFrom-Json
    Assert-Equal 1 @($safeJson.results).Count "Sanitoidusta Semgrep-JSONista puuttuu löydöksen turvallinen metadata."
    Assert-Equal "fixture.secret" $safeJson.results[0].ruleId "Sanitoitu Semgrep-JSON ei säilytä sääntötunnusta."
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        $resolvedTempBase = (Resolve-Path -LiteralPath ([IO.Path]::GetTempPath())).Path
        $resolvedFixture = (Resolve-Path -LiteralPath $tempRoot).Path
        Assert-True ($resolvedFixture.StartsWith($resolvedTempBase, [StringComparison]::OrdinalIgnoreCase)) "Väliaikainen Semgrep-testihakemisto ei ole temp-hakemiston alla."
        Remove-Item -LiteralPath $resolvedFixture -Recurse -Force
    }
}

Write-Output "SecretReportSafety.Tests.ps1 OK"
