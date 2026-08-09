#Requires -Version 5.1

$ErrorActionPreference = "Stop"

$workspaceRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $workspaceRoot "tools\AndroidProjectChecks.psm1"
$invokeScriptPath = Join-Path $workspaceRoot "tools\InvokeProjectCheck.ps1"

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
        [Parameter(Mandatory)]$Expected,
        [Parameter(Mandatory)]$Actual,
        [Parameter(Mandatory)][string]$Message
    )

    if ($Expected -ne $Actual) {
        throw "$Message Expected: '$Expected'. Actual: '$Actual'."
    }
}

function Invoke-GitFixtureCommand {
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string[]]$Arguments
    )

    & git -C $Root @Arguments 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "Git-fixturekomento epäonnistui: git -C $Root $($Arguments -join ' ')"
    }
}

Assert-True (Test-Path -LiteralPath $modulePath -PathType Leaf) "AndroidProjectChecks.psm1 puuttuu."
Assert-True (Test-Path -LiteralPath $invokeScriptPath -PathType Leaf) "InvokeProjectCheck.ps1 puuttuu."

Import-Module $modulePath -Force
$androidModule = Get-Module AndroidProjectChecks
$invokeCommand = Get-Command Invoke-AndroidProjectCheck -ErrorAction Stop
$invokeScriptCommand = Get-Command $invokeScriptPath -ErrorAction Stop
$moduleSource = Get-Content -Raw -LiteralPath $modulePath

Assert-True ($invokeCommand.Parameters.ContainsKey("History")) "Invoke-AndroidProjectCheck ei tarjoa eksplisiittistä -History-valintaa."
Assert-True ($invokeScriptCommand.Parameters.ContainsKey("History")) "InvokeProjectCheck.ps1 ei välitä -History-valintaa."
Assert-True ($moduleSource -match 'Invoke-SecretScanCommand\s+-Context\s+\$context\s+-History(?:\s|$)') "Secret-scanin varsinainen suorituspolku ei pakota Git-historiaa oletuksena mukaan."

$defaultPlan = Invoke-AndroidProjectCheck -Command "secret-scan" -Root "C:\Dev\dBcheck" -PlanOnly 6>&1 | Out-String
$historyPlan = Invoke-AndroidProjectCheck -Command "secret-scan" -Root "C:\Dev\dBcheck" -PlanOnly -History 6>&1 | Out-String
$invalidHistoryPlan = Invoke-AndroidProjectCheck -Command "lint-check" -Root "C:\Dev\dBcheck" -PlanOnly -History 6>&1 | Out-String
Assert-True ($defaultPlan -match "working tree") "Secret-scanin oletusrajaa ei dokumentoida PlanOnly-tulosteessa."
Assert-True ($defaultPlan -match "gitleaks history") "Secret-scanin oletuksesta puuttuu Gitleaksin Git-historia."
Assert-True ($defaultPlan -match "trufflehog history") "Secret-scanin oletuksesta puuttuu TruffleHogin Git-historia."
Assert-True ($defaultPlan -match "archive depth 2") "Secret-scanin oletuksesta puuttuu Gitleaksin arkistokattavuus."
Assert-True ($defaultPlan -match "binaries and archives included") "Secret-scanin oletuksesta puuttuu TruffleHogin binääri- ja arkistokattavuus."
Assert-True ($defaultPlan -match "redacted" -and $defaultPlan -match "Raw") "Secret-scanin suunnitelma ei kerro, että secret-arvot ja Raw-kentat poistetaan raporteista."
Assert-True ($defaultPlan -match "scanner runtime/data/reports") "Secret-scanin suunnitelma ei kerro skanneridatan ja aiempien raporttien poissulusta."
Assert-True ($historyPlan -match "gitleaks history") "History-suunnitelmasta puuttuu Gitleaksin Git-historia."
Assert-True ($historyPlan -match "trufflehog history") "History-suunnitelmasta puuttuu TruffleHogin Git-historia."
Assert-True ($invalidHistoryPlan -match "HISTORY_SCOPE_INVALID") "-History pitää hylätä muilta kuin secret-scan- ja security-check-komennoilta."

