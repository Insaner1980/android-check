#Requires -Version 5.1

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$workspaceRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $workspaceRoot "tools\AndroidProjectChecks.psm1"

function Assert-True {
    param(
        [Parameter(Mandatory)][bool]$Condition,
        [Parameter(Mandatory)][string]$Message
    )

    if (-not $Condition) {
        throw $Message
    }
}

function Get-Outcome {
    param(
        [int]$ExitCode = 0,
        [bool]$TimedOut = $false,
        [AllowEmptyString()][string]$StandardOutput = "[]",
        [AllowEmptyString()][string]$StandardError = ""
    )

    return & $module {
        param($Code, $Timeout, $Output, $ErrorText)
        Get-DependabotApiOutcome `
            -ExitCode $Code `
            -TimedOut $Timeout `
            -StandardOutput $Output `
            -StandardError $ErrorText
    } $ExitCode $TimedOut $StandardOutput $StandardError
}

Assert-True (Test-Path -LiteralPath $modulePath -PathType Leaf) "AndroidProjectChecks.psm1 puuttuu."
Import-Module $modulePath -Force
$module = Get-Module AndroidProjectChecks

$clean = Get-Outcome -StandardOutput "[]"
Assert-True ($clean.State -eq "CLEAN") "Tyhjä alerttitaulukko ei palauttanut CLEAN-tilaa."
Assert-True ($clean.ReasonCode -eq "NO_OPEN_DEPENDABOT_ALERTS") "Tyhjän alerttitaulukon reason code on väärä."

$cleanSlurpedPage = Get-Outcome -StandardOutput "[[]]"
Assert-True ($cleanSlurpedPage.State -eq "CLEAN") "Tyhjä --slurp-sivu ei palauttanut CLEAN-tilaa."

$alertJson = '[[{"number":17,"state":"open","dependency":{"package":{"ecosystem":"maven","name":"com.example:fixture"},"manifest_path":"gradle/libs.versions.toml"},"security_advisory":{"severity":"high"},"html_url":"https://github.example.test/alerts/17"}]]'
$findings = Get-Outcome -StandardOutput $alertJson
Assert-True ($findings.State -eq "FINDINGS") "Avoin Dependabot-alertti ei palauttanut FINDINGS-tilaa."
Assert-True ($findings.ReasonCode -eq "OPEN_DEPENDABOT_ALERTS") "Avoimen alertin reason code on väärä."
Assert-True (@($findings.Alerts).Count -eq 1) "Avoimen alertin määrä on väärä."

$timeout = Get-Outcome -TimedOut $true -ExitCode 2 -StandardOutput ""
Assert-True ($timeout.State -eq "ERROR" -and $timeout.ReasonCode -eq "TIMEOUT") "Timeout ei palauttanut ERROR/TIMEOUT-tilaa."

$disabled = Get-Outcome -ExitCode 1 -StandardOutput "" -StandardError "gh: Dependabot alerts are disabled for this repository (HTTP 404)"
Assert-True ($disabled.State -eq "NOT_APPLICABLE") "Nimenomainen disabled-vastaus ei palauttanut NOT_APPLICABLE-tilaa."
Assert-True ($disabled.ReasonCode -eq "DEPENDABOT_ALERTS_DISABLED") "Disabled-vastauksen reason code on väärä."

$unauthorized = Get-Outcome -ExitCode 1 -StandardOutput "" -StandardError "gh: Bad credentials (HTTP 401)"
Assert-True ($unauthorized.State -eq "ERROR" -and $unauthorized.ReasonCode -eq "GITHUB_AUTHENTICATION_FAILED") "HTTP 401 -tilaa ei luokiteltu oikein."

$forbidden = Get-Outcome -ExitCode 1 -StandardOutput "" -StandardError "gh: Resource not accessible by integration (HTTP 403)"
Assert-True ($forbidden.State -eq "ERROR" -and $forbidden.ReasonCode -eq "GITHUB_ACCESS_FORBIDDEN") "HTTP 403 -tilaa ei luokiteltu oikein."

$rateLimited = Get-Outcome -ExitCode 1 -StandardOutput "" -StandardError "gh: API rate limit exceeded (HTTP 403)"
Assert-True ($rateLimited.State -eq "ERROR" -and $rateLimited.ReasonCode -eq "GITHUB_RATE_LIMITED") "HTTP 403 rate limit -tilaa ei luokiteltu oikein."

$hiddenOrMissing = Get-Outcome -ExitCode 1 -StandardOutput "" -StandardError "gh: Not Found (HTTP 404)"
Assert-True ($hiddenOrMissing.State -eq "ERROR" -and $hiddenOrMissing.ReasonCode -eq "GITHUB_RESOURCE_NOT_FOUND_OR_HIDDEN") "Epäselvä HTTP 404 tulkittiin liian sallivasti."

$tooManyRequests = Get-Outcome -ExitCode 1 -StandardOutput "" -StandardError "gh: Too Many Requests (HTTP 429)"
Assert-True ($tooManyRequests.State -eq "ERROR" -and $tooManyRequests.ReasonCode -eq "GITHUB_RATE_LIMITED") "HTTP 429 -tilaa ei luokiteltu oikein."

