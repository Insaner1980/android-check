$ErrorActionPreference = "Stop"

function Assert-True {
    param([bool]$Condition, [string]$Message)

    if (-not $Condition) {
        throw $Message
    }
}

$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root "tools\AndroidProjectChecks.psm1") -Force

$plan = Invoke-AndroidProjectCheck -Command "android-check" -Root "C:\Dev\fonecheck" -PlanOnly 6>&1 | Out-String

Assert-True ($plan -match [regex]::Escape('config/semgrep/fonecheck-security.yml')) "Android-check-suunnitelma ei kerro projektin Semgrep-konfiguraatiota."
Assert-True ($plan -match 'mobsfscan') "Android-check-suunnitelmasta puuttuu mobsfscan."
Assert-True ($plan -match 'DeepSec is not included') "Android-check-suunnitelma ei rajaa DeepSecia pois."

Write-Host "Android check plan tests passed."
