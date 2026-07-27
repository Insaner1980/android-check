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
}
finally {
    if (Test-Path -LiteralPath $temporaryRoot) {
        Remove-Item -LiteralPath $temporaryRoot -Recurse -Force
    }
}

Write-Output "ProjectCheckSafety.Tests.ps1 OK"
