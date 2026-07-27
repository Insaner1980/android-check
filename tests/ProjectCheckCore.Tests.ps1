#Requires -Version 7.0

$ErrorActionPreference = "Stop"

$modulePath = Join-Path (Split-Path -Parent $PSScriptRoot) "tools\ProjectCheckCore.psm1"
Import-Module $modulePath -Force -ErrorAction Stop

function Assert-Equal {
    param(
        [Parameter(Mandatory)]$Expected,
        [Parameter(Mandatory)]$Actual,
        [Parameter(Mandatory)][string]$Message
    )

    if ($Expected -ne $Actual) {
        throw "$Message Odotettu: '$Expected', saatu: '$Actual'."
    }
}

function Assert-True {
    param(
        [Parameter(Mandatory)][bool]$Condition,
        [Parameter(Mandatory)][string]$Message
    )

    if (-not $Condition) {
        throw $Message
    }
}

function Assert-Throws {
    param(
        [Parameter(Mandatory)][scriptblock]$Script,
        [Parameter(Mandatory)][string]$Pattern,
        [Parameter(Mandatory)][string]$Message
    )

    try {
        & $Script
    }
    catch {
        if ($_.Exception.Message -notmatch $Pattern) {
            throw "$Message Väärä virhe: $($_.Exception.Message)"
        }
        return
    }

    throw "$Message Poikkeusta ei syntynyt."
}

function New-TestDirectory {
    param([Parameter(Mandatory)][string]$Name)

    $path = Join-Path ([System.IO.Path]::GetTempPath()) "$Name-$([guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path $path -Force | Out-Null
    return $path
}

function Remove-TestDirectory {
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        return
    }

    $tempRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath())
    $resolvedPath = (Resolve-Path -LiteralPath $Path).Path
    if (-not $resolvedPath.StartsWith($tempRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Testihakemisto ei ole väliaikaishakemiston alla: $resolvedPath"
    }
    Remove-Item -LiteralPath $resolvedPath -Recurse -Force
}

function Assert-ProcessGone {
    param(
        [Parameter(Mandatory)][int]$Id,
        [Parameter(Mandatory)][string]$Message
    )

    for ($attempt = 0; $attempt -lt 40; $attempt++) {
        if ($null -eq (Get-Process -Id $Id -ErrorAction SilentlyContinue)) {
            return
        }
        Start-Sleep -Milliseconds 50
    }

    throw $Message
}

