$ErrorActionPreference = "Stop"

function Assert-True {
    param([bool]$Condition, [string]$Message)

    if (-not $Condition) {
        throw $Message
    }
}

$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root "tools\AndroidProjectChecks.psm1") -Force

$plan = Invoke-AndroidProjectCheck -Command "codeql-check" -Root "C:\Dev\fonecheck" -PlanOnly 6>&1 | Out-String

Assert-True ($plan -match 'java-kotlin') "CodeQL-suunnitelmasta puuttuu tarkka kieliscope."
Assert-True ($plan -match 'network') "CodeQL-suunnitelma ei kerro verkkokäytöstä."
Assert-True ($plan -match 'licensed') "CodeQL-suunnitelmasta puuttuu paikallisen CLI-ajon lisenssiedellytys."
Assert-True ($plan -match [regex]::Escape('kotlin.compiler.execution.strategy=out-of-process')) "CodeQL-suunnitelma ei kerro Kotlin-extractorin prosessistrategiaa."
Assert-True ($plan -match 'src/main') "CodeQL-suunnitelma ei kerro tuotantolahteiden kattavuusportista."

Write-Host "CodeQL plan tests passed."
