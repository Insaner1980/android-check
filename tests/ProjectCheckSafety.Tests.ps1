#Requires -Version 7.0

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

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
        [AllowNull()]$Expected,
        [AllowNull()]$Actual,
        [Parameter(Mandatory)][string]$Message
    )

    if ($Expected -ne $Actual) {
        throw "$Message Expected '$Expected', got '$Actual'."
    }
}

function Assert-Throws {
    param(
        [Parameter(Mandatory)][scriptblock]$Script,
        [Parameter(Mandatory)][string]$ExpectedMessage,
        [Parameter(Mandatory)][string]$Message
    )

    try {
        & $Script
    }
    catch {
        if ($_.Exception.Message -notmatch $ExpectedMessage) {
            throw "$Message Wrong error: $($_.Exception.Message)"
        }
        return
    }
    throw "$Message No error was thrown."
}

$modulePath = Join-Path $PSScriptRoot "..\tools\ProjectCheckSafety.psm1"
if (-not (Test-Path -LiteralPath $modulePath -PathType Leaf)) {
    throw "ProjectCheckSafety-moduuli puuttuu."
}
Import-Module $modulePath -Force -ErrorAction Stop

$temporaryRoot = Join-Path ([IO.Path]::GetTempPath()) "project-check-safety-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Force -Path $temporaryRoot | Out-Null