function New-LiteralPhaseResult {
    param(
        [Parameter(Mandatory)][string]$State,
        [Parameter(Mandatory)][int]$ExitCode,
        [Parameter(Mandatory)][string]$ReasonCode,
        [bool]$Required = $true,
        [int]$FindingCount = 0
    )

    New-ProjectCheckResult `
        -State $State `
        -ExitCode $ExitCode `
        -ReasonCode $ReasonCode `
        -Required $Required `
        -Tool "literal-tool" `
        -ToolVersion "1.2.3" `
        -Project "literal-project" `
        -Module ":app" `
        -Variant "debug" `
        -SourceSet "main" `
        -DisplayCommand "literal-tool check --safe" `
        -RunId "run-literal-001" `
        -StartedAt ([datetimeoffset]"2026-01-02T03:04:05Z") `
        -CompletedAt ([datetimeoffset]"2026-01-02T03:04:06Z") `
        -ReportArtifacts @("reports/runs/run-literal-001/literal.json") `
        -Summary "Kirjaimellinen testitulos" `
        -FindingCount $FindingCount
}

# Rikkoontuminen: CLEAN-tulos hyväksyy väärän exit-koodin tai puutteellisen sopimuksen.
$clean = New-LiteralPhaseResult -State "CLEAN" -ExitCode 0 -ReasonCode "CLEAN"
Assert-Equal "CLEAN" $clean.state "CLEAN-tila ei säily tuloksessa."
Assert-Equal 0 $clean.exitCode "CLEAN-exit-koodi ei säily tuloksessa."
Assert-Equal "1.2.3" $clean.toolVersion "Toteutunut työkaluversio puuttuu."
Assert-Equal ":app" $clean.module "Ratkaistu moduuli puuttuu."
Assert-Equal "main" $clean.sourceSet "Ratkaistu lähdejoukko puuttuu."
Assert-Equal 1 @($clean.reportArtifacts).Count "Raporttiartefakti puuttuu."
Assert-Equal 0 $clean.findingCount "Löydösmäärä ei säily tuloksessa."

# Rikkoontuminen: tila ja exit-koodi normalisoidaan hiljaa ristiriitaisesta syötteestä.
Assert-Throws `
    -Script { New-LiteralPhaseResult -State "CLEAN" -ExitCode 1 -ReasonCode "CLEAN" } `
    -Pattern "state.*exitCode|exitCode.*state" `
    -Message "Ristiriitainen tila ja exit-koodi hyväksyttiin."

# Rikkoontuminen: löydöstila hyväksyy CLEAN-syyn.
Assert-Throws `
    -Script { New-LiteralPhaseResult -State "FINDINGS" -ExitCode 1 -ReasonCode "CLEAN" } `
    -Pattern "reasonCode" `
    -Message "Ristiriitainen syykoodi hyväksyttiin."

# Rikkoontuminen: pakollinen vaihe merkitään ei-soveltuvaksi.
Assert-Throws `
    -Script { New-LiteralPhaseResult -State "NOT_APPLICABLE" -ExitCode 3 -ReasonCode "FEATURE_DISABLED" } `
    -Pattern "required.*NOT_APPLICABLE|NOT_APPLICABLE.*required" `
    -Message "Pakollinen ei-soveltuva vaihe hyväksyttiin."

# Rikkoontuminen: aggregointi käyttää muuta kuin ERROR > UNKNOWN > FINDINGS > CLEAN -järjestystä.
$errorResult = New-LiteralPhaseResult -State "ERROR" -ExitCode 2 -ReasonCode "TIMEOUT"
$unknownResult = New-LiteralPhaseResult -State "UNKNOWN" -ExitCode 4 -ReasonCode "REPORT_MISSING"
$findingResult = New-LiteralPhaseResult -State "FINDINGS" -ExitCode 1 -ReasonCode "FINDINGS_PRESENT" -FindingCount 3
$optionalNotApplicable = New-LiteralPhaseResult -State "NOT_APPLICABLE" -ExitCode 3 -ReasonCode "NO_APPLICABLE_SOURCE" -Required $false

$aggregate = Get-ProjectCheckAggregate -Results @($clean, $findingResult, $unknownResult, $errorResult, $optionalNotApplicable)
Assert-Equal "ERROR" $aggregate.state "ERROR ei voittanut aggregointia."
Assert-Equal 2 $aggregate.exitCode "ERROR-aggregaatin exit-koodi on väärä."
Assert-Equal 3 $aggregate.findingCount "Aggregaatti ei summaa löydöksiä."

$unknownAggregate = Get-ProjectCheckAggregate -Results @($clean, $findingResult, $unknownResult, $optionalNotApplicable)
Assert-Equal "UNKNOWN" $unknownAggregate.state "UNKNOWN ei voittanut löydöksiä."

$findingAggregate = Get-ProjectCheckAggregate -Results @($clean, $findingResult, $optionalNotApplicable)
Assert-Equal "FINDINGS" $findingAggregate.state "FINDINGS ei voittanut puhdasta tulosta."

$cleanAggregate = Get-ProjectCheckAggregate -Results @($clean, $optionalNotApplicable)
Assert-Equal "CLEAN" $cleanAggregate.state "Valinnainen ei-soveltuva vaihe esti puhtaan aggregaatin."

$notApplicableAggregate = Get-ProjectCheckAggregate -Results @($optionalNotApplicable)
Assert-Equal "NOT_APPLICABLE" $notApplicableAggregate.state "Pelkkä ei-soveltuva vaihe ei tuottanut NOT_APPLICABLE-aggregaattia."

# Rikkoontuminen: oletusaikarajat poikkeavat sovituista tarkistustyypeistä.
Assert-Equal 120 (Get-ProjectCheckTimeout -CheckType "Resolver").TotalSeconds "Resolver-aikaraja on väärä."
Assert-Equal 1200 (Get-ProjectCheckTimeout -CheckType "Gradle").TotalSeconds "Gradle-aikaraja on väärä."
Assert-Equal 900 (Get-ProjectCheckTimeout -CheckType "StaticAnalysis").TotalSeconds "Staattisen analyysin aikaraja on väärä."
Assert-Equal 2700 (Get-ProjectCheckTimeout -CheckType "Owasp").TotalSeconds "OWASP-aikaraja on väärä."
Assert-Equal 1800 (Get-ProjectCheckTimeout -CheckType "Sonar").TotalSeconds "Sonar-aikaraja on väärä."
Assert-Equal 7200 (Get-ProjectCheckTimeout -CheckType "DeepSec").TotalSeconds "DeepSec-aikaraja on väärä."

$processTestRoot = New-TestDirectory -Name "project-check-process"
$pwshPath = (Get-Process -Id $PID).Path
try {
    $echoScript = Join-Path $processTestRoot "echo.ps1"
    Set-Content -LiteralPath $echoScript -Encoding utf8 -Value @'
param([string]$Value)
[Console]::Out.Write($Value)
'@

    # Rikkoontuminen: välilyöntejä sisältävä argumentti jakautuu useaksi argumentiksi.
    $spaceResult = Invoke-ControlledProcess `
        -FilePath $pwshPath `
        -Arguments @("-NoProfile", "-File", $echoScript, "yksi argumentti") `
        -Timeout (New-TimeSpan -Seconds 10)
    Assert-Equal "yksi argumentti" $spaceResult.stdout "Välilyöntejä sisältävä argumentti ei säilynyt yhtenä."
    Assert-Equal 0 $spaceResult.exitCode "Argumenttitesti ei onnistunut."

    $streamsScript = Join-Path $processTestRoot "streams.ps1"
    Set-Content -LiteralPath $streamsScript -Encoding utf8 -Value @'
[Console]::Out.Write("vain-stdout")
[Console]::Error.Write("vain-stderr")
'@

    # Rikkoontuminen: stdout ja stderr yhdistyvät samaan merkkijonoon.
    $streamsResult = Invoke-ControlledProcess `
        -FilePath $pwshPath `
        -Arguments @("-NoProfile", "-File", $streamsScript) `
        -Timeout (New-TimeSpan -Seconds 10)
    Assert-Equal "vain-stdout" $streamsResult.stdout "stdout ei pysynyt erillään."
    Assert-Equal "vain-stderr" $streamsResult.stderr "stderr ei pysynyt erillään."

    $environmentScript = Join-Path $processTestRoot "environment.ps1"
    Set-Content -LiteralPath $environmentScript -Encoding utf8 -Value @'
param([string]$Name)
[Console]::Out.Write([Environment]::GetEnvironmentVariable($Name, "Process"))
'@
    $environmentName = "PROJECT_CHECK_CHILD_ONLY_$([guid]::NewGuid().ToString('N'))"
    [Environment]::SetEnvironmentVariable($environmentName, "caller-value", "Process")
    try {
        # Rikkoontuminen: lapsen ympäristöylikirjoitus vuotaa kutsuvan prosessin ympäristöön.
        $environmentResult = Invoke-ControlledProcess `
            -FilePath $pwshPath `
            -Arguments @("-NoProfile", "-File", $environmentScript, $environmentName) `
            -Environment @{ $environmentName = "child-value" } `
            -Timeout (New-TimeSpan -Seconds 10)
        Assert-Equal "child-value" $environmentResult.stdout "Ympäristöylikirjoitus ei näkynyt lapselle."
        Assert-Equal "caller-value" ([Environment]::GetEnvironmentVariable($environmentName, "Process")) "Ympäristöylikirjoitus vuoti kutsujalle."
    }
    finally {
        [Environment]::SetEnvironmentVariable($environmentName, $null, "Process")
    }

    $childScript = Join-Path $processTestRoot "child.ps1"
    Set-Content -LiteralPath $childScript -Encoding utf8 -Value @'
param([string]$PidPath)
Set-Content -LiteralPath $PidPath -Encoding ascii -Value $PID
Start-Sleep -Seconds 30
'@
    $parentScript = Join-Path $processTestRoot "parent.ps1"
    Set-Content -LiteralPath $parentScript -Encoding utf8 -Value @'
param(
    [string]$PwshPath,
    [string]$ChildScript,
    [string]$PidPath
)
$startInfo = [System.Diagnostics.ProcessStartInfo]::new()
$startInfo.FileName = $PwshPath
$startInfo.UseShellExecute = $false
[void]$startInfo.ArgumentList.Add("-NoProfile")
[void]$startInfo.ArgumentList.Add("-File")
[void]$startInfo.ArgumentList.Add($ChildScript)
[void]$startInfo.ArgumentList.Add($PidPath)
[void][System.Diagnostics.Process]::Start($startInfo)
Start-Sleep -Seconds 30
'@

    # Rikkoontuminen: timeout tappaa vain suoran lapsen ja jättää jälkeläisen eloon.
    $timeoutPidPath = Join-Path $processTestRoot "timeout-child.pid"
    $timeoutResult = Invoke-ControlledProcess `
        -FilePath $pwshPath `
        -Arguments @("-NoProfile", "-File", $parentScript, $pwshPath, $childScript, $timeoutPidPath) `
        -Timeout (New-TimeSpan -Seconds 2)
    Assert-True $timeoutResult.timedOut "Prosessia ei merkitty aikakatkaistuksi."
    Assert-True $timeoutResult.terminationVerified "Aikakatkaisun päättymistä ei varmistettu."
    Assert-True (Test-Path -LiteralPath $timeoutPidPath) "Jälkeläisen PID-tiedostoa ei syntynyt."
    Assert-ProcessGone -Id ([int](Get-Content -Raw -LiteralPath $timeoutPidPath)) -Message "Aikakatkaisu jätti jälkeläisprosessin eloon."

    # Rikkoontuminen: peruutus tappaa vain suoran lapsen ja jättää jälkeläisen eloon.
    $cancelPidPath = Join-Path $processTestRoot "cancel-child.pid"
    $cancellation = [System.Threading.CancellationTokenSource]::new()
    try {
        $cancellation.CancelAfter(2000)
        $cancelResult = Invoke-ControlledProcess `
            -FilePath $pwshPath `
            -Arguments @("-NoProfile", "-File", $parentScript, $pwshPath, $childScript, $cancelPidPath) `
            -Timeout (New-TimeSpan -Seconds 10) `
            -CancellationToken $cancellation.Token
        Assert-True $cancelResult.cancelled "Prosessia ei merkitty peruutetuksi."
        Assert-True $cancelResult.terminationVerified "Peruutuksen päättymistä ei varmistettu."
        Assert-True (Test-Path -LiteralPath $cancelPidPath) "Peruutetun jälkeläisen PID-tiedostoa ei syntynyt."
        Assert-ProcessGone -Id ([int](Get-Content -Raw -LiteralPath $cancelPidPath)) -Message "Peruutus jätti jälkeläisprosessin eloon."
    }
    finally {
        $cancellation.Dispose()
    }

    $secretScript = Join-Path $processTestRoot "secret.ps1"
    Set-Content -LiteralPath $secretScript -Encoding utf8 -Value @'
param([string]$Secret)
[Console]::Out.Write("stdout=$Secret")
[Console]::Error.Write("stderr=$Secret")
exit 9
'@
    $secret = "salaisuus-$([guid]::NewGuid().ToString('N'))"

    # Rikkoontuminen: peitettävä salaisuus näkyy komennossa, tulosteessa tai virheyhteenvedossa.
    $secretResult = Invoke-ControlledProcess `
        -FilePath $pwshPath `
        -Arguments @("-NoProfile", "-File", $secretScript, $secret) `
        -Secrets @($secret) `
        -Timeout (New-TimeSpan -Seconds 10)
    $serializedSecretResult = $secretResult | ConvertTo-Json -Depth 8
    Assert-True (-not $serializedSecretResult.Contains($secret, [System.StringComparison]::Ordinal)) "Salaisuus vuoti palautettuun prosessimetatietoon."
    Assert-True $secretResult.displayCommand.Contains("<REDACTED>", [System.StringComparison]::Ordinal) "Näyttökomento ei osoita peitettyä arvoa."
    Assert-True $secretResult.stdout.Contains("<REDACTED>", [System.StringComparison]::Ordinal) "stdout-salaisuutta ei peitetty."
    Assert-True $secretResult.stderr.Contains("<REDACTED>", [System.StringComparison]::Ordinal) "stderr-salaisuutta ei peitetty."
    Assert-True $secretResult.errorSummary.Contains("<REDACTED>", [System.StringComparison]::Ordinal) "Virheyhteenvedon salaisuutta ei peitetty."
}
finally {
    Remove-TestDirectory -Path $processTestRoot
}

$lifecycleRoot = New-TestDirectory -Name "project-check-lifecycle"
try {
    New-Item -ItemType Directory -Path (Join-Path $lifecycleRoot "reports") -Force | Out-Null

    # Rikkoontuminen: kaksi saman projektin ajoa pääsee yhtä aikaa staging-alueelle.
    $firstRun = Enter-ProjectCheckRun -ProjectRoot $lifecycleRoot
    try {
        Assert-Throws `
            -Script { Enter-ProjectCheckRun -ProjectRoot $lifecycleRoot } `
            -Pattern "RUN_LOCKED" `
            -Message "Toista samanaikaista ajoa ei hylätty hallitusti."
    }
    finally {
        Stop-ProjectCheckRun -Context $firstRun
    }

    $oldLatest = '{"runId":"old-run"}'
    $oldFlat = "vanha-raportti"
    Set-Content -LiteralPath (Join-Path $lifecycleRoot "reports\latest.json") -Encoding utf8 -NoNewline -Value $oldLatest
    Set-Content -LiteralPath (Join-Path $lifecycleRoot "reports\lint.txt") -Encoding utf8 -NoNewline -Value $oldFlat

    # Rikkoontuminen: onnistunut julkaisu jättää uusimman osoittimen viittaamaan puuttuviin ajo- tai flat-tiedostoihin.
    $successfulRun = Enter-ProjectCheckRun -ProjectRoot $lifecycleRoot
    $successfulArtifactPath = Join-Path $successfulRun.stagingDirectory "lint-result.json"
    Set-Content -LiteralPath $successfulArtifactPath -Encoding utf8 -NoNewline -Value '{"findingCount":0}'
    $successfulManifest = [pscustomobject]@{
        schemaVersion = 1
        runId = $successfulRun.runId
        artifacts = @(
            [pscustomobject]@{
                path = "lint-result.json"
                required = $true
                format = "json"
                generatedAt = [datetimeoffset]::UtcNow
                toolVersion = "1.2.3"
                expectedToolVersion = "1.2.3"
                coverage = @(":app/debug/main")
                expectedCoverage = @(":app/debug/main")
                compatibilityPath = "reports/lint.txt"
            }
        )
    }
    $publication = Publish-ProjectCheckRun -Context $successfulRun -Manifest $successfulManifest
    $completedRunPath = Join-Path $lifecycleRoot "reports\runs\$($successfulRun.runId)"
    $latest = Get-Content -Raw -LiteralPath (Join-Path $lifecycleRoot "reports\latest.json") | ConvertFrom-Json
    $publishedManifest = Get-Content -Raw -LiteralPath (Join-Path $completedRunPath "manifest.json") | ConvertFrom-Json
    Assert-Equal $successfulRun.runId $latest.runId "Uusin osoitin ei viittaa valmistuneeseen ajoon."
    Assert-True (Test-Path -LiteralPath $completedRunPath -PathType Container) "Valmistunutta ajoa ei julkaistu runs-hakemistoon."
    Assert-Equal '{"findingCount":0}' (Get-Content -Raw -LiteralPath (Join-Path $lifecycleRoot "reports\lint.txt")) "Flat-yhteensopivuustiedostoa ei korvattu."
    Assert-Equal "reports/runs/$($successfulRun.runId)/lint-result.json" $publishedManifest.artifacts[0].path "Manifestin raporttipolku ei ole projektisuhteinen."
    Assert-Equal "PUBLISHED" $publication.state "Julkaisu ei palauttanut valmistunutta tilaa."

    $unrelatedStaging = Join-Path $lifecycleRoot "reports\.staging\unrelated-run"
    New-Item -ItemType Directory -Path $unrelatedStaging -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $unrelatedStaging "keep.txt") -Encoding utf8 -Value "säilytä"
    $latestBeforeFailures = Get-Content -Raw -LiteralPath (Join-Path $lifecycleRoot "reports\latest.json")
    $flatBeforeFailures = Get-Content -Raw -LiteralPath (Join-Path $lifecycleRoot "reports\lint.txt")

    # Rikkoontuminen: puuttuva pakollinen artefakti julkaisee uuden latest-osoittimen tai muuttaa flat-tiedostoa.
    $missingRun = Enter-ProjectCheckRun -ProjectRoot $lifecycleRoot
    $missingManifest = [pscustomobject]@{
        schemaVersion = 1
        runId = $missingRun.runId
        artifacts = @(
            [pscustomobject]@{
                path = "missing.json"
                required = $true
                format = "json"
                generatedAt = [datetimeoffset]::UtcNow
                toolVersion = "1.2.3"
                expectedToolVersion = "1.2.3"
                coverage = @(":app/debug/main")
                expectedCoverage = @(":app/debug/main")
                compatibilityPath = "reports/lint.txt"
            }
        )
    }
    Assert-Throws `
        -Script { Publish-ProjectCheckRun -Context $missingRun -Manifest $missingManifest } `
        -Pattern "REPORT_MISSING" `
        -Message "Puuttuva pakollinen artefakti hyväksyttiin."
    Assert-Equal $latestBeforeFailures (Get-Content -Raw -LiteralPath (Join-Path $lifecycleRoot "reports\latest.json")) "Puuttuva artefakti muutti latest-osoitinta."
    Assert-Equal $flatBeforeFailures (Get-Content -Raw -LiteralPath (Join-Path $lifecycleRoot "reports\lint.txt")) "Puuttuva artefakti muutti flat-tiedostoa."
    Assert-True (Test-Path -LiteralPath (Join-Path $unrelatedStaging "keep.txt")) "Epäonnistuminen poisti muun ajon staging-hakemiston."
    Assert-True (-not (Test-Path -LiteralPath $missingRun.stagingDirectory)) "Epäonnistuminen jätti nykyisen staging-hakemiston."

    # Rikkoontuminen: vanhentunut pakollinen artefakti hyväksytään julkaisuun.
    $staleRun = Enter-ProjectCheckRun -ProjectRoot $lifecycleRoot
    $staleArtifactPath = Join-Path $staleRun.stagingDirectory "stale.json"
    Set-Content -LiteralPath $staleArtifactPath -Encoding utf8 -NoNewline -Value '{"findingCount":0}'
    (Get-Item -LiteralPath $staleArtifactPath).LastWriteTimeUtc = [datetime]::UtcNow.AddDays(-2)
    $staleManifest = [pscustomobject]@{
        schemaVersion = 1
        runId = $staleRun.runId
        artifacts = @(
            [pscustomobject]@{
                path = "stale.json"
                required = $true
                format = "json"
                generatedAt = [datetimeoffset]::UtcNow.AddDays(-2)
                toolVersion = "1.2.3"
                expectedToolVersion = "1.2.3"
                coverage = @(":app/debug/main")
                expectedCoverage = @(":app/debug/main")
            }
        )
    }
    Assert-Throws `
        -Script { Publish-ProjectCheckRun -Context $staleRun -Manifest $staleManifest } `
        -Pattern "REPORT_STALE" `
        -Message "Vanhentunut pakollinen artefakti hyväksyttiin."

    # Rikkoontuminen: virheellinen JSON-artefakti hyväksytään julkaisuun.
    $malformedRun = Enter-ProjectCheckRun -ProjectRoot $lifecycleRoot
    Set-Content -LiteralPath (Join-Path $malformedRun.stagingDirectory "malformed.json") -Encoding utf8 -NoNewline -Value '{"findingCount":'
    $malformedManifest = [pscustomobject]@{
        schemaVersion = 1
        runId = $malformedRun.runId
        artifacts = @(
            [pscustomobject]@{
                path = "malformed.json"
                required = $true
                format = "json"
                generatedAt = [datetimeoffset]::UtcNow
                toolVersion = "1.2.3"
                expectedToolVersion = "1.2.3"
                coverage = @(":app/debug/main")
                expectedCoverage = @(":app/debug/main")
            }
        )
    }
    Assert-Throws `
        -Script { Publish-ProjectCheckRun -Context $malformedRun -Manifest $malformedManifest } `
        -Pattern "REPORT_INVALID" `
        -Message "Virheellinen JSON-artefakti hyväksyttiin."

    # Rikkoontuminen: peruutettu julkaisu muuttaa aiempaa latest-osoitinta tai flat-tiedostoa.
    $cancelledRun = Enter-ProjectCheckRun -ProjectRoot $lifecycleRoot
    Set-Content -LiteralPath (Join-Path $cancelledRun.stagingDirectory "cancelled.json") -Encoding utf8 -NoNewline -Value '{"findingCount":0}'
    $cancelledManifest = [pscustomobject]@{
        schemaVersion = 1
        runId = $cancelledRun.runId
        artifacts = @(
            [pscustomobject]@{
                path = "cancelled.json"
                required = $true
                format = "json"
                generatedAt = [datetimeoffset]::UtcNow
                toolVersion = "1.2.3"
                expectedToolVersion = "1.2.3"
                coverage = @(":app/debug/main")
                expectedCoverage = @(":app/debug/main")
                compatibilityPath = "reports/lint.txt"
            }
        )
    }
    $publishCancellation = [System.Threading.CancellationTokenSource]::new()
    try {
        $publishCancellation.Cancel()
        Assert-Throws `
            -Script { Publish-ProjectCheckRun -Context $cancelledRun -Manifest $cancelledManifest -CancellationToken $publishCancellation.Token } `
            -Pattern "CANCELLED" `
            -Message "Peruutettua julkaisua ei hylätty."
    }
    finally {
        $publishCancellation.Dispose()
    }
    Assert-Equal $latestBeforeFailures (Get-Content -Raw -LiteralPath (Join-Path $lifecycleRoot "reports\latest.json")) "Peruutus muutti latest-osoitinta."
    Assert-Equal $flatBeforeFailures (Get-Content -Raw -LiteralPath (Join-Path $lifecycleRoot "reports\lint.txt")) "Peruutus muutti flat-tiedostoa."
}
finally {
    Remove-TestDirectory -Path $lifecycleRoot
}

Write-Output "ProjectCheckCore.Tests.ps1 OK"