$blankSuccess = Get-Outcome -StandardOutput ""
Assert-True ($blankSuccess.State -eq "ERROR" -and $blankSuccess.ReasonCode -eq "GITHUB_API_RESPONSE_EMPTY") "Tyhjä onnistumisvastaus ei pysähtynyt."

$invalidJson = Get-Outcome -StandardOutput "[not-json]"
Assert-True ($invalidJson.State -eq "ERROR" -and $invalidJson.ReasonCode -eq "GITHUB_API_RESPONSE_INVALID") "Viallinen JSON ei pysähtynyt."

$objectResponse = Get-Outcome -StandardOutput '{"message":"unexpected"}'
Assert-True ($objectResponse.State -eq "ERROR" -and $objectResponse.ReasonCode -eq "GITHUB_API_RESPONSE_INVALID") "JSON-objekti hyväksyttiin alerttitaulukkona."

$missingFields = Get-Outcome -StandardOutput '[{"number":1}]'
Assert-True ($missingFields.State -eq "ERROR" -and $missingFields.ReasonCode -eq "GITHUB_API_RESPONSE_INVALID") "Pakollisia alerttikenttiä puuttuva vastaus hyväksyttiin."

$closedAlertJson = $alertJson.Replace('"state":"open"', '"state":"dismissed"')
$inconsistent = Get-Outcome -StandardOutput $closedAlertJson
Assert-True ($inconsistent.State -eq "ERROR" -and $inconsistent.ReasonCode -eq "GITHUB_API_RESPONSE_INCONSISTENT") "Open-kyselyyn tullut suljettu alertti hyväksyttiin."

$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("android-check-dependabot-" + [guid]::NewGuid().ToString("N"))
try {
    $githubDirectory = Join-Path $tempRoot ".github"
    $reportsDirectory = Join-Path $tempRoot "reports"
    New-Item -ItemType Directory -Force -Path $githubDirectory, $reportsDirectory | Out-Null
    Set-Content -LiteralPath (Join-Path $githubDirectory "dependabot.yml") -Encoding utf8 -Value "version: 2"
    $context = [pscustomobject]@{
        Root = $tempRoot
        ReportsDir = $reportsDirectory
        RunId = "fixture"
        Config = [pscustomobject]@{ Name = "fixture" }
    }

    $integrationResult = & $module {
        param($Context)

        $script:dependabotFixtureQueue = [System.Collections.Generic.Queue[object]]::new()
        $script:dependabotFixtureQueue.Enqueue([pscustomobject]@{
            ExitCode = 0
            TimedOut = $false
            StandardOutput = "owner/repository`n"
            StandardError = ""
        })
        $script:dependabotFixtureQueue.Enqueue([pscustomobject]@{
            ExitCode = 0
            TimedOut = $false
            StandardOutput = "[[]]"
            StandardError = ""
        })
        function Resolve-LockedToolExecutable {
            param([string]$Id)
            return "gh-fixture.exe"
        }
        function Invoke-ManagedProcess {
            param($Executable, $Arguments, $WorkingDirectory, $Environment, $TimeoutSeconds, $StandardInput)
            return $script:dependabotFixtureQueue.Dequeue()
        }

        Invoke-DependabotCheckCommand -Context $Context
    } $context
    Assert-True ($integrationResult.State -eq "CLEAN") "Dependabot-komennon integraatio ei palauttanut CLEAN-tilaa."
    Assert-True ($integrationResult.ReasonCode -eq "NO_OPEN_DEPENDABOT_ALERTS") "Dependabot-komennon integraation reason code on väärä."
    $integrationReport = Get-Content -Raw -LiteralPath (Join-Path $reportsDirectory "dependabot.txt") -Encoding utf8
    Assert-True ($integrationReport -match "State: CLEAN") "Dependabot-raportista puuttuu koneellinen tila."
    Assert-True ($integrationReport -match "Reason code: NO_OPEN_DEPENDABOT_ALERTS") "Dependabot-raportista puuttuu reason code."

    $context.Config | Add-Member -NotePropertyName DependabotEnabled -NotePropertyValue $false
    $disabledByConfig = & $module {
        param($Context)

        function Resolve-LockedToolExecutable {
            throw "Dependabot-työkalua ei saa ratkaista, kun tarkistus ei ole sovellettavissa."
        }

        Invoke-DependabotCheckCommand -Context $Context
    } $context
    Assert-True ($disabledByConfig.State -eq "NOT_APPLICABLE") "Projektikohtaisesti käytöstä poistettu Dependabot ei palauttanut NOT_APPLICABLE-tilaa."
    Assert-True ($disabledByConfig.ReasonCode -eq "GITHUB_REPOSITORY_NOT_CONFIGURED") "Ei-sovellettavan Dependabot-tarkistuksen reason code on väärä."
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force
    }
}

Write-Output "DependabotCheck.Tests.ps1 OK"
