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
$codeQlDefinition = @($lock.tools | Where-Object { $_.id -eq "codeql" }) | Select-Object -First 1
Assert-True ($null -ne $codeQlDefinition) "CodeQL CLI puuttuu tyokalulukituksesta."
Assert-True ([bool]$codeQlDefinition.autoInstallDuringCheck) "Yhden komennon ql-sopimus vaatii CodeQL-bundlen automaattisen ensiasennuksen."
Assert-True ([bool]$codeQlDefinition.copyArchiveRoot) "CodeQL-asennuksen pitaa sailyttaa koko bundle, ei vain codeql.exe-tiedostoa."
Assert-True (-not [string]::IsNullOrWhiteSpace([string]$codeQlDefinition.windowsAmd64Sha256)) "CodeQL-bundlen SHA-256-lukitus puuttuu."
foreach ($definition in @($lock.tools | Where-Object { $_.id -ne "codeql" })) {
    $autoInstallProperty = $definition.PSObject.Properties["autoInstallDuringCheck"]
    Assert-True ($null -eq $autoInstallProperty -or -not [bool]$autoInstallProperty.Value) "Vain ql saa asentaa oman lukitun paikallistyokalunsa automaattisesti."
}

$plan = & (Join-Path $root "tools\Install-AndroidCheckTools.ps1") 6>&1 | Out-String
Assert-True ($plan -match "PLAN_ONLY") "Asennusskriptin oletustila ei ole muutoksia tekematon."
Assert-True ($plan -notmatch "ASENNETTU .+ ->") "PlanOnly ei saa asentaa tyokaluja."

$mobSfDefinition = @($lock.tools | Where-Object { $_.id -eq "mobsfscan" }) | Select-Object -First 1
$mobSfExecutable = Join-Path (Join-Path (Join-Path $root ".tools\mobsfscan") $mobSfDefinition.version) $mobSfDefinition.localExecutable
$mobSfRunnable = $false
if (Test-Path -LiteralPath $mobSfExecutable -PathType Leaf) {
    try {
        $mobSfVersionOutput = & $mobSfExecutable @($mobSfDefinition.versionArguments) 2>&1 | Out-String
        $mobSfRunnable = $LASTEXITCODE -eq 0 -and $mobSfVersionOutput -match [regex]::Escape([string]$mobSfDefinition.version)
    }
    catch {
        $mobSfRunnable = $false
    }
}
$expectedMobSfState = if ($mobSfRunnable) { "ASENNETTU" } elseif (Test-Path -LiteralPath $mobSfExecutable -PathType Leaf) { "RIKKI" } else { "PUUTTUU" }
Assert-True ($plan -match "mobsfscan $([regex]::Escape([string]$mobSfDefinition.version)): $expectedMobSfState") "Asennussuunnitelma ei erota toimivaa ja rikkoutunutta mobsfscan-asennusta."

$explicitPlan = & (Join-Path $root "tools\Install-AndroidCheckTools.ps1") -PlanOnly 6>&1 | Out-String
Assert-True ($explicitPlan -match "PLAN_ONLY") "Eksplisiittinen -PlanOnly ei toimi raporttien ohjeistamalla tavalla."
Assert-True ($explicitPlan -notmatch "ASENNETTU .+ ->") "Eksplisiittinen -PlanOnly ei saa asentaa tyokaluja."

$moduleSource = Get-Content -Raw -LiteralPath (Join-Path $root "tools\AndroidProjectChecks.psm1")
Assert-True (-not $moduleSource.Contains("Invoke-WebRequest")) "Tavallinen tarkistusmoduuli ei saa ladata tyokaluja."
Assert-True (-not $moduleSource.Contains("releases/latest")) "Tavallinen tarkistusmoduuli ei saa ratkaista latest-versiota."
Assert-True ($moduleSource -match "Resolve-CodeQlExecutableForCheck") "ql ei toteuta lukitun CodeQL-bundlen automaattista ensiasennusta."

Write-Output "ToolsLock.Tests.ps1 OK"
