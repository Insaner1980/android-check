$ErrorActionPreference = 'Stop'

$workspaceRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $workspaceRoot 'tools\SonarProjectChecks.psm1'
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) "android-check-sonar-$([Guid]::NewGuid().ToString('N'))"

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

Assert-True (Test-Path -LiteralPath $modulePath -PathType Leaf) 'SonarProjectChecks.psm1 puuttuu.'
Import-Module $modulePath -Force

try {
    New-Item -ItemType Directory -Force -Path $tempRoot | Out-Null
    $fakeCliPath = Join-Path $tempRoot 'fake-sonar.ps1'
    Set-Content -LiteralPath $fakeCliPath -Encoding utf8 -Value @'
param(
    [Parameter(Mandatory)][ValidateSet('success', 'empty', 'failure', 'invalid', 'object', 'array', 'null', 'error', 'inconsistent')][string]$Mode,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Remaining
)

switch ($Mode) {
    'success' {
        Write-Output '{"total":1,"issues":[{"key":"ISSUE-1"}]}'
        exit 0
    }
    'empty' {
        Write-Output '{"total":0,"issues":[]}'
        exit 0
    }
    'failure' {
        [Console]::Error.WriteLine('controlled sonar failure')
        exit 7
    }
    'invalid' {
        Write-Output 'not-json'
        exit 0
    }
    'object' {
        Write-Output '{}'
        exit 0
    }
    'array' {
        Write-Output '[]'
        exit 0
    }
    'null' {
        Write-Output 'null'
        exit 0
    }
    'error' {
        Write-Output '{"error":"authentication failed"}'
        exit 0
    }
    'inconsistent' {
        Write-Output '{"total":2,"issues":[{"key":"ISSUE-1"}]}'
        exit 0
    }
}
'@

    $pwsh = (Get-Process -Id $PID).Path
    $reportPath = Join-Path $tempRoot 'sonar-issues.json'

    Set-Content -LiteralPath $reportPath -Encoding utf8 -Value 'STALE'
    $result =
        Invoke-SonarIssueExport `
            -Executable $pwsh `
            -Arguments @('-NoProfile', '-File', $fakeCliPath, 'success') `
            -WorkingDirectory $tempRoot `
            -ReportPath $reportPath `
            -TimeoutSeconds 30
    Assert-Equal 0 $result.ExitCode 'Onnistunut Sonar-export ei palauttanut nollaa.'
    $json = Get-Content -Raw -LiteralPath $reportPath | ConvertFrom-Json
    Assert-Equal 'ISSUE-1' $json.issues[0].key 'Onnistunut Sonar-export ei julkaissut nykyajon JSONia.'

    $emptyResult =
        Invoke-SonarIssueExport `
            -Executable $pwsh `
            -Arguments @('-NoProfile', '-File', $fakeCliPath, 'empty') `
            -WorkingDirectory $tempRoot `
            -ReportPath $reportPath `
            -TimeoutSeconds 30
    Assert-Equal 0 $emptyResult.ExitCode 'Tyhjä validi Sonar-envelope ei onnistunut.'
    $emptyJson = Get-Content -Raw -LiteralPath $reportPath | ConvertFrom-Json
    Assert-Equal 0 $emptyJson.total 'Tyhjän Sonar-envelopen total muuttui.'

    foreach ($mode in @('failure', 'invalid', 'object', 'array', 'null', 'error', 'inconsistent')) {
        Set-Content -LiteralPath $reportPath -Encoding utf8 -Value 'STALE'
        $exception =
            try {
                Invoke-SonarIssueExport `
                    -Executable $pwsh `
                    -Arguments @('-NoProfile', '-File', $fakeCliPath, $mode) `
                    -WorkingDirectory $tempRoot `
                    -ReportPath $reportPath `
                    -TimeoutSeconds 30
                $null
            }
            catch {
                $_
            }

        Assert-True ($null -ne $exception) "Sonar-exportin $mode-tila ei failannut."
        Assert-True (-not (Test-Path -LiteralPath $reportPath)) "Sonar-exportin $mode-tila jätti vanhan raportin käyttöön."
    }
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        $resolvedTempBase = (Resolve-Path -LiteralPath ([IO.Path]::GetTempPath())).Path
        $resolvedTempRoot = (Resolve-Path -LiteralPath $tempRoot).Path
        Assert-True ($resolvedTempRoot.StartsWith($resolvedTempBase, [StringComparison]::OrdinalIgnoreCase)) 'Sonar-testin temp-polku ei ole järjestelmän temp-hakemistossa.'
        Remove-Item -LiteralPath $resolvedTempRoot -Recurse -Force
    }
}

Write-Output 'SonarProjectChecks.Tests.ps1 OK'
