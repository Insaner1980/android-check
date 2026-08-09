$ErrorActionPreference = "Stop"

function Assert-True {
    param(
        [bool]$Condition,
        [string]$Message
    )

    if (-not $Condition) {
        throw $Message
    }
}

$root = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $root "tools\AndroidProjectChecks.psm1"
$launcherPath = Join-Path $root "tools\Invoke-MobSfScan.py"
$moduleSource = Get-Content -LiteralPath $modulePath -Raw

Assert-True (Test-Path -LiteralPath $launcherPath -PathType Leaf) "Windows-MobSF-kaynnistin puuttuu."
Assert-True ($moduleSource -match "Resolve-LockedToolExecutable -Id 'semgrep'") "MobSF Windows -ajo ei kayta lukittua Semgrep-versiota."
Assert-True ($moduleSource -match [regex]::Escape('Invoke-MobSfScan.py')) "MobSF Windows -ajo ei kayta yhteensopivuuskaynnistinta."
Assert-True ($moduleSource -match [regex]::Escape('venv\Scripts\python.exe')) "MobSF Windows -ajo ei kayta MobSF:n omaa Python-ymparistoa."
Assert-True ($moduleSource -match 'SuppressionCount \$mobSfSummary\.SuppressedCount') "MobSF-suppressiot luokitellaan virheellisesti yhteenvedon varoituksiksi."
Assert-True ($moduleSource -match 'FindingCount \$mobSfSummary\.FindingCount') "MobSF-loydosmaara ei vality yhteiseen ajomanifestiin."

$pythonTest = Join-Path $PSScriptRoot "MobSfWindows.Tests.py"
& python $pythonTest
Assert-True ($LASTEXITCODE -eq 0) "MobSF:n Windows-kaynnistimen regressiotestit eivat lapaisseet."

Write-Host "MobSF Windows tests passed."
