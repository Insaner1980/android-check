$ErrorActionPreference = "Stop"

function Assert-True {
    param([bool]$Condition, [string]$Message)

    if (-not $Condition) {
        throw $Message
    }
}

$root = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $root "tools\AndroidProjectChecks.psm1"
Import-Module $modulePath -Force
$module = Get-Module AndroidProjectChecks

$patterns = & $module { Get-SecretScanExcludePatterns }
$normalized = $patterns -join "`n"

Assert-True ($normalized -match 'dependency-check-data') "Secret-scan ei ohita toisen skannerin paikallista tietokantaa."
Assert-True ($normalized -match 'reports') "Secret-scan ei ohita aiempia tarkistusraportteja."
Assert-True ($normalized -match 'verification-metadata') "Secret-scan ei ohita Gradlen koneellista tarkistussummametadataa."
Assert-True ($normalized -match '\.superpowers') "Secret-scan ei ohita paikallisia SDD-tyoartefakteja."

Write-Host "Secret exclusion tests passed."
