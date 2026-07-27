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
        -Timeout (New-TimeSpan -Seconds 5)
    Assert-True $timeoutResult.timedOut "Prosessia ei merkitty aikakatkaistuksi."
    Assert-True $timeoutResult.terminationVerified "Aikakatkaisun päättymistä ei varmistettu."
    Assert-True (Test-Path -LiteralPath $timeoutPidPath) "Jälkeläisen PID-tiedostoa ei syntynyt."
    Assert-ProcessGone -Id ([int](Get-Content -Raw -LiteralPath $timeoutPidPath)) -Message "Aikakatkaisu jätti jälkeläisprosessin eloon."

    # Rikkoontuminen: peruutus tappaa vain suoran lapsen ja jättää jälkeläisen eloon.
    $cancelPidPath = Join-Path $processTestRoot "cancel-child.pid"
    $cancellation = [System.Threading.CancellationTokenSource]::new()
    try {
        $cancellation.CancelAfter(5000)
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

    $slowHandlerRawValue = "handler-raw-$([guid]::NewGuid().ToString('N'))"
    $slowLineHandler = {
        [Threading.Thread]::Sleep(2000)
    }

    # Rikkoontuminen: nopeasti päättyneen prosessin handler-vaihe ohittaa 500 ms timeout-rajan ja julkaisee raakasisällön.
    $slowTimeoutWatch = [Diagnostics.Stopwatch]::StartNew()
    $slowTimeoutResult = Invoke-ControlledProcess `
        -FilePath $env:ComSpec `
        -Arguments @("/d", "/s", "/c", "echo %PROJECT_CHECK_HANDLER_RAW%") `
        -Environment @{ PROJECT_CHECK_HANDLER_RAW = $slowHandlerRawValue } `
        -Timeout (New-TimeSpan -Milliseconds 500) `
        -StdoutLineHandler $slowLineHandler
    $slowTimeoutWatch.Stop()
    Assert-True $slowTimeoutResult.timedOut "Hitaan handlerin prosessia ei merkitty aikakatkaistuksi."
    Assert-True $slowTimeoutResult.terminationVerified "Hitaan handlerin timeout ei varmistanut prosessin päättymistä."
    Assert-True (
        $slowTimeoutWatch.ElapsedMilliseconds -lt 1500
    ) "Hidas handler viivästytti 500 ms timeoutia yli hyväksytyn rajan: $($slowTimeoutWatch.ElapsedMilliseconds) ms."
    Assert-True (
        -not (($slowTimeoutResult | ConvertTo-Json -Depth 8).Contains($slowHandlerRawValue, [StringComparison]::Ordinal))
    ) "Timeout julkaisi handlerille annetun raakasisällön."
    Assert-True ($slowTimeoutResult.errorSummary -match "^TIMEOUT:") "Timeout ei palauttanut geneeristä turvallista virhettä."

    $handlerMarkerPath = Join-Path $processTestRoot "late-handler-write.txt"
    $escapedHandlerMarkerPath = $handlerMarkerPath.Replace("'", "''")
    $lateWritingHandler = [scriptblock]::Create(@"
[Threading.Thread]::Sleep(2000)
Set-Content -LiteralPath '$escapedHandlerMarkerPath' -Encoding ascii -Value 'late write'
"@)
    $lateWriteResult = Invoke-ControlledProcess `
        -FilePath $env:ComSpec `
        -Arguments @("/d", "/s", "/c", "echo %PROJECT_CHECK_HANDLER_RAW%") `
        -Environment @{ PROJECT_CHECK_HANDLER_RAW = $slowHandlerRawValue } `
        -Timeout (New-TimeSpan -Milliseconds 500) `
        -StdoutLineHandler $lateWritingHandler
    Assert-True $lateWriteResult.timedOut "Viivästetyn kirjoittajan handleria ei aikakatkaistu."
    Start-Sleep -Milliseconds 2200
    Assert-True (
        -not (Test-Path -LiteralPath $handlerMarkerPath)
    ) "Aikakatkaistu handler jäi taustalle ja kirjoitti dataa palautuksen jälkeen."

    # Rikkoontuminen: nopeasti päättyneen prosessin handler-vaihe ohittaa cancellation-rajan ja julkaisee raakasisällön.
    $slowCancellation = [Threading.CancellationTokenSource]::new()
    try {
        $cancelHandlerMarkerPath = Join-Path $processTestRoot "late-cancel-handler-write.txt"
        $escapedCancelHandlerMarkerPath = $cancelHandlerMarkerPath.Replace("'", "''")
        $lateCancelWritingHandler = [scriptblock]::Create(@"
[Threading.Thread]::Sleep(2000)
Set-Content -LiteralPath '$escapedCancelHandlerMarkerPath' -Encoding ascii -Value 'late write'
"@)
        $slowCancellation.CancelAfter(500)
        $slowCancellationWatch = [Diagnostics.Stopwatch]::StartNew()
        $slowCancelResult = Invoke-ControlledProcess `
            -FilePath $env:ComSpec `
            -Arguments @("/d", "/s", "/c", "echo %PROJECT_CHECK_HANDLER_RAW%") `
            -Environment @{ PROJECT_CHECK_HANDLER_RAW = $slowHandlerRawValue } `
            -Timeout (New-TimeSpan -Seconds 10) `
            -CancellationToken $slowCancellation.Token `
            -StdoutLineHandler $lateCancelWritingHandler
        $slowCancellationWatch.Stop()
        Assert-True $slowCancelResult.cancelled "Hitaan handlerin prosessia ei merkitty peruutetuksi."
        Assert-True $slowCancelResult.terminationVerified "Hitaan handlerin peruutus ei varmistanut prosessin päättymistä."
        Assert-True (
            $slowCancellationWatch.ElapsedMilliseconds -lt 1500
        ) "Hidas handler viivästytti cancellationia yli hyväksytyn rajan: $($slowCancellationWatch.ElapsedMilliseconds) ms."
        Assert-True (
            -not (($slowCancelResult | ConvertTo-Json -Depth 8).Contains($slowHandlerRawValue, [StringComparison]::Ordinal))
        ) "Cancellation julkaisi handlerille annetun raakasisällön."
        Assert-True ($slowCancelResult.errorSummary -match "^CANCELLED:") "Cancellation ei palauttanut geneeristä turvallista virhettä."
        Start-Sleep -Milliseconds 2200
        Assert-True (
            -not (Test-Path -LiteralPath $cancelHandlerMarkerPath)
        ) "Peruutettu handler jäi taustalle ja kirjoitti dataa palautuksen jälkeen."
    }
    finally {
        $slowCancellation.Dispose()
    }

    $normalHandlerRaw = "normal-handler-raw-$([guid]::NewGuid().ToString('N'))"
    $normalHandler = {
        param([string]$Line)
        "sanitized-output"
    }
    $normalHandlerResult = Invoke-ControlledProcess `
        -FilePath $env:ComSpec `
        -Arguments @("/d", "/s", "/c", "echo %PROJECT_CHECK_HANDLER_RAW%") `
        -Environment @{ PROJECT_CHECK_HANDLER_RAW = $normalHandlerRaw } `
        -Timeout (New-TimeSpan -Seconds 10) `
        -StdoutLineHandler $normalHandler
    Assert-Equal "sanitized-output" $normalHandlerResult.stdout "Eristetty normaali handler ei palauttanut sanitoitua arvoa."
    Assert-True (
        -not (($normalHandlerResult | ConvertTo-Json -Depth 8).Contains($normalHandlerRaw, [StringComparison]::Ordinal))
    ) "Normaalin handlerin raw-rivi päätyi ControlledProcess-tulokseen."

    $internalSanitizerRaw = "internal-sanitizer-raw-$([guid]::NewGuid().ToString('N'))"
    $fixedInternalSanitizer = {
        param([string[]]$StdoutLines, [string[]]$StderrLines)
        [pscustomobject]@{
            stdout = @("fixed-sanitized-output")
            stderr = @()
        }
    }
    $internalSanitizerResult = Invoke-ControlledProcess `
        -FilePath $env:ComSpec `
        -Arguments @("/d", "/s", "/c", "echo %PROJECT_CHECK_HANDLER_RAW%") `
        -Environment @{ PROJECT_CHECK_HANDLER_RAW = $internalSanitizerRaw } `
        -Timeout (New-TimeSpan -Seconds 10) `
        -InternalOutputSanitizer $fixedInternalSanitizer
    Assert-Equal "fixed-sanitized-output" $internalSanitizerResult.stdout "Kiinteä internal sanitizer ei palauttanut sanitoitua streamia."
    Assert-True (
        -not (($internalSanitizerResult | ConvertTo-Json -Depth 8).Contains($internalSanitizerRaw, [StringComparison]::Ordinal))
    ) "Internal ephemeral bufferin raw-rivi päätyi ControlledProcess-tulokseen."

    $failingInternalSanitizer = {
        param([string[]]$StdoutLines, [string[]]$StderrLines)
        throw $StdoutLines[0]
    }
    $internalSanitizerFailureMessage = ""
    try {
        $null = Invoke-ControlledProcess `
            -FilePath $env:ComSpec `
            -Arguments @("/d", "/s", "/c", "echo %PROJECT_CHECK_HANDLER_RAW%") `
            -Environment @{ PROJECT_CHECK_HANDLER_RAW = $internalSanitizerRaw } `
            -Timeout (New-TimeSpan -Seconds 10) `
            -InternalOutputSanitizer $failingInternalSanitizer
        throw "Virheellinen internal sanitizer hyväksyttiin."
    }
    catch {
        $internalSanitizerFailureMessage = $_.Exception.Message
    }
    Assert-True (
        $internalSanitizerFailureMessage -match "OUTPUT_HANDLER_FAILED"
    ) "Internal sanitizer -virhe ei palauttanut geneeristä virhekoodia."
    Assert-True (
        -not $internalSanitizerFailureMessage.Contains($internalSanitizerRaw, [StringComparison]::Ordinal)
    ) "Internal ephemeral bufferin raw-rivi vuoti exceptioniin."

    $handlerSourceSecret = "handler-source-secret-$([guid]::NewGuid().ToString('N'))"
    $failingHandler = [scriptblock]::Create("throw '$handlerSourceSecret'")
    $handlerFailureMessage = ""
    try {
        $null = Invoke-ControlledProcess `
            -FilePath $env:ComSpec `
            -Arguments @("/d", "/s", "/c", "echo %PROJECT_CHECK_HANDLER_RAW%") `
            -Environment @{ PROJECT_CHECK_HANDLER_RAW = $handlerSourceSecret } `
            -Timeout (New-TimeSpan -Seconds 10) `
            -StdoutLineHandler $failingHandler
        throw "Virheellinen handler hyväksyttiin."
    }
    catch {
        $handlerFailureMessage = $_.Exception.Message
    }
    Assert-True ($handlerFailureMessage -match "OUTPUT_HANDLER_FAILED") "Handler-virhe ei palauttanut geneeristä virhekoodia."
    Assert-True (
        -not $handlerFailureMessage.Contains($handlerSourceSecret, [StringComparison]::Ordinal)
    ) "Handlerin lähdekoodi tai raw-ympäristöarvo vuoti virhediagnostiikkaan."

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

    # Rikkoontuminen: käynnistysvirhe peittyy käynnistymättömän prosessin ID-lukuun.
    $missingExecutable = Join-Path $processTestRoot "missing-$([guid]::NewGuid().ToString('N')).exe"
    Assert-Throws `
        -Script { Invoke-ControlledProcess -FilePath $missingExecutable -Timeout (New-TimeSpan -Seconds 2) } `
        -Pattern "PROCESS_START_FAILED" `
        -Message "Puuttuvan executablen käynnistysvirhe peittyi."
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

$atomicPublicationRoot = New-TestDirectory -Name "project-check-atomic-publication"
try {
    New-Item -ItemType Directory -Path (Join-Path $atomicPublicationRoot "reports") -Force | Out-Null
    $atomicTarget = Join-Path $atomicPublicationRoot "reports\lint.txt"
    Set-Content -LiteralPath $atomicTarget -Encoding utf8 -NoNewline -Value "vanha-atominen-raportti"

    $atomicRun = Enter-ProjectCheckRun -ProjectRoot $atomicPublicationRoot
    Set-Content -LiteralPath (Join-Path $atomicRun.stagingDirectory "first.json") -Encoding utf8 -NoNewline -Value '{"findingCount":0}'
    $largeArtifactPath = Join-Path $atomicRun.stagingDirectory "large.txt"
    $largeArtifactStream = [System.IO.File]::Open($largeArtifactPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try {
        $largeArtifactStream.SetLength(128MB)
    }
    finally {
        $largeArtifactStream.Dispose()
    }

    $atomicManifest = [pscustomobject]@{
        schemaVersion = 1
        runId = $atomicRun.runId
        artifacts = @(
            [pscustomobject]@{
                path = "first.json"
                required = $true
                format = "json"
                generatedAt = [datetimeoffset]::UtcNow
                toolVersion = "1.2.3"
                expectedToolVersion = "1.2.3"
                coverage = @(":app/debug/main")
                expectedCoverage = @(":app/debug/main")
                compatibilityPath = "reports/lint.txt"
            },
            [pscustomobject]@{
                path = "large.txt"
                required = $true
                format = "text"
                generatedAt = [datetimeoffset]::UtcNow
                toolVersion = "1.2.3"
                expectedToolVersion = "1.2.3"
                coverage = @(":app/debug/main")
                expectedCoverage = @(":app/debug/main")
                compatibilityPath = "reports/large.txt"
            }
        )
    }

    $atomicObserverScript = Join-Path $atomicPublicationRoot "observe-atomic-target.ps1"
    Set-Content -LiteralPath $atomicObserverScript -Encoding utf8 -Value @'
param(
    [string]$Target,
    [string]$Temporary,
    [string]$ReadyPath,
    [string]$StopPath,
    [string]$ResultPath
)

[System.IO.File]::WriteAllText($ReadyPath, "ready")
while (-not [System.IO.File]::Exists($Temporary)) {
    if ([System.IO.File]::Exists($StopPath)) {
        [System.IO.File]::WriteAllText($ResultPath, "TEMP_NOT_OBSERVED")
        exit 2
    }
    [System.Threading.Thread]::Sleep(1)
}

$temporaryLock = [System.IO.File]::Open(
    $Temporary,
    [System.IO.FileMode]::Open,
    [System.IO.FileAccess]::Read,
    [System.IO.FileShare]::Read
)
try {
    $missingObserved = $false
    while (-not [System.IO.File]::Exists($StopPath)) {
        if (-not [System.IO.File]::Exists($Target)) {
            $missingObserved = $true
        }
        [System.Threading.Thread]::Yield() | Out-Null
    }
    $result = if ($missingObserved) { "MISSING_OBSERVED" } else { "PRESENT_ONLY" }
    [System.IO.File]::WriteAllText($ResultPath, $result)
}
finally {
    $temporaryLock.Dispose()
}
'@
    $atomicTemporary = "$atomicTarget.tmp.$($atomicRun.runId)"
    $atomicReadyPath = Join-Path $atomicPublicationRoot "observer.ready"
    $atomicStopPath = Join-Path $atomicPublicationRoot "observer.stop"
    $atomicResultPath = Join-Path $atomicPublicationRoot "observer.result"
    $observerStartInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $observerStartInfo.FileName = (Get-Process -Id $PID).Path
    $observerStartInfo.UseShellExecute = $false
    $observerStartInfo.CreateNoWindow = $true
    foreach ($argument in @("-NoProfile", "-File", $atomicObserverScript, $atomicTarget, $atomicTemporary, $atomicReadyPath, $atomicStopPath, $atomicResultPath)) {
        [void]$observerStartInfo.ArgumentList.Add($argument)
    }
    $observerProcess = [System.Diagnostics.Process]::Start($observerStartInfo)
    for ($attempt = 0; $attempt -lt 100 -and -not (Test-Path -LiteralPath $atomicReadyPath); $attempt++) {
        Start-Sleep -Milliseconds 20
    }
    Assert-True (Test-Path -LiteralPath $atomicReadyPath) "Atomisuusobserveri ei käynnistynyt."
    $atomicPublicationError = $null
    try {
        Publish-ProjectCheckRun -Context $atomicRun -Manifest $atomicManifest | Out-Null
    }
    catch {
        $atomicPublicationError = $_.Exception
    }
    finally {
        Set-Content -LiteralPath $atomicStopPath -Encoding ascii -Value "stop"
        if (-not $observerProcess.WaitForExit(5000)) {
            $observerProcess.Kill($true)
            $observerProcess.WaitForExit()
        }
        $observerProcess.Dispose()
        Stop-ProjectCheckRun -Context $atomicRun
    }

    # Rikkoontuminen: vanha flat-tiedosto siirretään pois ennen uuden atomista kohdevaihtoa.
    Assert-True ($null -ne $atomicPublicationError) "Lukittu väliaikaistiedosto ei keskeyttänyt julkaisua."
    Assert-Equal "PRESENT_ONLY" (Get-Content -Raw -LiteralPath $atomicResultPath) "Flat-kohde oli havaittavasti poissa vaihdon aikana."
    Assert-Equal "vanha-atominen-raportti" (Get-Content -Raw -LiteralPath $atomicTarget) "Keskeytynyt atominen vaihto muutti aiemman flat-tiedoston."
}
finally {
    Remove-TestDirectory -Path $atomicPublicationRoot
}

$publicationRecoveryRoot = New-TestDirectory -Name "project-check-publication-recovery"
try {
    $recoveryReports = Join-Path $publicationRecoveryRoot "reports"
    New-Item -ItemType Directory -Path $recoveryReports -Force | Out-Null
    $recoveryTarget = Join-Path $recoveryReports "lint.txt"
    $recoveryBackup = Join-Path $recoveryReports "lint.txt.backup.crash-run"
    $recoveryJournal = Join-Path $recoveryReports ".publication-journal.json"
    Set-Content -LiteralPath $recoveryTarget -Encoding utf8 -NoNewline -Value "uusi-keskeneräinen"
    Set-Content -LiteralPath $recoveryBackup -Encoding utf8 -NoNewline -Value "vanha-palautettava"
    Set-Content -LiteralPath (Join-Path $recoveryReports "latest.json") -Encoding utf8 -NoNewline -Value '{"runId":"old-run"}'
    Set-Content -LiteralPath $recoveryJournal -Encoding utf8 -NoNewline -Value @'
{
  "schemaVersion": 1,
  "runId": "crash-run",
  "originalError": "CANCELLED: alkuperäinen julkaisuvirhe",
  "records": [
    {
      "destination": "reports/lint.txt",
      "temporary": "reports/lint.txt.tmp.crash-run",
      "backup": "reports/lint.txt.backup.crash-run",
      "hadOriginal": true,
      "replaced": true
    }
  ]
}
'@

    $recoveryTargetLock = [System.IO.File]::Open(
        $recoveryTarget,
        [System.IO.FileMode]::Open,
        [System.IO.FileAccess]::Read,
        [System.IO.FileShare]::Read
    )
    $failedRecoveryError = $null
    $unexpectedRecoveryContext = $null
    try {
        try {
            $unexpectedRecoveryContext = Enter-ProjectCheckRun -ProjectRoot $publicationRecoveryRoot
        }
        catch {
            $failedRecoveryError = $_.Exception
        }
        finally {
            if ($null -ne $unexpectedRecoveryContext) {
                Stop-ProjectCheckRun -Context $unexpectedRecoveryContext
            }
        }

        # Rikkoontuminen: rollback-virhe peittää alkuperäisen julkaisuvirheen tai poistaa ainoan aiemman backupin.
        Assert-True ($null -ne $failedRecoveryError) "Lukittu rollback-kohde ei keskeyttänyt restart-palautusta."
        Assert-True $failedRecoveryError.Message.StartsWith("CANCELLED: alkuperäinen julkaisuvirhe", [System.StringComparison]::Ordinal) "Rollback-virhe peitti alkuperäisen julkaisuvirheen."
        Assert-Equal "vanha-palautettava" (Get-Content -Raw -LiteralPath $recoveryBackup) "Epäonnistunut rollback poisti palautettavan backupin."
        Assert-True (Test-Path -LiteralPath $recoveryJournal -PathType Leaf) "Epäonnistunut rollback poisti palautusjournalin."
    }
    finally {
        $recoveryTargetLock.Dispose()
    }

    # Rikkoontuminen: seuraava julkinen ajon aloitus ei viimeistele aiemmin epäonnistunutta palautusta.
    $recoveredRun = Enter-ProjectCheckRun -ProjectRoot $publicationRecoveryRoot
    try {
        Assert-Equal "vanha-palautettava" (Get-Content -Raw -LiteralPath $recoveryTarget) "Restart-palautus ei palauttanut aiempaa flat-tiedostoa."
        Assert-True (-not (Test-Path -LiteralPath $recoveryBackup)) "Onnistunut restart-palautus jätti backupin."
        Assert-True (-not (Test-Path -LiteralPath $recoveryJournal)) "Onnistunut restart-palautus jätti journalin."
    }
    finally {
        Stop-ProjectCheckRun -Context $recoveredRun
    }
}
finally {
    Remove-TestDirectory -Path $publicationRecoveryRoot
}

$configurationRoot = New-TestDirectory -Name "project-check-configuration"
try {
    $configurationDirectory = Join-Path $configurationRoot "config"
    New-Item -ItemType Directory -Path $configurationDirectory -Force | Out-Null
    $toolLockPath = Join-Path $configurationDirectory "tools.lock.json"
    $projectManifestPath = Join-Path $configurationDirectory "android-check.json"
    $exceptionsPath = Join-Path $configurationDirectory "check-exceptions.json"

    $validToolLock = @'
{
  "schemaVersion": 1,
  "artifacts": [
    {
      "id": "semgrep",
      "version": "1.2.3",
      "sourceUrl": "https://github.com/semgrep/semgrep/releases/download/v1.2.3/semgrep.exe",
      "artifactName": "semgrep.exe",
      "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      "os": ["windows"],
      "architectures": ["x64"],
      "versionCommand": ["semgrep", "--version"]
    }
  ]
}
'@
    $validProjectManifest = @'
{
  "schemaVersion": 1,
  "projects": [
    {
      "projectId": "example.android",
      "modules": [
        {
          "id": "app",
          "gradlePath": ":app",
          "type": "application",
          "variants": ["debug", "release"],
          "sourceSets": ["main", "test", "androidTest"],
          "tasks": {
            "build": ":app:assemble",
            "test": ":app:test",
            "lint": ":app:lint",
            "ktlint": ":app:ktlintCheck",
            "detekt": ":app:detekt",
            "stability": ":app:stabilityCheck"
          },
          "dependencyConfigurations": ["debugRuntimeClasspath", "releaseRuntimeClasspath"],
          "scopes": {
            "semgrep": ["app/src"],
            "mobsf": ["app/src"],
            "pmd": ["app/src/main"],
            "osv": ["gradle.lockfile"],
            "owasp": ["debugRuntimeClasspath"]
          }
        }
      ],
      "externalServices": [
        {
          "id": "github",
          "condition": {
            "field": "features.github",
            "operator": "equals",
            "value": true
          }
        }
      ],
      "reports": {
        "directory": "reports",
        "compatibilityFiles": ["lint.txt", "detekt.txt"]
      },
      "exceptions": {
        "registry": "config/check-exceptions.json"
      },
      "requiredPhases": ["build", "lint"],
      "optionalPhases": ["stability"]
    }
  ]
}
'@
    $validExceptions = @'
{
  "schemaVersion": 1,
  "exceptions": [
    {
      "tool": "semgrep",
      "ruleId": "kotlin.security.literal-check",
      "selector": {
        "type": "path",
        "value": "app/src/main/java/com/example/Safe.kt"
      },
      "justification": "Tarkka testiarvo ei sisällä tuotantosalaisuutta.",
      "owner": "security-team",
      "addedDate": "2026-01-01",
      "expiryDate": "2027-01-01",
      "trackingUrl": "https://example.com/issues/123"
    }
  ]
}
'@

    Set-Content -LiteralPath $toolLockPath -Encoding utf8 -NoNewline -Value $validToolLock
    Set-Content -LiteralPath $projectManifestPath -Encoding utf8 -NoNewline -Value $validProjectManifest
    Set-Content -LiteralPath $exceptionsPath -Encoding utf8 -NoNewline -Value $validExceptions

    # Rikkoontuminen: kelvolliset kirjaimelliset konfiguraatiot eivät lataudu yhtenä validoituna kokonaisuutena.
    $configuration = Import-ProjectCheckConfiguration -ProjectRoot $configurationRoot -AsOf ([dateonly]"2026-07-27")
    Assert-Equal "semgrep" $configuration.toolLock.artifacts[0].id "Työkalulukkoa ei ladattu."
    Assert-Equal "example.android" $configuration.projectManifest.projects[0].projectId "Projektimanifestia ei ladattu."
    Assert-Equal "kotlin.security.literal-check" $configuration.exceptions.exceptions[0].ruleId "Poikkeusrekisteriä ei ladattu."

    # Rikkoontuminen: JSON-arvo suoritetaan PowerShell-koodina latauksen aikana.
    $inertManifest = $validProjectManifest.Replace('"value": true', '"value": "$(Set-Content -LiteralPath config-executed.txt -Value owned)"')
    Set-Content -LiteralPath $projectManifestPath -Encoding utf8 -NoNewline -Value $inertManifest
    Push-Location $configurationRoot
    try {
        Import-AndroidCheckManifest -Path $projectManifestPath | Out-Null
    }
    finally {
        Pop-Location
    }
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $configurationRoot "config-executed.txt"))) "Konfiguraatio suoritti PowerShell-koodia."
    Set-Content -LiteralPath $projectManifestPath -Encoding utf8 -NoNewline -Value $validProjectManifest

    # Rikkoontuminen: virheellinen JSON hyväksytään konfiguraatioksi.
    Set-Content -LiteralPath $toolLockPath -Encoding utf8 -NoNewline -Value '{"schemaVersion":'
    Assert-Throws `
        -Script { Import-ProjectCheckToolLock -Path $toolLockPath } `
        -Pattern "CONFIG_INVALID/ERROR" `
        -Message "Virheellinen JSON hyväksyttiin."
    Set-Content -LiteralPath $toolLockPath -Encoding utf8 -NoNewline -Value $validToolLock

    # Rikkoontuminen: tuntematon skeemaversio hyväksytään.
    Set-Content -LiteralPath $toolLockPath -Encoding utf8 -NoNewline -Value $validToolLock.Replace('"schemaVersion": 1', '"schemaVersion": 99')
    Assert-Throws `
        -Script { Import-ProjectCheckToolLock -Path $toolLockPath } `
        -Pattern "CONFIG_INVALID/ERROR.*schemaVersion" `
        -Message "Tuntematon työkalulukon skeemaversio hyväksyttiin."
    Set-Content -LiteralPath $toolLockPath -Encoding utf8 -NoNewline -Value $validToolLock

    # Rikkoontuminen: päällekkäiset projekti-ID:t hyväksytään.
    $duplicateProjects = $validProjectManifest.Replace(
        '"projects": [',
        '"projects": [{"projectId":"example.android","modules":[],"externalServices":[],"reports":{"directory":"reports","compatibilityFiles":[]},"exceptions":{"registry":"config/check-exceptions.json"},"requiredPhases":["build"],"optionalPhases":[]},'
    )
    Set-Content -LiteralPath $projectManifestPath -Encoding utf8 -NoNewline -Value $duplicateProjects
    Assert-Throws `
        -Script { Import-AndroidCheckManifest -Path $projectManifestPath } `
        -Pattern "CONFIG_INVALID/ERROR.*projectId" `
        -Message "Päällekkäinen projectId hyväksyttiin."

    # Rikkoontuminen: päällekkäiset moduuli-ID:t hyväksytään.
    $duplicateModules = $validProjectManifest.Replace(
        '"modules": [',
        '"modules": [{"id":"app","gradlePath":":duplicate","type":"library","variants":["debug"],"sourceSets":["main"],"tasks":{"build":":duplicate:assemble","test":":duplicate:test","lint":":duplicate:lint","ktlint":":duplicate:ktlintCheck","detekt":":duplicate:detekt","stability":":duplicate:stabilityCheck"},"dependencyConfigurations":["debugRuntimeClasspath"],"scopes":{"semgrep":["duplicate/src"],"mobsf":["duplicate/src"],"pmd":["duplicate/src"],"osv":["gradle.lockfile"],"owasp":["debugRuntimeClasspath"]}},'
    )
    Set-Content -LiteralPath $projectManifestPath -Encoding utf8 -NoNewline -Value $duplicateModules
    Assert-Throws `
        -Script { Import-AndroidCheckManifest -Path $projectManifestPath } `
        -Pattern "CONFIG_INVALID/ERROR.*module.*id|CONFIG_INVALID/ERROR.*moduleId" `
        -Message "Päällekkäinen moduuli-ID hyväksyttiin."

    # Rikkoontuminen: Gradle-komentorivi hyväksytään yhden tehtäväpolun sijaan.
    $invalidTaskManifest = $validProjectManifest.Replace('"build": ":app:assemble"', '"build": "./gradlew :app:assemble"')
    Set-Content -LiteralPath $projectManifestPath -Encoding utf8 -NoNewline -Value $invalidTaskManifest
    Assert-Throws `
        -Script { Import-AndroidCheckManifest -Path $projectManifestPath } `
        -Pattern "CONFIG_INVALID/ERROR.*task" `
        -Message "Virheellinen tehtävädata hyväksyttiin."

    # Rikkoontuminen: projektin ulkopuolelle karkaava scope hyväksytään.
    $invalidScopeManifest = $validProjectManifest.Replace('"semgrep": ["app/src"]', '"semgrep": ["../outside"]')
    Set-Content -LiteralPath $projectManifestPath -Encoding utf8 -NoNewline -Value $invalidScopeManifest
    Assert-Throws `
        -Script { Import-AndroidCheckManifest -Path $projectManifestPath } `
        -Pattern "CONFIG_INVALID/ERROR.*scope" `
        -Message "Virheellinen scope-data hyväksyttiin."
    Set-Content -LiteralPath $projectManifestPath -Encoding utf8 -NoNewline -Value $validProjectManifest

    # Rikkoontuminen: vanhentunut poikkeus hyväksytään aktiiviseksi.
    $expiredExceptions = $validExceptions.Replace('"expiryDate": "2027-01-01"', '"expiryDate": "2026-01-02"')
    Set-Content -LiteralPath $exceptionsPath -Encoding utf8 -NoNewline -Value $expiredExceptions
    Assert-Throws `
        -Script { Import-ProjectCheckExceptions -Path $exceptionsPath -AsOf ([dateonly]"2026-07-27") } `
        -Pattern "CONFIG_INVALID/ERROR.*expired" `
        -Message "Vanhentunut poikkeus hyväksyttiin."

    # Rikkoontuminen: perusteluton tai omistajaton poikkeus hyväksytään.
    $ownerlessExceptions = $validExceptions.Replace('"owner": "security-team"', '"owner": ""')
    Set-Content -LiteralPath $exceptionsPath -Encoding utf8 -NoNewline -Value $ownerlessExceptions
    Assert-Throws `
        -Script { Import-ProjectCheckExceptions -Path $exceptionsPath -AsOf ([dateonly]"2026-07-27") } `
        -Pattern "CONFIG_INVALID/ERROR.*owner" `
        -Message "Omistajaton poikkeus hyväksyttiin."

    # Rikkoontuminen: koko polkuavaruuden tai sääntöperheen poikkeus hyväksytään.
    $broadExceptions = $validExceptions.Replace('"kotlin.security.literal-check"', '"kotlin.security.*"').Replace('"app/src/main/java/com/example/Safe.kt"', '"**/*"')
    Set-Content -LiteralPath $exceptionsPath -Encoding utf8 -NoNewline -Value $broadExceptions
    Assert-Throws `
        -Script { Import-ProjectCheckExceptions -Path $exceptionsPath -AsOf ([dateonly]"2026-07-27") } `
        -Pattern "CONFIG_INVALID/ERROR.*broad|CONFIG_INVALID/ERROR.*rule" `
        -Message "Liian laaja poikkeus hyväksyttiin."
    Set-Content -LiteralPath $exceptionsPath -Encoding utf8 -NoNewline -Value $validExceptions

    # Rikkoontuminen: PATH-työkalun toteutunut väärä versio hyväksytään lukon versioksi.
    $wrongVersionArtifact = [pscustomobject]@{
        id = "pwsh"
        version = "0.0.0-never"
        sourceUrl = "https://github.com/PowerShell/PowerShell/releases"
        artifactName = "pwsh.exe"
        sha256 = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        os = @("windows")
        architectures = @("x64")
        versionCommand = @("pwsh.exe", "-NoProfile", "-Command", '[Console]::Out.Write($PSVersionTable.PSVersion.ToString())')
    }
    Assert-Throws `
        -Script { Test-LockedPathToolVersion -Artifact $wrongVersionArtifact } `
        -Pattern "TOOL_VERSION_MISMATCH/ERROR" `
        -Message "Väärä PATH-työkaluversio hyväksyttiin."
}
finally {
    Remove-TestDirectory -Path $configurationRoot
}

Write-Output "ProjectCheckCore.Tests.ps1 OK"
