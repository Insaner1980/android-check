$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

function Assert-True {
    param([Parameter(Mandatory)][bool]$Condition, [Parameter(Mandatory)][string]$Message)
    if (-not $Condition) {
        throw $Message
    }
}

$root = Split-Path -Parent $PSScriptRoot
$lockPath = Join-Path $root "config\tools.lock.json"
$lock = Get-Content -Raw -LiteralPath $lockPath -Encoding utf8 | ConvertFrom-Json
Assert-True ([int]$lock.schemaVersion -eq 1) "Tyokalulukituksen skeema ei ole tuettu."
Assert-True (-not [bool]$lock.installDuringChecks) "Tavalliset tarkistusajot eivat saa asentaa tyokaluja."

$ids = @($lock.tools.id)
Assert-True ($ids.Count -eq @($ids | Sort-Object -Unique).Count) "Tyokalulukituksessa on duplikaatti-ID."
foreach ($definition in @($lock.tools)) {
    Assert-True (-not [string]::IsNullOrWhiteSpace([string]$definition.version)) "Tyokalulta '$($definition.id)' puuttuu versio."
    Assert-True ([uri]::IsWellFormedUriString([string]$definition.source, [uriKind]::Absolute)) "Tyokalulta '$($definition.id)' puuttuu virallinen lahde."
}

$plan = & (Join-Path $root "tools\Install-AndroidCheckTools.ps1") 6>&1 | Out-String
Assert-True ($plan -match "PLAN_ONLY") "Asennusskriptin oletustila ei ole muutoksia tekematon."
Assert-True ($plan -notmatch "ASENNETTU .+ ->") "PlanOnly ei saa asentaa tyokaluja."

$explicitPlan = & (Join-Path $root "tools\Install-AndroidCheckTools.ps1") -PlanOnly 6>&1 | Out-String
Assert-True ($explicitPlan -match "PLAN_ONLY") "Eksplisiittinen -PlanOnly ei toimi raporttien ohjeistamalla tavalla."
Assert-True ($explicitPlan -notmatch "ASENNETTU .+ ->") "Eksplisiittinen -PlanOnly ei saa asentaa tyokaluja."

$moduleSource = Get-Content -Raw -LiteralPath (Join-Path $root "tools\AndroidProjectChecks.psm1")
Assert-True (-not $moduleSource.Contains("Invoke-WebRequest")) "Tavallinen tarkistusmoduuli ei saa ladata tyokaluja."
Assert-True (-not $moduleSource.Contains("releases/latest")) "Tavallinen tarkistusmoduuli ei saa ratkaista latest-versiota."

Write-Output "ToolsLock.Tests.ps1 OK"
