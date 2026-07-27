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

Write-Output "ProjectCheckCore.Tests.ps1 OK"
