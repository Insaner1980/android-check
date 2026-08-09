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
    "invocations": [{ "executionSuccessful": true }],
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

    $incompleteXmlPath = Join-Path $lintStaging "lint-results-app-debug-incomplete.xml"
    Set-Content -LiteralPath $incompleteXmlPath -Encoding utf8 -Value '<issues format="6"></issues>'
    $incompleteXmlResult = Test-AndroidLintArtifacts `
        -ProjectRoot $temporaryRoot -StagingRoot $lintStaging -RunId "lint-run" `
        -RunStartedAt $runStartedAt -GradleExitCode 0 `
        -Artifacts @([pscustomobject]@{ Path = $incompleteXmlPath; Module = ":app"; Variant = "debug" }) `
        -RequiredScopes @([pscustomobject]@{ Module = ":app"; Variant = "debug" })
    Assert-Equal "ERROR" $incompleteXmlResult.state "Tuottajatiedoton vajaa lint-XML hyväksyttiin."

    $incompleteSarifPath = Join-Path $lintStaging "lint-results-app-debug-incomplete.sarif"
    Set-Content -LiteralPath $incompleteSarifPath -Encoding utf8 -Value '{"version":"2.1.0","runs":[{"results":[]}]}'
    $incompleteSarifResult = Test-AndroidLintArtifacts `
        -ProjectRoot $temporaryRoot -StagingRoot $lintStaging -RunId "lint-run" `
        -RunStartedAt $runStartedAt -GradleExitCode 0 `
        -Artifacts @([pscustomobject]@{ Path = $incompleteSarifPath; Module = ":app"; Variant = "debug" }) `
        -RequiredScopes @([pscustomobject]@{ Module = ":app"; Variant = "debug" })
    Assert-Equal "ERROR" $incompleteSarifResult.state "Vajaa runs/results-SARIF hyväksyttiin."

    $foreignSarifPath = Join-Path $lintStaging "lint-results-app-debug-foreign.sarif"
    Set-Content -LiteralPath $foreignSarifPath -Encoding utf8 -Value '{"version":"2.1.0","runs":[{"tool":{"driver":{"name":"Other Scanner"}},"invocations":[{"executionSuccessful":true}],"results":[]}]}'
    $foreignSarifResult = Test-AndroidLintArtifacts `
        -ProjectRoot $temporaryRoot -StagingRoot $lintStaging -RunId "lint-run" `
        -RunStartedAt $runStartedAt -GradleExitCode 0 `
        -Artifacts @([pscustomobject]@{ Path = $foreignSarifPath; Module = ":app"; Variant = "debug" }) `
        -RequiredScopes @([pscustomobject]@{ Module = ":app"; Variant = "debug" })
    Assert-Equal "ERROR" $foreignSarifResult.state "Muun työkalun SARIF hyväksyttiin Android Lint -tulokseksi."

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
    [ValidateSet("Valid", "Malformed", "ToolError", "CrossField", "KindEcho", "KeyEcho")][string]$Mode = "Valid"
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
if ($Mode -eq "CrossField") {
    $record.DetectorName = $env:FIXTURE_SECRET
    $record.SourceMetadata.Data.Filesystem.file = $env:FIXTURE_SECRET
    $record.SourceMetadata.Data.Git.file = $env:FIXTURE_SECRET
    $record.SourceMetadata.Data.Git.commit = $env:FIXTURE_SECRET
    $record.SourceMetadata.Data["MetadataEcho"] = $env:FIXTURE_SECRET
}
if ($Mode -eq "KindEcho") {
    $record.SourceMetadata.Data.Git.kind = $env:FIXTURE_SECRET
}
if ($Mode -eq "KeyEcho") {
    $record.SourceMetadata.Data.Git.key = $env:FIXTURE_SECRET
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
    Assert-Equal "tool,ruleId,detector,findingId,path,key,kind,line,verified,commit" (($safeRecord.PSObject.Properties.Name) -join ",") "Sanitoidussa JSONL:ssä on ylimääräisiä kenttiä."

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

    $crossFieldStaging = Join-Path $temporaryRoot "reports\.staging\truffle-cross-field"
    New-Item -ItemType Directory -Force -Path $crossFieldStaging | Out-Null
    $crossFieldOutput = Invoke-SafeTruffleHogScan `
        -ProjectRoot $temporaryRoot -StagingRoot $crossFieldStaging -RunId "truffle-cross-field" `
        -Executable (Get-Command pwsh.exe).Source `
        -Arguments @("-NoProfile", "-File", $truffleScript, "-Mode", "CrossField") `
        -Environment @{ FIXTURE_SECRET = $fixtureSecret } -ToolVersion "3.96.0"
    Assert-Equal "ERROR" $crossFieldOutput.state "Ristikkäiskenttiin kopioitu Raw-salaisuus hyväksyttiin."
    Assert-Equal 2 $crossFieldOutput.exitCode "Ristikkäiskenttävuoto ei palauttanut ERROR/2:ta."
    Assert-True (($crossFieldOutput | Out-String) -notmatch [regex]::Escape($fixtureSecret)) "Ristikkäiskenttävuoto näkyy tulosobjektissa."
    foreach ($file in Get-ChildItem -LiteralPath $crossFieldStaging -Recurse -File -ErrorAction SilentlyContinue) {
        Assert-True (
            (Get-Content -Raw -LiteralPath $file.FullName) -notmatch [regex]::Escape($fixtureSecret)
        ) "Ristikkäiskenttävuoto päätyi tiedostoon $($file.FullName)."
    }

    foreach ($serializedFieldMode in @("KindEcho", "KeyEcho")) {
        $serializedFieldStaging = Join-Path $temporaryRoot "reports\.staging\truffle-$($serializedFieldMode.ToLowerInvariant())"
        New-Item -ItemType Directory -Force -Path $serializedFieldStaging | Out-Null
        $serializedFieldOutput = Invoke-SafeTruffleHogScan `
            -ProjectRoot $temporaryRoot `
            -StagingRoot $serializedFieldStaging `
            -RunId "truffle-$($serializedFieldMode.ToLowerInvariant())" `
            -Executable (Get-Command pwsh.exe).Source `
            -Arguments @("-NoProfile", "-File", $truffleScript, "-Mode", $serializedFieldMode) `
            -Environment @{ FIXTURE_SECRET = $fixtureSecret } `
            -ToolVersion "3.96.0"
        Assert-Equal "ERROR" $serializedFieldOutput.state "Raw-salaisuus hyväksyttiin serialisoituun $serializedFieldMode-kenttään."
        Assert-Equal 2 $serializedFieldOutput.exitCode "Serialisoitu $serializedFieldMode-vuoto ei palauttanut ERROR/2:ta."
        Assert-True (
            ($serializedFieldOutput | ConvertTo-Json -Depth 20) -notmatch [regex]::Escape($fixtureSecret)
        ) "Serialisoitu $serializedFieldMode-vuoto näkyy tulosobjektissa."
        foreach ($file in Get-ChildItem -LiteralPath $serializedFieldStaging -Recurse -File -ErrorAction SilentlyContinue) {
            Assert-True (
                (Get-Content -Raw -LiteralPath $file.FullName) -notmatch [regex]::Escape($fixtureSecret)
            ) "Serialisoitu $serializedFieldMode-vuoto päätyi tiedostoon $($file.FullName)."
        }
    }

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

    $secretExcludePatterns = @(Get-SafeSecretScanExcludePatterns)
    Assert-True (
        @($secretExcludePatterns | Where-Object { $_ -match "debug[.]credentials[.]properties" }).Count -eq 0
    ) "debug.credentials.properties on edelleen kokonaan salaisuustarkastuksen ulkopuolella."
    Assert-True (
        @($secretExcludePatterns | Where-Object { $_ -match "google-services[.]json" }).Count -eq 0
    ) "app/google-services.json on edelleen kokonaan salaisuustarkastuksen ulkopuolella."

    $validFirebaseExceptions = [pscustomobject]@{
        schemaVersion = 1
        exceptions = @(
            [pscustomobject]@{
                tool = "secret-scan"
                ruleId = "firebase.public-identifier"
                selector = [pscustomobject]@{ type = "key"; value = "client.project_info.project_id" }
                justification = "Firebase project id is a public application identifier."
                owner = "security"
                addedDate = "2026-07-01"
                expiryDate = "2026-12-31"
                trackingUrl = "https://example.invalid/security/1"
            }
        )
    }
    $publicFirebaseFinding = [pscustomobject]@{
        path = "app/google-services.json"
        key = "client.project_info.project_id"
        kind = "PublicFirebaseIdentifier"
    }
    Assert-Equal $true (
        Test-SecretFindingAllowed -Finding $publicFirebaseFinding `
            -Exceptions $validFirebaseExceptions -AsOf ([dateonly]"2026-07-27")
    ) "Validoitua Firebase-julkista tunnistetta ei sallittu."

    $expiredFirebaseExceptions = $validFirebaseExceptions | ConvertTo-Json -Depth 20 | ConvertFrom-Json
    $expiredFirebaseExceptions.exceptions[0].expiryDate = "2026-07-26"
    Assert-Equal $false (
        Test-SecretFindingAllowed -Finding $publicFirebaseFinding `
            -Exceptions $expiredFirebaseExceptions -AsOf ([dateonly]"2026-07-27")
    ) "Vanhentunut Firebase-poikkeus sallittiin."

    foreach ($kind in @("PrivateKey", "ClientSecret", "ServiceAccount")) {
        $privateFinding = [pscustomobject]@{
            path = "app/google-services.json"
            key = "client.project_info.project_id"
            kind = $kind
        }
        Assert-Equal $false (
            Test-SecretFindingAllowed -Finding $privateFinding `
                -Exceptions $validFirebaseExceptions -AsOf ([dateonly]"2026-07-27")
        ) "Salainen sisältö '$kind' sallittiin Firebase-poikkeuksella."
    }

    $worktreePlan = Get-SecretScanPlan
    Assert-Equal "worktree" $worktreePlan.scope "Oletus-ss ei rajaudu työpuuhun."
    Assert-Equal $false $worktreePlan.history "Oletus-ss skannaa Git-historiaa."
    Assert-True ([string]::IsNullOrWhiteSpace($worktreePlan.commitRange)) "Oletus-ss raportoi commit-alueen."

    $historyPlan = Get-SecretScanPlan -History -CommitRange "main..HEAD"
    Assert-Equal "git-history" $historyPlan.scope "ss -History ei valinnut Git-historiaa."
    Assert-Equal $true $historyPlan.history "ss -History ei raportoi historiatilaa."
    Assert-Equal "main..HEAD" $historyPlan.commitRange "ss -History ei raportoi tarkastettua commit-aluetta."

    New-Item -ItemType Directory -Force -Path (Join-Path $temporaryRoot "app\src\main") | Out-Null
    Set-Content -LiteralPath (Join-Path $temporaryRoot "settings.gradle.kts") -Encoding utf8 -Value 'include(":app")'
    Set-Content -LiteralPath (Join-Path $temporaryRoot "app\build.gradle.kts") -Encoding utf8 -Value 'plugins { id("com.android.application") }'
    Set-Content -LiteralPath (Join-Path $temporaryRoot "gradlew.bat") -Encoding ascii -Value "@exit /b 0"
    New-Item -ItemType Directory -Force -Path (Join-Path $temporaryRoot "gradle") | Out-Null
    Set-Content -LiteralPath (Join-Path $temporaryRoot "gradle\verification-metadata.xml") -Encoding utf8 -Value '<verification-metadata />'
    $configurationDirectory = Join-Path $temporaryRoot "config"
    New-Item -ItemType Directory -Force -Path $configurationDirectory | Out-Null
    Set-Content -LiteralPath (Join-Path $configurationDirectory "check-exceptions.json") -Encoding utf8 -Value '{"schemaVersion":1,"exceptions":[]}'
    Set-Content -LiteralPath (Join-Path $configurationDirectory "semgrep.yml") -Encoding utf8 -Value 'rules: []'
    Set-Content -LiteralPath (Join-Path $configurationDirectory "android-check.json") -Encoding utf8 -Value @'
{
  "schemaVersion": 1,
  "exceptionsFile": "config/check-exceptions.json",
  "projectId": "project-check-safety-fixture",
  "modules": [
    { "path": ":app", "relativePath": "app", "kind": "android-application", "required": true, "variants": ["debug"], "sourceSets": ["main"] }
  ],
  "buildTasks": [":app:assembleDebug"],
  "testTasks": [":app:testDebugUnitTest"],
  "includedBuilds": [],
  "checks": {
    "ktlintTasks": [":app:ktlintCheck"],
    "detektTasks": [":app:detekt"],
    "lintTasks": [":app:lintDebug"],
    "stabilityTasks": [],
    "dependencyConfigurations": ["debugRuntimeClasspath"],
    "dependencyCheckTasks": [":app:dependencyCheckAggregate"],
    "semgrepConfig": "config/semgrep.yml"
  }
}
'@
    $entryPoint = Join-Path $PSScriptRoot "..\tools\InvokeProjectCheck.ps1"

    foreach ($entryPlanCase in @(
        [pscustomobject]@{ Command = "android-check"; Extra = @() },
        [pscustomobject]@{ Command = "security-check"; Extra = @("-Full") }
    )) {
        $entryPlanOutput = & (Get-Command pwsh.exe).Source -NoProfile -File $entryPoint `
            -ProjectCheckCommand $entryPlanCase.Command -Root $temporaryRoot -PlanOnly @($entryPlanCase.Extra) 2>&1
        Assert-Equal 0 $LASTEXITCODE "Julkisen entrypointin plan epäonnistui. Output: $($entryPlanOutput | Out-String)"
        $entryPlanText = $entryPlanOutput | Out-String
        Assert-True (
            $entryPlanText -match "DeepSec.*(?:not included|never included)"
        ) "Julkisen komennon '$($entryPlanCase.Command)' plan ei kerro DeepSec-poissulusta."
        Assert-True (
            $entryPlanText -notmatch "AllowExternalAI|Provider:|Data scope:|Estimated cost:|Retention policy:"
        ) "Julkisen komennon '$($entryPlanCase.Command)' plan sisältää DeepSec-ajon parametreja."
    }

    $entryDeepSecPlan = & (Get-Command pwsh.exe).Source -NoProfile -File $entryPoint `
        -ProjectCheckCommand "deep-sec" -Root $temporaryRoot -PlanOnly 2>&1
    Assert-Equal 0 $LASTEXITCODE "Julkisen ds -PlanOnly epäonnistui."
    foreach ($planText in @("AllowExternalAI", "Provider", "ExternalAIDataScope", "entire-project-working-tree", "ExternalAICostEstimate", "ExternalAIRetentionPolicy")) {
        Assert-True (
            ($entryDeepSecPlan | Out-String) -match [regex]::Escape($planText)
        ) "Julkisen ds -PlanOnly -tulosteesta puuttuu '$planText'."
    }

    $entryDeepSecRun = & (Get-Command pwsh.exe).Source -NoProfile -File $entryPoint `
        -ProjectCheckCommand "deep-sec" -Root $temporaryRoot -Provider "openai" 2>&1
    Assert-Equal 2 $LASTEXITCODE "Julkinen ds ilman -AllowExternalAI-lupaa ei palauttanut ERROR/2:ta."
    Assert-True (
        ($entryDeepSecRun | Out-String) -match "APPROVAL|AllowExternalAI"
    ) "Julkinen ds ilman lupaa ei kertonut puuttuvasta hyväksynnästä."

    $entryHistoryPlan = & (Get-Command pwsh.exe).Source -NoProfile -File $entryPoint `
        -ProjectCheckCommand "secret-scan" -Root $temporaryRoot -PlanOnly `
        -History -CommitRange "main..HEAD" 2>&1
    Assert-Equal 0 $LASTEXITCODE "Julkisen ss -History -PlanOnly epäonnistui."
    Assert-True (($entryHistoryPlan | Out-String) -match "Git history|reachable Git refs") "Julkisen ss-suunnitelman kattava Git-historialaajuus puuttuu."

    $validFirebaseExceptions |
        ConvertTo-Json -Depth 20 |
        Set-Content -LiteralPath (Join-Path $configurationDirectory "check-exceptions.json") -Encoding utf8
    $allowedFixtureRaw = "allowed-firebase-value-$([guid]::NewGuid().ToString('N'))"
    $gitleaksFixturePath = Join-Path $temporaryRoot "gitleaks-fixture.json"
    $cleanGitleaksFixturePath = Join-Path $temporaryRoot "gitleaks-clean-fixture.json"
    Set-Content -LiteralPath $cleanGitleaksFixturePath -Encoding utf8 -Value '[]'
    @(
        [pscustomobject]@{ RuleID = "firebase.public-identifier"; File = "app/google-services.json"; StartLine = 1; Kind = "PublicFirebaseIdentifier"; Key = "client.project_info.project_id"; Secret = $allowedFixtureRaw }
        [pscustomobject]@{ RuleID = "private-key"; File = "app/google-services.json"; StartLine = 2; Kind = "PrivateKey"; Key = "client.project_info.project_id" }
        [pscustomobject]@{ RuleID = "client-secret"; File = "app/google-services.json"; StartLine = 3; Kind = "ClientSecret"; Key = "client.project_info.project_id" }
        [pscustomobject]@{ RuleID = "service-account"; File = "app/google-services.json"; StartLine = 4; Kind = "ServiceAccount"; Key = "client.project_info.project_id" }
    ) | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $gitleaksFixturePath -Encoding utf8
    $semgrepFixturePath = Join-Path $temporaryRoot "semgrep-fixture.json"
    $cleanSemgrepFixturePath = Join-Path $temporaryRoot "semgrep-clean-fixture.json"
    Set-Content -LiteralPath $cleanSemgrepFixturePath -Encoding utf8 -Value '{"results":[],"errors":[]}'
    [pscustomobject]@{
        results = @(
            foreach ($fixtureKind in @("PublicFirebaseIdentifier", "PrivateKey", "ClientSecret", "ServiceAccount")) {
                [pscustomobject]@{
                    check_id = if ($fixtureKind -eq "PublicFirebaseIdentifier") { "firebase.public-identifier" } else { "secret.$($fixtureKind.ToLowerInvariant())" }
                    path = "app/google-services.json"
                    start = [pscustomobject]@{ line = 1 }
                    extra = [pscustomobject]@{
                        message = if ($fixtureKind -eq "PublicFirebaseIdentifier") { $allowedFixtureRaw } else { "fixture" }
                        metadata = [pscustomobject]@{
                            secretKind = $fixtureKind
                            secretKey = "client.project_info.project_id"
                        }
                    }
                }
            }
        )
        errors = @()
    } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $semgrepFixturePath -Encoding utf8
    $truffleFixturePath = Join-Path $temporaryRoot "truffle-fixture.jsonl"
    @("PublicFirebaseIdentifier", "PrivateKey", "ClientSecret", "ServiceAccount") |
        ForEach-Object {
            [pscustomobject]@{
                DetectorName = $_
                Raw = if ($_ -eq "PublicFirebaseIdentifier") { $allowedFixtureRaw } else { "redacted-fixture-$($_)" }
                RawV2 = ""
                Redacted = "***"
                Verified = $true
                SourceMetadata = [pscustomobject]@{
                    Data = [pscustomobject]@{
                        Filesystem = [pscustomobject]@{
                            file = "app/google-services.json"
                            line = 1
                            kind = $_
                            key = "client.project_info.project_id"
                        }
                    }
                }
            } | ConvertTo-Json -Compress -Depth 20
        } |
        Set-Content -LiteralPath $truffleFixturePath -Encoding utf8

    $secretToolDirectory = Join-Path $temporaryRoot "fake-secret-tools"
    New-Item -ItemType Directory -Force -Path $secretToolDirectory | Out-Null
    Set-Content -LiteralPath (Join-Path $secretToolDirectory "gitleaks.cmd") -Encoding ascii -Value @(
        "@echo off",
        "if ""%~1""==""version"" (",
        "  echo 8.30.1",
        "  exit /b 0",
        ")",
        "if not defined GITLEAKS_FIXTURE_JSON exit /b 0",
        ":args",
        "if ""%~1""=="""" goto done",
        "if ""%~1""==""--report-path"" copy /y ""%GITLEAKS_FIXTURE_JSON%"" ""%~2"" >nul",
        "shift",
        "goto args",
        ":done",
        "if ""%GITLEAKS_FAKE_EXIT%""==""0"" exit /b 0",
        "exit /b 1"
    )
    Set-Content -LiteralPath (Join-Path $secretToolDirectory "semgrep.cmd") -Encoding ascii -Value @(
        "@echo off",
        "if ""%~1""==""--legacy"" if ""%~2""==""--version"" (",
        "  echo 1.171.0",
        "  exit /b 0",
        ")",
        "if ""%~1""==""--version"" (",
        "  echo 1.171.0",
        "  exit /b 0",
        ")",
        "if not defined SEMGREP_FIXTURE_JSON exit /b 0",
        ":args",
        "if ""%~1""=="""" goto done",
        "if ""%~1""==""--output"" copy /y ""%SEMGREP_FIXTURE_JSON%"" ""%~2"" >nul",
        "shift",
        "goto args",
        ":done",
        "if ""%SEMGREP_FAKE_EXIT%""==""0"" exit /b 0",
        "exit /b 1"
    )
    $pwshExecutable = (Get-Command pwsh.exe).Source
    $gitExecutable = (Get-Command git.exe).Source
    $gitDirectory = Split-Path -Parent $gitExecutable
    $originalPath = $env:PATH
    $originalTruffleExecutable = $env:ANDROID_CHECK_TRUFFLEHOG_EXECUTABLE
    $originalTruffleMarker = $env:TRUFFLEHOG_SCAN_MARKER
    $originalTruffleVersion = $env:TRUFFLEHOG_FAKE_VERSION
    $originalGitleaksFixture = $env:GITLEAKS_FIXTURE_JSON
    $originalGitleaksExit = $env:GITLEAKS_FAKE_EXIT
    $originalSemgrepFixture = $env:SEMGREP_FIXTURE_JSON
    $originalSemgrepExit = $env:SEMGREP_FAKE_EXIT
    $originalTruffleFixture = $env:TRUFFLEHOG_FIXTURE_JSONL
    try {
        $env:PATH = "$secretToolDirectory;$gitDirectory;$env:SystemRoot\System32"
        $truffleImplementationScript = Join-Path $secretToolDirectory "trufflehog-fixture.ps1"
        $truffleVersionScript = Join-Path $secretToolDirectory "trufflehog.cmd"
        $truffleScanMarker = Join-Path $temporaryRoot "trufflehog-scan-marker.txt"
        $env:TRUFFLEHOG_SCAN_MARKER = $truffleScanMarker
        $env:TRUFFLEHOG_FAKE_VERSION = "3.95.0"
        $env:GITLEAKS_FIXTURE_JSON = $cleanGitleaksFixturePath
        $env:GITLEAKS_FAKE_EXIT = "0"
        $env:SEMGREP_FIXTURE_JSON = $cleanSemgrepFixturePath
        $env:SEMGREP_FAKE_EXIT = "0"
        Set-Content -LiteralPath $truffleImplementationScript -Encoding utf8 -Value @'
param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Remaining)
if ($Remaining -contains "--version") {
    [Console]::Out.WriteLine($env:TRUFFLEHOG_FAKE_VERSION)
    exit 0
}
$Remaining | ConvertTo-Json -Compress | Set-Content -LiteralPath $env:TRUFFLEHOG_SCAN_MARKER -Encoding utf8
if (-not [string]::IsNullOrWhiteSpace($env:TRUFFLEHOG_FIXTURE_JSONL)) {
    Get-Content -LiteralPath $env:TRUFFLEHOG_FIXTURE_JSONL
    exit 0
}
exit 0
'@
        Set-Content -LiteralPath $truffleVersionScript -Encoding ascii -Value "@`"$pwshExecutable`" -NoProfile -File `"$truffleImplementationScript`" %*"
        $env:ANDROID_CHECK_TRUFFLEHOG_EXECUTABLE = $truffleVersionScript
        $wrongVersionOutput = & $pwshExecutable -NoProfile -File $entryPoint `
            -ProjectCheckCommand "secret-scan" -Root $temporaryRoot 2>&1
        Assert-Equal 2 $LASTEXITCODE "Väärä TruffleHog-versio ei palauttanut ERROR/2:ta."
        Assert-True (
            ($wrongVersionOutput | Out-String) -match "TOOL_VERSION_MISMATCH"
        ) "Väärän version syykoodi puuttuu. Output: $($wrongVersionOutput | Out-String)"
        Assert-True (-not (Test-Path -LiteralPath $truffleScanMarker)) "Väärän version TruffleHog käynnisti skannauksen."

        $env:TRUFFLEHOG_FAKE_VERSION = "3.96.0"
        $acceptedVersionOutput = & $pwshExecutable -NoProfile -File $entryPoint `
            -ProjectCheckCommand "secret-scan" -Root $temporaryRoot 2>&1
        Assert-True (Test-Path -LiteralPath $truffleScanMarker -PathType Leaf) "Lukitun version TruffleHog ei käynnistänyt skannausta. Output: $($acceptedVersionOutput | Out-String)"

        & $gitExecutable -C $temporaryRoot init --quiet
        & $gitExecutable -C $temporaryRoot config user.name "Safety Test"
        & $gitExecutable -C $temporaryRoot config user.email "safety@example.invalid"
        Set-Content -LiteralPath (Join-Path $temporaryRoot "range.txt") -Encoding utf8 -Value "A"
        & $gitExecutable -C $temporaryRoot add -- range.txt
        & $gitExecutable -C $temporaryRoot commit --quiet -m "A"
        $rangeStart = (& $gitExecutable -C $temporaryRoot rev-parse HEAD).Trim()
        Set-Content -LiteralPath (Join-Path $temporaryRoot "range.txt") -Encoding utf8 -Value "B"
        & $gitExecutable -C $temporaryRoot add -- range.txt
        & $gitExecutable -C $temporaryRoot commit --quiet -m "B"
        $rangeEnd = (& $gitExecutable -C $temporaryRoot rev-parse HEAD).Trim()
        Remove-Item -LiteralPath $truffleScanMarker -Force

        $historyRunOutput = & $pwshExecutable -NoProfile -File $entryPoint `
            -ProjectCheckCommand "secret-scan" -Root $temporaryRoot `
            -History -CommitRange "$rangeStart..$rangeEnd" 2>&1
        Assert-Equal 0 $LASTEXITCODE "Kattava ss -History -ajo epäonnistui. Output: $($historyRunOutput | Out-String)"
        $historyArguments = @(Get-Content -Raw -LiteralPath $truffleScanMarker | ConvertFrom-Json)
        Assert-True ($historyArguments -contains "git") "Historia-ajo ei käyttänyt TruffleHogin Git-tilaa."
        Assert-True (
            @($historyArguments | Where-Object { $_ -like "file://*" }).Count -eq 1
        ) "Historia-ajo ei kohdistanut TruffleHogia koko paikalliseen Git-repositorioon."
        Assert-True ($historyArguments -notcontains "--since-commit") "Kattava historia-ajo rajautui range-alkuun."
        Assert-True ($historyArguments -notcontains "--branch") "Kattava historia-ajo rajautui range-loppuun."

        Remove-Item -LiteralPath $truffleScanMarker -Force
        $invalidHistoryOutput = & $pwshExecutable -NoProfile -File $entryPoint `
            -ProjectCheckCommand "secret-scan" -Root $temporaryRoot `
            -History -CommitRange "missing-ref..$rangeEnd" 2>&1
        Assert-Equal 0 $LASTEXITCODE "Kattava historia-ajo riippui tarpeettomasti CommitRange-arvosta. Output: $($invalidHistoryOutput | Out-String)"
        Assert-True (Test-Path -LiteralPath $truffleScanMarker -PathType Leaf) "Kattava historia-ajo ei käynnistänyt TruffleHogia."

        $env:GITLEAKS_FIXTURE_JSON = $gitleaksFixturePath
        $env:GITLEAKS_FAKE_EXIT = "1"
        $env:SEMGREP_FIXTURE_JSON = $semgrepFixturePath
        $env:SEMGREP_FAKE_EXIT = "1"
        $env:TRUFFLEHOG_FIXTURE_JSONL = $truffleFixturePath
        $exceptionIntegrationOutput = & $pwshExecutable -NoProfile -File $entryPoint `
            -ProjectCheckCommand "secret-scan" -Root $temporaryRoot 2>&1
        Assert-Equal 1 $LASTEXITCODE "Julkinen ss ei säilyttänyt neljää salaista löydöstä FINDINGS/1-tilassa. Output: $($exceptionIntegrationOutput | Out-String)"
        foreach ($secretReportName in @("gitleaks.txt", "trufflehog.txt", "semgrep-secrets.txt")) {
            $secretReport = Get-Content -Raw -LiteralPath (Join-Path $temporaryRoot "reports\$secretReportName")
            Assert-True (
                $secretReport -match "(?:Findings|Loydoksia): 4"
            ) "$secretReportName ei säilyttänyt kaikkia kattavan tarkastuksen löydöksiä. Report: $secretReport"
        }
        foreach ($secretArtifactName in @(
            "gitleaks.txt"
            "gitleaks.json"
            "trufflehog.txt"
            "trufflehog.jsonl"
            "semgrep-secrets.txt"
            "semgrep-secrets.json"
        )) {
            $secretArtifact = Get-Content -Raw -LiteralPath (Join-Path $temporaryRoot "reports\$secretArtifactName")
            Assert-True (
                $secretArtifact -notmatch [regex]::Escape($allowedFixtureRaw)
            ) "Sallitun Firebase-löydöksen raakaarvo vuoti artefaktiin $secretArtifactName."
        }
    }
    finally {
        $env:PATH = $originalPath
        $env:ANDROID_CHECK_TRUFFLEHOG_EXECUTABLE = $originalTruffleExecutable
        $env:TRUFFLEHOG_SCAN_MARKER = $originalTruffleMarker
        $env:TRUFFLEHOG_FAKE_VERSION = $originalTruffleVersion
        $env:GITLEAKS_FIXTURE_JSON = $originalGitleaksFixture
        $env:GITLEAKS_FAKE_EXIT = $originalGitleaksExit
        $env:SEMGREP_FIXTURE_JSON = $originalSemgrepFixture
        $env:SEMGREP_FAKE_EXIT = $originalSemgrepExit
        $env:TRUFFLEHOG_FIXTURE_JSONL = $originalTruffleFixture
    }
}
finally {
    if (Test-Path -LiteralPath $temporaryRoot) {
        Remove-Item -LiteralPath $temporaryRoot -Recurse -Force
    }
}

Write-Output "ProjectCheckSafety.Tests.ps1 OK"