try {
    $lintStaging = Join-Path $temporaryRoot "reports\.staging\lint-run"
    New-Item -ItemType Directory -Force -Path $lintStaging | Out-Null
    $runStartedAt = [datetimeoffset]::UtcNow.AddSeconds(-1)
    $xmlPath = Join-Path $lintStaging "lint-results-app-debug.xml"
    Set-Content -LiteralPath $xmlPath -Encoding utf8 -Value @'
<?xml version="1.0" encoding="UTF-8"?>
<issues format="6" by="lint 9.3.0">
  <issue id="DataExtractionRules" severity="Warning" message="Data extraction rules are missing">
    <location file="app/src/main/AndroidManifest.xml" line="7" />
  </issue>
</issues>
'@

    $lintResult = Test-AndroidLintArtifacts `
        -ProjectRoot $temporaryRoot `
        -StagingRoot $lintStaging `
        -RunId "lint-run" `
        -RunStartedAt $runStartedAt `
        -GradleExitCode 0 `
        -Artifacts @([pscustomobject]@{ Path = $xmlPath; Module = ":app"; Variant = "debug" }) `
        -RequiredScopes @([pscustomobject]@{ Module = ":app"; Variant = "debug" })

    Assert-Equal "FINDINGS" $lintResult.state "Tuore jäsennettävä XML ei tuottanut löydöstilaa."
    Assert-Equal 1 $lintResult.exitCode "Lint-löydöksen poistumiskoodi on väärä."
    Assert-Equal "DataExtractionRules" $lintResult.findings[0].issueId "XML-löydöstä ei normalisoitu."

    $sarifPath = Join-Path $lintStaging "lint-results-lib-release.sarif"
    Set-Content -LiteralPath $sarifPath -Encoding utf8 -Value @'
{
  "version": "2.1.0",
  "runs": [{
    "tool": { "driver": { "name": "Android Lint" } },
    "results": [{
      "ruleId": "UnsafeBroadcastReceiver",
      "level": "error",
      "message": { "text": "Receiver is exported" },
      "locations": [{
        "physicalLocation": {
          "artifactLocation": { "uri": "lib/src/main/AndroidManifest.xml" },
          "region": { "startLine": 12 }
        }
      }]
    }]
  }]
}
'@
    $sarifResult = Test-AndroidLintArtifacts `
        -ProjectRoot $temporaryRoot `
        -StagingRoot $lintStaging `
        -RunId "lint-run" `
        -RunStartedAt $runStartedAt `
        -GradleExitCode 0 `
        -Artifacts @([pscustomobject]@{ Path = $sarifPath; Module = ":lib"; Variant = "release" }) `
        -RequiredScopes @([pscustomobject]@{ Module = ":lib"; Variant = "release" })
    Assert-Equal "FINDINGS" $sarifResult.state "Tuore jäsennettävä SARIF ei kelvannut."
    Assert-Equal "UnsafeBroadcastReceiver" $sarifResult.findings[0].issueId "SARIF-löydöstä ei normalisoitu."

    [IO.File]::SetLastWriteTimeUtc($xmlPath, $runStartedAt.UtcDateTime.AddSeconds(-1))
    $staleResult = Test-AndroidLintArtifacts `
        -ProjectRoot $temporaryRoot -StagingRoot $lintStaging -RunId "lint-run" `
        -RunStartedAt $runStartedAt -GradleExitCode 0 `
        -Artifacts @([pscustomobject]@{ Path = $xmlPath; Module = ":app"; Variant = "debug" }) `
        -RequiredScopes @([pscustomobject]@{ Module = ":app"; Variant = "debug" })
    Assert-Equal "ERROR" $staleResult.state "Vanhaa lint-raporttia ei hylätty."
    Assert-Equal 2 $staleResult.exitCode "Vanhan lint-raportin koodi ei ole ERROR/2."

    $missingResult = Test-AndroidLintArtifacts `
        -ProjectRoot $temporaryRoot -StagingRoot $lintStaging -RunId "lint-run" `
        -RunStartedAt $runStartedAt -GradleExitCode 0 -Artifacts @() `
        -RequiredScopes @([pscustomobject]@{ Module = ":app"; Variant = "debug" })
    Assert-Equal "ERROR" $missingResult.state "Puuttuva lint-raportti ei ole ERROR."

    $brokenXmlPath = Join-Path $lintStaging "lint-results-app-debug-broken.xml"
    Set-Content -LiteralPath $brokenXmlPath -Encoding utf8 -Value "<issues><issue>"
    $brokenResult = Test-AndroidLintArtifacts `
        -ProjectRoot $temporaryRoot -StagingRoot $lintStaging -RunId "lint-run" `
        -RunStartedAt $runStartedAt -GradleExitCode 0 `
        -Artifacts @([pscustomobject]@{ Path = $brokenXmlPath; Module = ":app"; Variant = "debug" }) `
        -RequiredScopes @([pscustomobject]@{ Module = ":app"; Variant = "debug" })
    Assert-Equal "ERROR" $brokenResult.state "Rikkinäinen lint-XML ei ole ERROR."

    $wrongScopeResult = Test-AndroidLintArtifacts `
        -ProjectRoot $temporaryRoot -StagingRoot $lintStaging -RunId "lint-run" `
        -RunStartedAt $runStartedAt -GradleExitCode 0 `
        -Artifacts @([pscustomobject]@{ Path = $sarifPath; Module = ":wrong"; Variant = "release" }) `
        -RequiredScopes @([pscustomobject]@{ Module = ":lib"; Variant = "release" })
    Assert-Equal "ERROR" $wrongScopeResult.state "Väärän moduulin lint-raporttia ei hylätty."

    $partialScopeResult = Test-AndroidLintArtifacts `
        -ProjectRoot $temporaryRoot -StagingRoot $lintStaging -RunId "lint-run" `
        -RunStartedAt $runStartedAt -GradleExitCode 0 `
        -Artifacts @([pscustomobject]@{ Path = $sarifPath; Module = ":lib"; Variant = "release" }) `
        -RequiredScopes @(
            [pscustomobject]@{ Module = ":app"; Variant = "debug" },
            [pscustomobject]@{ Module = ":lib"; Variant = "release" }
        )
    Assert-Equal "ERROR" $partialScopeResult.state "Osittaista monimoduulitarkastusta ei hylätty."

    $failedGradleResult = Test-AndroidLintArtifacts `
        -ProjectRoot $temporaryRoot -StagingRoot $lintStaging -RunId "lint-run" `
        -RunStartedAt $runStartedAt -GradleExitCode 1 `
        -Artifacts @([pscustomobject]@{ Path = $sarifPath; Module = ":lib"; Variant = "release" }) `
        -RequiredScopes @([pscustomobject]@{ Module = ":lib"; Variant = "release" })
    Assert-Equal "ERROR" $failedGradleResult.state "Epäonnistunut Gradle-ajo muuttui raportilla puhtaaksi."
    Assert-Equal "PROCESS_FAILED" $failedGradleResult.reasonCode "Gradle-virheen syykoodi on väärä."

    $oldTextPath = Join-Path $temporaryRoot "app\build\reports\lint-results-debug.txt"
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $oldTextPath) | Out-Null
    Set-Content -LiteralPath $oldTextPath -Encoding utf8 -Value "old text report"
    $oldTextResult = Test-AndroidLintArtifacts `
        -ProjectRoot $temporaryRoot -StagingRoot $lintStaging -RunId "lint-run" `
        -RunStartedAt $runStartedAt -GradleExitCode 0 -Artifacts @() `
        -RequiredScopes @([pscustomobject]@{ Module = ":app"; Variant = "debug" })
    Assert-Equal "ERROR" $oldTextResult.state "Vanha lint-results-*.txt valittiin vaadituksi artefaktiksi."

    $truffleScript = Join-Path $temporaryRoot "fake-trufflehog.ps1"
    Set-Content -LiteralPath $truffleScript -Encoding utf8 -Value @'
param(
    [ValidateSet("Valid", "Malformed", "ToolError")][string]$Mode = "Valid"
)

if ($Mode -eq "Malformed") {
    [Console]::Out.WriteLine("{not-json:" + $env:FIXTURE_SECRET)
    exit 0
}
if ($Mode -eq "ToolError") {
    [Console]::Error.WriteLine("tool failed safely")
    exit 7
}

$record = [ordered]@{
    DetectorName = "FixtureDetector"
    Raw = $env:FIXTURE_SECRET
    RawV2 = "raw-v2-" + $env:FIXTURE_SECRET
    Redacted = "REDACTED-" + $env:FIXTURE_SECRET
    Verified = $true
    SourceMetadata = @{
        Data = @{
            Filesystem = @{
                file = "app/src/main/kotlin/example/App.kt"
                line = 41
            }
            Git = @{
                commit = "0123456789abcdef"
                file = "app/src/main/kotlin/example/App.kt"
                line = 41
            }
        }
    }
}
$json = $record | ConvertTo-Json -Compress -Depth 20
[Console]::Out.WriteLine($json)
[Console]::Error.WriteLine($json)
exit 183
'@

    $fixtureSecret = "fixture-secret-$([guid]::NewGuid().ToString('N'))"
    $truffleStaging = Join-Path $temporaryRoot "reports\.staging\truffle-run-a"
    New-Item -ItemType Directory -Force -Path $truffleStaging | Out-Null
    $truffleOutput = Invoke-SafeTruffleHogScan `
        -ProjectRoot $temporaryRoot `
        -StagingRoot $truffleStaging `
        -RunId "truffle-run-a" `
        -Executable (Get-Command pwsh.exe).Source `
        -Arguments @("-NoProfile", "-File", $truffleScript, "-Mode", "Valid") `
        -Environment @{ FIXTURE_SECRET = $fixtureSecret } `
        -ToolVersion "3.96.0"
    $truffleResult = @($truffleOutput | Where-Object { $_.PSObject.Properties["state"] })[-1]
    Assert-Equal "FINDINGS" $truffleResult.state "TruffleHogin 183 ei tuottanut FINDINGS-tilaa. $($truffleResult.summary)"
    Assert-Equal 1 $truffleResult.exitCode "TruffleHog-löydöksen exit-koodi on väärä."
    Assert-Equal 2 $truffleResult.findingCount "Stdoutia ja stderriä ei käsitelty samalla sanitoijalla."
    foreach ($finding in $truffleResult.findings) {
        Assert-Equal "FixtureDetector" $finding.detector "Sanitoidusta löydöksestä puuttuu detectori."
        Assert-Equal "app/src/main/kotlin/example/App.kt" $finding.path "Löydöksen polkua ei suhteutettu projektiin."
        Assert-Equal 41 $finding.line "Löydöksen rivinumero on väärä."
        Assert-Equal $true $finding.verified "Löydöksen vahvistustila puuttuu."
        Assert-Equal "0123456789abcdef" $finding.commit "Löydöksen commit puuttuu."
        Assert-True (-not [string]::IsNullOrWhiteSpace($finding.findingId)) "Turvallinen löydöstunniste puuttuu."
        Assert-True ($finding.findingId -ne $fixtureSecret) "Löydöstunniste on salaisuuden arvo."
    }

    $safeJsonPath = Join-Path $truffleStaging "trufflehog.jsonl"
    $safeTextPath = Join-Path $truffleStaging "trufflehog.txt"
    Assert-True (Test-Path -LiteralPath $safeJsonPath -PathType Leaf) "Sanitoitua TruffleHog-JSONL:ää ei kirjoitettu stagingiin."
    Assert-True (Test-Path -LiteralPath $safeTextPath -PathType Leaf) "Sanitoitua TruffleHog-tekstiraporttia ei kirjoitettu stagingiin."
    $safeJson = Get-Content -Raw -LiteralPath $safeJsonPath
    $safeText = Get-Content -Raw -LiteralPath $safeTextPath
    foreach ($forbidden in @($fixtureSecret, "raw-v2-$fixtureSecret", "REDACTED-$fixtureSecret")) {
        Assert-True ($safeJson -notmatch [regex]::Escape($forbidden)) "Raaka TruffleHog-arvo päätyi JSONL-raporttiin."
        Assert-True ($safeText -notmatch [regex]::Escape($forbidden)) "Raaka TruffleHog-arvo päätyi tekstiraporttiin."
        Assert-True (($truffleOutput | Out-String) -notmatch [regex]::Escape($forbidden)) "Raaka TruffleHog-arvo päätyi PowerShell-virtaan."
    }
    $safeRecord = (Get-Content -LiteralPath $safeJsonPath | Select-Object -First 1) | ConvertFrom-Json
    Assert-Equal "detector,findingId,path,line,verified,commit" (($safeRecord.PSObject.Properties.Name) -join ",") "Sanitoidussa JSONL:ssä on ylimääräisiä kenttiä."

    $truffleStagingB = Join-Path $temporaryRoot "reports\.staging\truffle-run-b"
    New-Item -ItemType Directory -Force -Path $truffleStagingB | Out-Null
    $truffleResultB = Invoke-SafeTruffleHogScan `
        -ProjectRoot $temporaryRoot -StagingRoot $truffleStagingB -RunId "truffle-run-b" `
        -Executable (Get-Command pwsh.exe).Source `
        -Arguments @("-NoProfile", "-File", $truffleScript, "-Mode", "Valid") `
        -Environment @{ FIXTURE_SECRET = $fixtureSecret } -ToolVersion "3.96.0"
    Assert-True (
        $truffleResult.findings[0].findingId -ne $truffleResultB.findings[0].findingId
    ) "Saman salaisuuden eri ajot tuottivat deterministisen löydöstunnisteen."

    $malformedStaging = Join-Path $temporaryRoot "reports\.staging\truffle-malformed"
    New-Item -ItemType Directory -Force -Path $malformedStaging | Out-Null
    $malformedOutput = Invoke-SafeTruffleHogScan `
        -ProjectRoot $temporaryRoot -StagingRoot $malformedStaging -RunId "truffle-malformed" `
        -Executable (Get-Command pwsh.exe).Source `
        -Arguments @("-NoProfile", "-File", $truffleScript, "-Mode", "Malformed") `
        -Environment @{ FIXTURE_SECRET = $fixtureSecret } -ToolVersion "3.96.0"
    Assert-Equal "ERROR" $malformedOutput.state "Rikkinäinen TruffleHog-JSONL ei ole ERROR."
    Assert-Equal 2 $malformedOutput.exitCode "Rikkinäisen JSONL:n exit-koodi ei ole 2."
    Assert-True (($malformedOutput | Out-String) -notmatch [regex]::Escape($fixtureSecret)) "Rikkinäinen JSONL paljasti alkuperäisen rivin."

    $toolErrorStaging = Join-Path $temporaryRoot "reports\.staging\truffle-error"
    New-Item -ItemType Directory -Force -Path $toolErrorStaging | Out-Null
    $toolErrorOutput = Invoke-SafeTruffleHogScan `
        -ProjectRoot $temporaryRoot -StagingRoot $toolErrorStaging -RunId "truffle-error" `
        -Executable (Get-Command pwsh.exe).Source `
        -Arguments @("-NoProfile", "-File", $truffleScript, "-Mode", "ToolError") `
        -Environment @{ FIXTURE_SECRET = $fixtureSecret } -ToolVersion "3.96.0"
    Assert-Equal "ERROR" $toolErrorOutput.state "TruffleHogin muu työkaluvika ei ole ERROR."
    Assert-Equal 2 $toolErrorOutput.exitCode "TruffleHogin muun työkaluvian exit-koodi ei ole 2."

    foreach ($file in Get-ChildItem -LiteralPath $temporaryRoot -Recurse -File) {
        $content = Get-Content -Raw -LiteralPath $file.FullName -ErrorAction SilentlyContinue
        Assert-True ($content -notmatch [regex]::Escape($fixtureSecret)) "Testisalaisuus päätyi tiedostoon $($file.FullName)."
        Assert-True ($content -notmatch [regex]::Escape("raw-v2-$fixtureSecret")) "RawV2 päätyi tiedostoon $($file.FullName)."
    }

    $deepSecScript = Join-Path $temporaryRoot "fake-deepsec.ps1"
    Set-Content -LiteralPath $deepSecScript -Encoding utf8 -Value @'
param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Remaining)
$Remaining | ConvertTo-Json -Compress | Set-Content -LiteralPath $env:DEEPSEC_INVOCATION_LOG -Encoding utf8
[Console]::Out.WriteLine("raw source must not be published")
exit 0
'@
    $deepSecLog = Join-Path $temporaryRoot "deepsec-invocation.json"
    $deepSecManifest = [pscustomobject]@{
        sourceScopes = @("app/src/main", "shared/src/commonMain")
        fileTypes = @(".kt", ".kts", ".java", ".xml")
        excludes = @("**/build/**", "**/generated/**")
    }

    $missingApproval = Invoke-SafeDeepSecCheck `
        -ProjectRoot $temporaryRoot -RunId "deepsec-no-approval" `
        -Manifest $deepSecManifest -Provider "openai" `
        -Executable (Get-Command pwsh.exe).Source `
        -Arguments @("-NoProfile", "-File", $deepSecScript) `
        -Environment @{ DEEPSEC_INVOCATION_LOG = $deepSecLog } `
        -ToolVersion "2.2.9"
    Assert-Equal "ERROR" $missingApproval.state "DeepSec ilman hyväksyntää ei ole ERROR."
    Assert-Equal 2 $missingApproval.exitCode "DeepSec ilman hyväksyntää ei ole ERROR/2."
    Assert-Equal "APPROVAL_REQUIRED" $missingApproval.reasonCode "DeepSecin puuttuvan hyväksynnän syykoodi on väärä."
    Assert-True (-not (Test-Path -LiteralPath $deepSecLog)) "DeepSec käynnistyi ilman -AllowExternalAI-lupaa."

    $missingProvider = Invoke-SafeDeepSecCheck `
        -ProjectRoot $temporaryRoot -RunId "deepsec-no-provider" `
        -Manifest $deepSecManifest -AllowExternalAI `
        -Executable (Get-Command pwsh.exe).Source `
        -Arguments @("-NoProfile", "-File", $deepSecScript) `
        -Environment @{ DEEPSEC_INVOCATION_LOG = $deepSecLog } `
        -ToolVersion "2.2.9"
    Assert-Equal "ERROR" $missingProvider.state "DeepSec ilman provideria ei ole ERROR."
    Assert-Equal "PROVIDER_REQUIRED" $missingProvider.reasonCode "DeepSecin puuttuvan providerin syykoodi on väärä."
    Assert-True (-not (Test-Path -LiteralPath $deepSecLog)) "DeepSec käynnistyi ilman provideria."

    $deepSecPlan = Invoke-SafeDeepSecCheck `
        -ProjectRoot $temporaryRoot -RunId "deepsec-plan" `
        -Manifest $deepSecManifest -PlanOnly `
        -Executable (Get-Command pwsh.exe).Source `
        -Arguments @("-NoProfile", "-File", $deepSecScript) `
        -Environment @{ DEEPSEC_INVOCATION_LOG = $deepSecLog } `
        -ToolVersion "2.2.9"
    Assert-Equal $false $deepSecPlan.allowExternalAI "PlanOnly väitti hyväksynnän annetuksi."
    Assert-Equal "<required>" $deepSecPlan.provider "PlanOnly ei näytä provider-vaatimusta."
    Assert-Equal "app/src/main,shared/src/commonMain" ($deepSecPlan.sourceScopes -join ",") "PlanOnlyn lähdekoodilaajuus on väärä."
    Assert-Equal ".kt,.kts,.java,.xml" ($deepSecPlan.fileTypes -join ",") "PlanOnlyn tiedostotyypit puuttuvat."
    Assert-Equal "**/build/**,**/generated/**" ($deepSecPlan.excludes -join ",") "PlanOnlyn poissulut puuttuvat."
    Assert-True ($deepSecPlan.externalConnection -match "external") "PlanOnly ei kerro ulkoisesta yhteydestä."
    Assert-True ($deepSecPlan.costWarning -match "cost") "PlanOnly ei näytä kustannusvaroitusta."
    Assert-True (-not (Test-Path -LiteralPath $deepSecLog)) "DeepSec -PlanOnly käynnisti prosessin."

    $unsupportedProvider = Invoke-SafeDeepSecCheck `
        -ProjectRoot $temporaryRoot -RunId "deepsec-provider-invalid" `
        -Manifest $deepSecManifest -AllowExternalAI -Provider "unsupported" `
        -Executable (Get-Command pwsh.exe).Source `
        -Arguments @("-NoProfile", "-File", $deepSecScript) `
        -Environment @{ DEEPSEC_INVOCATION_LOG = $deepSecLog } `
        -ToolVersion "2.2.9"
    Assert-Equal "ERROR" $unsupportedProvider.state "Tuntematon DeepSec-provider hyväksyttiin."
    Assert-Equal "CONFIG_INVALID" $unsupportedProvider.reasonCode "Tuntemattoman providerin syykoodi on väärä."
    Assert-True (-not (Test-Path -LiteralPath $deepSecLog)) "Tuntematon provider käynnisti DeepSecin."

    $deepSecStaging = Join-Path $temporaryRoot "reports\.staging\deepsec-run"
    New-Item -ItemType Directory -Force -Path $deepSecStaging | Out-Null
    $approvedDeepSec = Invoke-SafeDeepSecCheck `
        -ProjectRoot $temporaryRoot -StagingRoot $deepSecStaging -RunId "deepsec-run" `
        -Manifest $deepSecManifest -AllowExternalAI -Provider "openai" `
        -Executable (Get-Command pwsh.exe).Source `
        -Arguments @("-NoProfile", "-File", $deepSecScript) `
        -Environment @{ DEEPSEC_INVOCATION_LOG = $deepSecLog } `
        -ToolVersion "2.2.9"
    Assert-Equal "CLEAN" $approvedDeepSec.state "Hyväksytty DeepSec-testiprosessi ei onnistunut."
    Assert-True (Test-Path -LiteralPath $deepSecLog -PathType Leaf) "Hyväksytty DeepSec ei käynnistänyt testiprosessia."
    $deepSecArguments = @(Get-Content -Raw -LiteralPath $deepSecLog | ConvertFrom-Json)
    Assert-True ($deepSecArguments -contains "--provider") "DeepSec-prosessille ei välitetty provideria."
    Assert-True ($deepSecArguments -contains "openai") "DeepSec-prosessin provider on väärä."
    Assert-True ($deepSecArguments -contains "app/src/main") "Manifestin app-laajuus puuttuu DeepSec-kutsusta."
    Assert-True ($deepSecArguments -contains "shared/src/commonMain") "Manifestin shared-laajuus puuttuu DeepSec-kutsusta."
    Assert-True ($deepSecArguments -notcontains ".") "DeepSec sai manifestin ulkopuolisen koko projektin laajuuden."
    $deepSecReportPath = Join-Path $deepSecStaging "deepsec.json"
    $deepSecReport = Get-Content -Raw -LiteralPath $deepSecReportPath
    foreach ($requiredValue in @("openai", "2.2.9", "app/src/main", "shared/src/commonMain", "cost")) {
        Assert-True ($deepSecReport -match [regex]::Escape($requiredValue)) "DeepSec-raportista puuttuu turvallinen arvo '$requiredValue'."
    }
    foreach ($forbiddenValue in @("raw source must not be published", "token", "secret")) {
        Assert-True ($deepSecReport -notmatch [regex]::Escape($forbiddenValue)) "DeepSec-raportti sisältää kielletyn arvon '$forbiddenValue'."
    }

    foreach ($command in @("android-check", "security-check", "security-check-full", "ci")) {
        $plan = @(Get-AndroidSafetyCommandPlan -Command $command)
        Assert-True (
            @($plan | Where-Object { [string]$_ -match "DeepSec" }).Count -eq 0
        ) "Komennon '$command' plan sisältää DeepSecin."
    }
}
finally {
    if (Test-Path -LiteralPath $temporaryRoot) {
        Remove-Item -LiteralPath $temporaryRoot -Recurse -Force
    }
}

Write-Output "ProjectCheckSafety.Tests.ps1 OK"
