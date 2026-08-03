#Requires -Version 5.1

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$workspaceRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $workspaceRoot "tools\AndroidProjectChecks.psm1"
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("android-check-suppression-policy-" + [guid]::NewGuid().ToString("N"))

function Assert-True {
    param(
        [Parameter(Mandatory)][bool]$Condition,
        [Parameter(Mandatory)][string]$Message
    )

    if (-not $Condition) {
        throw $Message
    }
}

Assert-True (Test-Path -LiteralPath $modulePath -PathType Leaf) "AndroidProjectChecks.psm1 puuttuu."
Import-Module $modulePath -Force
$module = Get-Module AndroidProjectChecks

try {
    New-Item -ItemType Directory -Force -Path $tempRoot | Out-Null
    $osvPath = Join-Path $tempRoot "osv-scanner.toml"
    $owaspPath = Join-Path $tempRoot "dependency-check-suppressions.xml"
    $baselinePath = Join-Path $tempRoot "detekt-baseline.xml"
    $mobSfJsonPath = Join-Path $tempRoot "mobsfscan.json"
    Set-Content -LiteralPath (Join-Path $tempRoot "Existing.kt") -Encoding utf8 -Value "class Existing"

    Set-Content -LiteralPath $osvPath -Encoding utf8 -Value @(
        "[[PackageOverrides]]"
        'name = "com.example:fixture"'
        'version = "1.2.3"'
        'ecosystem = "Maven"'
        "vulnerability.ignore = true"
        "effectiveUntil = 2099-12-31"
        'reason = "Controlled false-positive fixture."'
    )
    $validOsv = & $module {
        param($Path)
        Get-OsvPackageOverrideConfigError -Path $Path
    } $osvPath
    Assert-True ([string]::IsNullOrWhiteSpace([string]$validOsv)) "Täsmällinen ja määräaikainen OSV PackageOverrides -poikkeus hylättiin."

    Set-Content -LiteralPath $osvPath -Encoding utf8 -Value @(
        "[[PackageOverrides]]"
        'name = "com.example:fixture"'
        'version = "1.2.3"'
        'ecosystem = "Maven"'
        "vulnerability.ignore = true"
        "effectiveUntil = 2099-12-31"
    )
    $missingOsvReason = & $module {
        param($Path)
        Get-OsvPackageOverrideConfigError -Path $Path
    } $osvPath
    Assert-True ($missingOsvReason -match "reason") "OSV PackageOverrides ilman perustelua ei pysähtynyt."

    Set-Content -LiteralPath $osvPath -Encoding utf8 -Value @(
        "[[PackageOverrides]]"
        'name = "com.example:fixture"'
        'version = "1.2.3"'
        'ecosystem = "Maven"'
        "vulnerability.ignore = true"
        'reason = "Controlled false-positive fixture."'
    )
    $missingOsvExpiry = & $module {
        param($Path)
        Get-OsvPackageOverrideConfigError -Path $Path
    } $osvPath
    Assert-True ($missingOsvExpiry -match "effectiveUntil") "OSV PackageOverrides ilman määräaikaa ei pysähtynyt."

    Set-Content -LiteralPath $osvPath -Encoding utf8 -Value @(
        "[[PackageOverrides]]"
        'name = "com.example:fixture"'
        'version = "1.2.3"'
        'ecosystem = "Maven"'
        "vulnerability.ignore = true"
        "effectiveUntil = 2026-01-01"
        'reason = "Controlled false-positive fixture."'
    )
    $expiredOsv = & $module {
        param($Path)
        Get-OsvPackageOverrideConfigError -Path $Path
    } $osvPath
    Assert-True ($expiredOsv -match "vanheni") "Vanhentunut OSV PackageOverrides ei pysähtynyt."

    Set-Content -LiteralPath $owaspPath -Encoding utf8 -Value @(
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<suppressions xmlns="https://jeremylong.github.io/DependencyCheck/dependency-suppression.1.4.xsd">'
        '  <suppress until="2099-12-31Z">'
        '    <notes>Controlled false-positive fixture.</notes>'
        '    <packageUrl>pkg:maven/com.example/fixture@1.2.3</packageUrl>'
        '    <cve>CVE-2099-0001</cve>'
        '  </suppress>'
        '</suppressions>'
    )
    $validOwasp = & $module {
        param($Path)
        Get-OwaspSuppressionConfigError -Path $Path
    } $owaspPath
    Assert-True ([string]::IsNullOrWhiteSpace([string]$validOwasp)) "Täsmällinen ja määräaikainen OWASP-suppressio hylättiin."

    Set-Content -LiteralPath $owaspPath -Encoding utf8 -Value @(
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<suppressions xmlns="https://jeremylong.github.io/DependencyCheck/dependency-suppression.1.4.xsd">'
        '  <suppress until="2099-12-31Z">'
        '    <packageUrl>pkg:maven/com.example/fixture@1.2.3</packageUrl>'
        '    <cve>CVE-2099-0001</cve>'
        '  </suppress>'
        '</suppressions>'
    )
    $missingOwaspReason = & $module {
        param($Path)
        Get-OwaspSuppressionConfigError -Path $Path
    } $owaspPath
    Assert-True ($missingOwaspReason -match "notes") "OWASP-suppressio ilman perustelua ei pysähtynyt."

    Set-Content -LiteralPath $owaspPath -Encoding utf8 -Value @(
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<suppressions xmlns="https://jeremylong.github.io/DependencyCheck/dependency-suppression.1.4.xsd">'
        '  <suppress>'
        '    <notes>Controlled false-positive fixture.</notes>'
        '    <packageUrl>pkg:maven/com.example/fixture@1.2.3</packageUrl>'
        '    <cve>CVE-2099-0001</cve>'
        '  </suppress>'
        '</suppressions>'
    )
    $missingOwaspExpiry = & $module {
        param($Path)
        Get-OwaspSuppressionConfigError -Path $Path
    } $owaspPath
    Assert-True ($missingOwaspExpiry -match "until") "OWASP-suppressio ilman määräaikaa ei pysähtynyt."

    Set-Content -LiteralPath $owaspPath -Encoding utf8 -Value @(
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<suppressions xmlns="https://jeremylong.github.io/DependencyCheck/dependency-suppression.1.4.xsd">'
        '  <suppress until="2026-01-01Z">'
        '    <notes>Controlled false-positive fixture.</notes>'
        '    <packageUrl>pkg:maven/com.example/fixture@1.2.3</packageUrl>'
        '    <cve>CVE-2099-0001</cve>'
        '  </suppress>'
        '</suppressions>'
    )
    $expiredOwasp = & $module {
        param($Path)
        Get-OwaspSuppressionConfigError -Path $Path
    } $owaspPath
    Assert-True ($expiredOwasp -match "vanheni") "Vanhentunut OWASP-suppressio ei pysähtynyt."

    Set-Content -LiteralPath $baselinePath -Encoding utf8 -Value @(
        '<?xml version="1.0"?>'
        '<SmellBaseline>'
        '  <ManuallySuppressedIssues/>'
        '  <CurrentIssues>'
        '    <ID>LongMethod:Existing.kt:fun existing</ID>'
        '  </CurrentIssues>'
        '</SmellBaseline>'
    )
    $validBaseline = & $module {
        param($Path, $Root)
        Get-DetektBaselineConfigError -Path $Path -Root $Root
    } $baselinePath $tempRoot
    Assert-True ([string]::IsNullOrWhiteSpace([string]$validBaseline)) "Olemassa olevaan lähdetiedostoon rajattu detekt-baseline hylättiin."

    Set-Content -LiteralPath $baselinePath -Encoding utf8 -Value @(
        '<?xml version="1.0"?>'
        '<SmellBaseline>'
        '  <ManuallySuppressedIssues/>'
        '  <CurrentIssues>'
        '    <ID>LongMethod:Removed.kt:fun removed</ID>'
        '  </CurrentIssues>'
        '</SmellBaseline>'
    )
    $worktreeSourceDirectory = Join-Path $tempRoot ".worktrees\old-checkout"
    New-Item -ItemType Directory -Force -Path $worktreeSourceDirectory | Out-Null
    Set-Content -LiteralPath (Join-Path $worktreeSourceDirectory "Removed.kt") -Encoding utf8 -Value "class Removed"
    $staleBaseline = & $module {
        param($Path, $Root)
        Get-DetektBaselineConfigError -Path $Path -Root $Root
    } $baselinePath $tempRoot
    Assert-True ($staleBaseline -match "Removed.kt") "Poistettuun lähdetiedostoon viittaava detekt-baseline ei pysähtynyt, kun samanniminen tiedosto oli vain .worktrees-hakemistossa."

    $mobSfFixture = [ordered]@{
        mobsfscan_version = "0.4.5"
        results = [ordered]@{
            android_task_hijacking2 = [ordered]@{
                files = @(
                    [ordered]@{ file_path = "app/src/main/AndroidManifest.xml" }
                )
                metadata = [ordered]@{ severity = "WARNING" }
            }
            android_webview_ignore_ssl = [ordered]@{
                files = @(
                    [ordered]@{ file_path = "app/src/main/java/com/example/WebView.kt" }
                )
                metadata = [ordered]@{ severity = "ERROR" }
            }
        }
        errors = @()
    }
    $mobSfFixture | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $mobSfJsonPath -Encoding utf8
    $mobSfExceptions = @(
        [pscustomobject]@{
            tool = "mobsfscan"
            rule = "android_task_hijacking2"
            findingPath = "app/src/main/AndroidManifest.xml"
        }
    )
    $filteredMobSf = & $module {
        param($Path, $Root, $Exceptions)
        Get-MobSfJsonSummary -JsonPath $Path -Root $Root -Exceptions $Exceptions
    } $mobSfJsonPath $tempRoot $mobSfExceptions
    Assert-True ($filteredMobSf.Valid) "Validi MobSF-fixture hylättiin."
    Assert-True ($filteredMobSf.RawFindingCount -eq 2) "MobSF-raakalöydösten määrä ei säilynyt suppressioiden rinnalla."
    Assert-True ($filteredMobSf.FindingCount -eq 1) "Täsmällisen MobSF-poikkeuksen ulkopuolinen löydös piilotettiin."
    Assert-True ($filteredMobSf.SuppressedCount -eq 1) "Täsmällistä MobSF-fixturea ei laskettu suppressioksi."

    $mobSfExceptions[0].findingPath = "app/src/main/OtherManifest.xml"
    $outsideMobSfScope = & $module {
        param($Path, $Root, $Exceptions)
        Get-MobSfJsonSummary -JsonPath $Path -Root $Root -Exceptions $Exceptions
    } $mobSfJsonPath $tempRoot $mobSfExceptions
    Assert-True ($outsideMobSfScope.FindingCount -eq 2) "Saman säännön eri tiedostossa oleva MobSF-löydös piilotettiin."
    Assert-True ($outsideMobSfScope.SuppressedCount -eq 0) "MobSF-poikkeus vuoti findingPath-rajauksen ulkopuolelle."

    $multiFileMobSfFixture = [ordered]@{
        mobsfscan_version = "0.4.5"
        results = [ordered]@{
            android_kotlin_hardcoded = [ordered]@{
                files = @(
                    [ordered]@{ file_path = "app/src/main/java/com/example/First.kt" }
                    [ordered]@{ file_path = "app/src/main/java/com/example/Second.kt" }
                )
                metadata = [ordered]@{ severity = "WARNING" }
            }
        }
        errors = @()
    }
    $multiFileMobSfFixture | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $mobSfJsonPath -Encoding utf8
    $multiFileMobSfExceptions = @(
        [pscustomobject]@{
            tool = "mobsfscan"
            rule = "android_kotlin_hardcoded"
            findingPath = "app/src/main/java/com/example/First.kt"
        }
        [pscustomobject]@{
            tool = "mobsfscan"
            rule = "android_kotlin_hardcoded"
            findingPath = "app/src/main/java/com/example/Second.kt"
        }
    )
    $fullySuppressedMultiFileMobSf = & $module {
        param($Path, $Root, $Exceptions)
        Get-MobSfJsonSummary -JsonPath $Path -Root $Root -Exceptions $Exceptions
    } $mobSfJsonPath $tempRoot $multiFileMobSfExceptions
    Assert-True ($fullySuppressedMultiFileMobSf.FindingCount -eq 0) "Saman MobSF-säännön useita täsmällisiä findingPath-poikkeuksia ei yhdistetty."
    Assert-True ($fullySuppressedMultiFileMobSf.RawFindingCount -eq 1) "Täysin suppressioitu MobSF-raakaryhmä katosi yhteenvedosta."
    Assert-True ($fullySuppressedMultiFileMobSf.SuppressedCount -eq 1) "Kokonaan täsmäpoikkeuksilla katettua MobSF-ryhmää ei laskettu suppressioksi."

    $partiallySuppressedMultiFileMobSf = & $module {
        param($Path, $Root, $Exceptions)
        Get-MobSfJsonSummary -JsonPath $Path -Root $Root -Exceptions $Exceptions
    } $mobSfJsonPath $tempRoot @($multiFileMobSfExceptions[0])
    Assert-True ($partiallySuppressedMultiFileMobSf.FindingCount -eq 1) "Osittain katettu MobSF-ryhmä piilotettiin."
    Assert-True ($partiallySuppressedMultiFileMobSf.SuppressedCount -eq 0) "Osittain katettu MobSF-ryhmä merkittiin virheellisesti suppressioksi."
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        $tempBase = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
        $resolved = [IO.Path]::GetFullPath($tempRoot)
        Assert-True ($resolved.StartsWith($tempBase, [StringComparison]::OrdinalIgnoreCase)) "Väliaikainen suppressiotestihakemisto karkasi temp-juuresta."
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}

Write-Host "SuppressionPolicy.Tests.ps1 OK"