$tempRootBase = [IO.Path]::GetTempPath()
$fixtureRoot = Join-Path $tempRootBase "android-check-secret-history-$([guid]::NewGuid().ToString('N'))"
$reportsDir = Join-Path $fixtureRoot "reports"
$rng = [Security.Cryptography.RandomNumberGenerator]::Create()
try {
    New-Item -ItemType Directory -Force -Path $fixtureRoot, $reportsDir | Out-Null
    Invoke-GitFixtureCommand -Root $fixtureRoot -Arguments @("init", "--quiet")
    Invoke-GitFixtureCommand -Root $fixtureRoot -Arguments @("config", "user.email", "android-check-fixture@example.invalid")
    Invoke-GitFixtureCommand -Root $fixtureRoot -Arguments @("config", "user.name", "Android Check Fixture")

    $accessSuffixBytes = New-Object byte[] 16
    $secretBytes = New-Object byte[] 30
    $rng.GetBytes($accessSuffixBytes)
    $rng.GetBytes($secretBytes)
    $accessAlphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
    $accessSuffix = -join ($accessSuffixBytes | ForEach-Object { $accessAlphabet[[int]$_ % $accessAlphabet.Length] })
    $fixtureAccessKey = "AKIA$accessSuffix"
    $fixtureSecretKey = [Convert]::ToBase64String($secretBytes)
    $fixtureText = @(
        "aws_access_key_id = $fixtureAccessKey"
        "aws_secret_access_key = $fixtureSecretKey"
    )

    $fixturePath = Join-Path $fixtureRoot "removed-credential.properties"
    Set-Content -LiteralPath $fixturePath -Encoding ascii -Value $fixtureText
    Invoke-GitFixtureCommand -Root $fixtureRoot -Arguments @("add", "removed-credential.properties")
    Invoke-GitFixtureCommand -Root $fixtureRoot -Arguments @("commit", "--quiet", "-m", "Lisää historiafixture")

    Set-Content -LiteralPath $fixturePath -Encoding ascii -Value "credential_removed=true"
    Invoke-GitFixtureCommand -Root $fixtureRoot -Arguments @("add", "removed-credential.properties")
    Invoke-GitFixtureCommand -Root $fixtureRoot -Arguments @("commit", "--quiet", "-m", "Poista historiafixture")

    $context = [pscustomobject]@{
        Root = $fixtureRoot
        ReportsRoot = $reportsDir
        ReportsDir = $reportsDir
        RunId = "secret-history-fixture"
        Config = [pscustomobject]@{ Name = "secret-history-fixture" }
    }

    $gitleaksResult = & $androidModule {
        param($Context)
        Invoke-GitleaksHistoryScan -Context $Context
    } $context
    $truffleHogResult = & $androidModule {
        param($Context)
        Invoke-TruffleHogHistoryScan -Context $Context
    } $context

    Assert-Equal "FINDINGS" $gitleaksResult.State "Gitleaks ei löytänyt vain aiemmassa commitissa olevaa fixturea."
    Assert-Equal "FINDINGS" $truffleHogResult.State "TruffleHog ei löytänyt vain aiemmassa commitissa olevaa fixturea."

    $publishedReportText = Get-ChildItem -LiteralPath $reportsDir -File |
        ForEach-Object { Get-Content -Raw -LiteralPath $_.FullName } |
        Out-String
    Assert-True ($publishedReportText -match '--max-archive-depth\s+2') "Gitleaksin historia-ajosta puuttuu arkistokattavuus."
    Assert-True ($publishedReportText -match '--max-decode-depth\s+2') "Gitleaksin historia-ajosta puuttuu enkoodatun sisällön kattavuus."
    Assert-True ($publishedReportText -notmatch '--force-skip-(binaries|archives)') "TruffleHogin historia-ajo ohittaa yhä binäärit tai arkistot."
    Assert-True (-not $publishedReportText.Contains($fixtureAccessKey)) "Julkaistava historia-raportti vuotaa access key -raakaarvon."
    Assert-True (-not $publishedReportText.Contains($fixtureSecretKey)) "Julkaistava historia-raportti vuotaa secret key -raakaarvon."
    Assert-True ($publishedReportText -notmatch '"Raw(V2)?"\s*:') "Julkaistava historia-raportti sisältää TruffleHogin Raw-kentän."

    $historyTempFiles = @(Get-ChildItem -LiteralPath $fixtureRoot -Recurse -File -Force |
        Where-Object { $_.Name -match "history-raw|gitleaks-history.+tmp" })
    Assert-Equal 0 $historyTempFiles.Count "Raaka historia-raportti jäi levylle testiajon jälkeen."
}
finally {
    $rng.Dispose()
    if (Test-Path -LiteralPath $fixtureRoot) {
        $resolvedTempRootBase = (Resolve-Path -LiteralPath $tempRootBase).Path
        $resolvedFixtureRoot = (Resolve-Path -LiteralPath $fixtureRoot).Path
        Assert-True ($resolvedFixtureRoot.StartsWith($resolvedTempRootBase, [StringComparison]::OrdinalIgnoreCase)) "Väliaikainen testihakemisto ei ole temp-hakemiston alla."
        Remove-Item -LiteralPath $resolvedFixtureRoot -Recurse -Force
    }
}

Write-Host "SecretHistory.Tests.ps1 OK"
