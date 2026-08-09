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

$plan = Invoke-AndroidProjectCheck -Command "dependency-check" -Root "C:\Dev\fonecheck" -PlanOnly 6>&1 | Out-String

Assert-True ($plan -match [regex]::Escape(':app:dependencies[debugRuntimeClasspath]')) "Dependency-suunnitelmasta puuttuu debug runtime -scope."
Assert-True ($plan -match [regex]::Escape(':app:dependencies[releaseRuntimeClasspath]')) "Dependency-suunnitelmasta puuttuu release runtime -scope."
Assert-True ($plan -match '2700 seconds') "Dependency-suunnitelmasta puuttuu OWASP-ajon 2700 sekunnin aikaraja."

Write-Host "Dependency plan tests passed."
