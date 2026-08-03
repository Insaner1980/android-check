#Requires -Version 5.1

$ErrorActionPreference = "Stop"
$env:ANDROID_CHECK_ALLOW_LEGACY_CONFIG = "1"

$workspaceRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $workspaceRoot "tools\AndroidProjectChecks.psm1"
$wrapperPath = Join-Path $workspaceRoot "tools\InvokeProjectCheck.ps1"
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("android-check-deepsec-consent-" + [guid]::NewGuid().ToString("N"))
$expectedScope = "entire-project-working-tree"
$fixtureSecret = "deepsec-token-" + [guid]::NewGuid().ToString("N")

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
    $reportsRoot = Join-Path $tempRoot "reports"
    $deepSecRoot = Join-Path $tempRoot ".deepsec"
    New-Item -ItemType Directory -Force -Path $reportsRoot, $deepSecRoot, (Join-Path $tempRoot "app") | Out-Null
    Set-Content -LiteralPath (Join-Path $deepSecRoot "package.json") -Encoding utf8 -Value '{"dependencies":{"deepsec":"2.2.9"}}'
    Set-Content -LiteralPath (Join-Path $tempRoot "settings.gradle.kts") -Encoding utf8 -Value 'include(":app")'
    Set-Content -LiteralPath (Join-Path $tempRoot "app\build.gradle.kts") -Encoding utf8 -Value 'plugins { id("com.android.application") }'
    Set-Content -LiteralPath (Join-Path $tempRoot "gradlew.bat") -Encoding ascii -Value '@exit /b 0'

    $context = [pscustomobject]@{
        Root = $tempRoot
        ReportsDir = $reportsRoot
        RunId = "deepsec-consent-fixture"
        Config = [pscustomobject]@{ Name = "deepsec-consent-fixture" }
    }

    function Invoke-DeepSecFixture {
        param(
            [bool]$AllowExternalAI,
            [string]$Provider,
            [string]$DataScope,
            [string]$CostEstimate,
            [string]$RetentionPolicy,
            [int]$FindingCount = 0
        )

        return & $androidModule {
            param(
                $Context,
                [bool]$AllowExternalAI,
                [string]$Provider,
                [string]$DataScope,
                [string]$CostEstimate,
                [string]$RetentionPolicy,
                [string]$FixtureSecret,
                [int]$FindingCount
            )

            function Get-Command {
                param($Name, $CommandType, $ErrorAction)
                $script:DeepSecFixtureToolResolutions++
                $script:DeepSecFixtureCommandType = $CommandType
                return @(
                    [pscustomobject]@{ Source = "pnpm-fixture.cmd" }
                    [pscustomobject]@{ Source = "pnpm-secondary-fixture.cmd" }
                )
            }
            function Get-LockedToolDefinition {
                param([string]$Id)
                return [pscustomobject]@{ version = "2.2.9" }
            }
            function Invoke-ManagedProcess {
                param($Executable, $Arguments, $WorkingDirectory, $Environment, $TimeoutSeconds, $StandardInput)
                $script:DeepSecFixtureNativeCalls++
                $script:DeepSecFixtureExecutable = $Executable
                return [pscustomobject]@{
                    ExitCode = 0
                    TimedOut = $false
                    StandardOutput = if ($FindingCount -gt 0) {
                        "Exported $FindingCount finding(s)"
                    }
                    else {
                        "provider output included token=$FixtureSecret"
                    }
                    StandardError = ""
                }
            }

            $script:DeepSecFixtureNativeCalls = 0
            $script:DeepSecFixtureToolResolutions = 0
            $script:DeepSecFixtureCommandType = $null
            $script:DeepSecFixtureExecutable = $null
            $previousApiKey = [Environment]::GetEnvironmentVariable("OPENAI_API_KEY", "Process")
            [Environment]::SetEnvironmentVariable("OPENAI_API_KEY", $FixtureSecret, "Process")
            try {
                $allOutput = @(
                    Invoke-DeepSecCommand `
                        -Context $Context `
                        -AllowExternalAI:$AllowExternalAI `
                        -Provider $Provider `
                        -ExternalAIDataScope $DataScope `
                        -ExternalAICostEstimate $CostEstimate `
                        -ExternalAIRetentionPolicy $RetentionPolicy `
                        6>&1
                )
            }
            finally {
                [Environment]::SetEnvironmentVariable("OPENAI_API_KEY", $previousApiKey, "Process")
            }

            $result = @(
                $allOutput |
                    Where-Object {
                        $null -ne $_ -and
                        $_.PSObject.Properties.Name -contains "Name" -and
                        [string]$_.Name -eq "deepsec"
                    }
            ) | Select-Object -Last 1
            $reportText = if ($null -ne $result -and (Test-Path -LiteralPath $result.Report -PathType Leaf)) {
                Get-Content -Raw -LiteralPath $result.Report -Encoding utf8
            }
            else {
                ""
            }

            [pscustomobject]@{
                Result = $result
                NativeCalls = $script:DeepSecFixtureNativeCalls
                ToolResolutions = $script:DeepSecFixtureToolResolutions
                ToolCommandType = $script:DeepSecFixtureCommandType
                Executable = $script:DeepSecFixtureExecutable
                LogText = (($allOutput | Out-String) + "`n" + $reportText)
            }
        } $context $AllowExternalAI $Provider $DataScope $CostEstimate $RetentionPolicy $fixtureSecret $FindingCount
    }

    $validProvider = "fixture-provider"
    $validCost = "fixture-maximum-cost-EUR-25"
    $validRetention = "fixture-provider-retention-30-days"
    $blockedCases = @(
        @{
            Name = "approval"
            Allow = $false
            Provider = $validProvider
            Scope = $expectedScope
            Cost = $validCost
            Retention = $validRetention
        },
        @{
            Name = "provider"
            Allow = $true
            Provider = ""
            Scope = $expectedScope
            Cost = $validCost
            Retention = $validRetention
        },
        @{
            Name = "exact data scope"
            Allow = $true
            Provider = $validProvider
            Scope = "project-specific .deepsec configuration"
            Cost = $validCost
            Retention = $validRetention
        },
        @{
            Name = "cost estimate"
            Allow = $true
            Provider = $validProvider
            Scope = $expectedScope
            Cost = ""
            Retention = $validRetention
        },
        @{
            Name = "retention policy"
            Allow = $true
            Provider = $validProvider
            Scope = $expectedScope
            Cost = $validCost
            Retention = ""
        }
    )

    foreach ($case in $blockedCases) {
        $blocked = Invoke-DeepSecFixture `
            -AllowExternalAI $case.Allow `
            -Provider $case.Provider `
            -DataScope $case.Scope `
            -CostEstimate $case.Cost `
            -RetentionPolicy $case.Retention
        Assert-True ($null -ne $blocked.Result) "DeepSecin puuttuvan $($case.Name) -suostumuksen tulos puuttuu."
        Assert-Equal "ERROR" $blocked.Result.State "DeepSecin puuttuva $($case.Name) -suostumus ei estä ajoa."
        Assert-Equal 0 $blocked.ToolResolutions "DeepSec ratkaisi pnpm/node-polun ilman eksplisiittistä $($case.Name) -suostumusta."
        Assert-Equal 0 $blocked.NativeCalls "DeepSec käynnisti provider-polun ilman eksplisiittistä $($case.Name) -suostumusta."
    }

    $approved = Invoke-DeepSecFixture `
        -AllowExternalAI $true `
        -Provider $validProvider `
        -DataScope $expectedScope `
        -CostEstimate $validCost `
        -RetentionPolicy $validRetention
    Assert-True ($null -ne $approved.Result) "Hyväksytyn DeepSec-ajon tulos puuttuu."
    Assert-Equal "CLEAN" $approved.Result.State "Onnistunut hyväksytty DeepSec-mock ei palauttanut CLEAN-tilaa."
    Assert-Equal 0 $approved.Result.ExitCode "Onnistunut hyväksytty DeepSec-mock ei palauttanut exit-koodia 0."
    Assert-Equal 1 $approved.ToolResolutions "Täydellinen DeepSec-suostumus ei ratkaissut pnpm-polkuun täsmälleen kerran."
    Assert-Equal "Application" $approved.ToolCommandType "DeepSec ei vaatinut PNPM-polulta natiivia Application-komentoa."
    Assert-Equal "pnpm-fixture.cmd" $approved.Executable "DeepSec ei valinnut deterministisesti ensimmäistä PNPM-sovellusta."
    Assert-Equal 1 $approved.NativeCalls "Täydellinen DeepSec-suostumus ei käynnistänyt täsmälleen yhtä provider-kutsua."
    Assert-True ($approved.LogText.Contains("External provider: $validProvider")) "DeepSec-loki ei näytä hyväksyttyä provideria."
    Assert-True ($approved.LogText.Contains("Data scope: $expectedScope")) "DeepSec-loki ei näytä hyväksyttyä tarkkaa datan laajuutta."
    Assert-True ($approved.LogText.Contains("Estimated cost: $validCost")) "DeepSec-loki ei näytä hyväksyttyä kustannusarviota."
    Assert-True ($approved.LogText.Contains("Retention policy: $validRetention")) "DeepSec-loki ei näytä hyväksyttyä retention policyä."
    Assert-True (-not $approved.LogText.Contains($fixtureSecret)) "DeepSec-loki tai raportti vuotaa provider-tokenin."

    $approvedWithFindings = Invoke-DeepSecFixture `
        -AllowExternalAI $true `
        -Provider $validProvider `
        -DataScope $expectedScope `
        -CostEstimate $validCost `
        -RetentionPolicy $validRetention `
        -FindingCount 1
    Assert-Equal "FINDINGS" $approvedWithFindings.Result.State "Onnistunut DeepSec-ajo, jossa on aktiivisia löydöksiä, merkittiin virheellisesti puhtaaksi."
    Assert-Equal 1 $approvedWithFindings.Result.ExitCode "Aktiivisia löydöksiä sisältävä DeepSec-ajo ei palauttanut exit-koodia 1."

    $configRoot = Join-Path $tempRoot "config"
    New-Item -ItemType Directory -Force -Path $configRoot | Out-Null
    Set-Content -LiteralPath (Join-Path $configRoot "android-check.json") -Encoding utf8 -Value '{"schemaVersion":1,"projectId":"deepsec-consent-fixture","modules":[]}'
    $previousLegacyConfig = $env:ANDROID_CHECK_ALLOW_LEGACY_CONFIG
    $env:ANDROID_CHECK_ALLOW_LEGACY_CONFIG = $null
    try {
        $plan = Invoke-AndroidProjectCheck `
            -Command "deep-sec" `
            -Root $tempRoot `
            -PlanOnly `
            -AllowExternalAI `
            -Provider $validProvider `
            -ExternalAIDataScope $expectedScope `
            -ExternalAICostEstimate $validCost `
            -ExternalAIRetentionPolicy $validRetention |
                Out-String
    }
    finally {
        $env:ANDROID_CHECK_ALLOW_LEGACY_CONFIG = $previousLegacyConfig
    }
    Assert-True (-not $plan.Contains("CONFIG_INVALID")) "DeepSec riippuu virheellisesti muiden Android-tarkistinten täydellisestä konfiguraatiosta."
    Assert-True ($plan.Contains("deep-sec")) "DeepSec-suunnitelma puuttuu, kun muun Android-check-konfiguraation kenttiä ei ole."

    Assert-True ($plan.Contains("Data scope: $expectedScope")) "DeepSec-suunnitelma ei näytä tarkkaa datan laajuutta."
    Assert-True ($plan.Contains("Estimated cost: $validCost")) "DeepSec-suunnitelma ei näytä kustannusarviota."
    Assert-True ($plan.Contains("Retention policy: $validRetention")) "DeepSec-suunnitelma ei näytä retention policyä."

    $wrapperSource = Get-Content -Raw -LiteralPath $wrapperPath -Encoding utf8
    foreach ($parameterName in @("ExternalAIDataScope", "ExternalAICostEstimate", "ExternalAIRetentionPolicy")) {
        Assert-True ($wrapperSource -match [regex]::Escape("[string]`$$parameterName")) "InvokeProjectCheck.ps1 ei välitä parametria $parameterName."
    }
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        $resolvedTempBase = (Resolve-Path -LiteralPath ([IO.Path]::GetTempPath())).Path
        $resolvedFixture = (Resolve-Path -LiteralPath $tempRoot).Path
        Assert-True ($resolvedFixture.StartsWith($resolvedTempBase, [StringComparison]::OrdinalIgnoreCase)) "Väliaikainen DeepSec-testihakemisto ei ole temp-hakemiston alla."
        Remove-Item -LiteralPath $resolvedFixture -Recurse -Force
    }
}

Write-Output "DeepSecConsent.Tests.ps1 OK"
