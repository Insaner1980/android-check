#Requires -Version 5.1

$ErrorActionPreference = "Stop"

$workspaceRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $workspaceRoot "tools\AndroidProjectChecks.psm1"
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("android-check-codeql-" + [guid]::NewGuid().ToString("N"))

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) {
        throw $Message
    }
}

function Assert-Equal {
    param($Expected, $Actual, [string]$Message)
    if ($Expected -ne $Actual) {
        throw "$Message Expected '$Expected', got '$Actual'."
    }
}

Import-Module $modulePath -Force
$androidModule = Get-Module AndroidProjectChecks

try {
    $sourcePath = Join-Path $tempRoot "app\src\main\java\Example.java"
    $reportsRoot = Join-Path $tempRoot "reports"
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $sourcePath) | Out-Null
    New-Item -ItemType Directory -Force -Path $reportsRoot | Out-Null
    Set-Content -LiteralPath $sourcePath -Encoding utf8 -Value "class Example {}"
    Set-Content -LiteralPath (Join-Path $tempRoot "gradlew.bat") -Encoding ascii -Value "@exit /b 0"

    $context = [pscustomobject]@{
        Root = $tempRoot
        ReportsRoot = $reportsRoot
        ReportsDir = Join-Path $reportsRoot "staging-1"
        RunId = "fixture-1"
        Config = [pscustomobject]@{
            Name = "codeql-fixture"
            BuildTasks = @(":app:assembleDebug")
        }
    }
    New-Item -ItemType Directory -Force -Path $context.ReportsDir | Out-Null
    $reportPath = Join-Path $context.ReportsDir "codeql.txt"
    Set-Content -LiteralPath $reportPath -Encoding utf8 -Value "fixture"
    $gitState = [pscustomobject]@{
        Executable = "git-fixture.exe"
        HeadSha = "0123456789012345678901234567890123456789"
        Dirty = $true
    }

    $first = & $androidModule {
        param($Context, $GitState, $ReportPath)

        function Resolve-CodeQlExecutableForCheck { return "codeql-fixture.exe" }
        function Get-GradleExecutable { return (Join-Path $Context.Root "gradlew.bat") }
        function Invoke-ManagedProcess {
            param($Executable, $Arguments, $WorkingDirectory, $Environment, $TimeoutSeconds, $StandardInput)
            if ($Executable -eq "git-fixture.exe") {
                return [pscustomobject]@{
                    ExitCode = 0
                    TimedOut = $false
                    StandardOutput = "app/src/main/java/Example.java$([char]0)"
                    StandardError = ""
                }
            }
            $script:CodeQlFixtureInvocations++
            if ($Arguments[0] -eq "database" -and $Arguments[1] -eq "analyze") {
                $outputArgument = @($Arguments | Where-Object { $_ -like "--output=*" }) | Select-Object -First 1
                $outputPath = ([string]$outputArgument).Substring("--output=".Length)
                [ordered]@{
                    version = "2.1.0"
                    runs = @(
                        [ordered]@{
                            tool = [ordered]@{ driver = [ordered]@{ name = "CodeQL" } }
                            results = @(
                                [ordered]@{
                                    ruleId = "java/fixture"
                                    message = [ordered]@{ text = "Fixture finding" }
                                    locations = @(
                                        [ordered]@{
                                            physicalLocation = [ordered]@{
                                                artifactLocation = [ordered]@{ uri = "app/src/main/java/Example.java" }
                                                region = [ordered]@{ startLine = 1 }
                                            }
                                        }
                                    )
                                }
                            )
                        }
                    )
                } | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $outputPath -Encoding utf8
            }
            return [pscustomobject]@{
                ExitCode = 0
                TimedOut = $false
                StandardOutput = "fixture ok"
                StandardError = ""
            }
        }

        $script:CodeQlFixtureInvocations = 0
        $result = Invoke-CodeQlLocalOutcome -Context $Context -GitState $GitState -ReportPath $ReportPath -VerifiedRemoteCodeQl
        [pscustomobject]@{ Result = $result; InvocationCount = $script:CodeQlFixtureInvocations }
    } $context $gitState $reportPath
    Assert-Equal "FINDINGS" $first.Result.State "Paikallinen CodeQL SARIF -loydos ei muuttunut FINDINGS-tilaksi."
    Assert-Equal 2 $first.InvocationCount "CodeQL-tietokannan luontia ja analyysia ei ajettu tasan kerran."
    Assert-True (Test-Path -LiteralPath (Join-Path $context.ReportsDir "codeql.sarif")) "Paikallinen CodeQL SARIF puuttuu."
    Assert-True (Test-Path -LiteralPath (Join-Path $reportsRoot ".codeql-cache\local-result.json")) "CodeQL-valimuistin metadata puuttuu."

    $context.ReportsDir = Join-Path $reportsRoot "staging-2"
    $context.RunId = "fixture-2"
    New-Item -ItemType Directory -Force -Path $context.ReportsDir | Out-Null
    $reportPath = Join-Path $context.ReportsDir "codeql.txt"
    Set-Content -LiteralPath $reportPath -Encoding utf8 -Value "fixture"
    $cached = & $androidModule {
        param($Context, $GitState, $ReportPath)

        function Resolve-CodeQlExecutableForCheck { throw "Valimuistiosuma ei saa kaynnistaa CodeQL:aa." }
        function Invoke-ManagedProcess {
            param($Executable, $Arguments, $WorkingDirectory, $Environment, $TimeoutSeconds, $StandardInput)
            if ($Executable -eq "git-fixture.exe") {
                return [pscustomobject]@{
                    ExitCode = 0
                    TimedOut = $false
                    StandardOutput = "app/src/main/java/Example.java$([char]0)"
                    StandardError = ""
                }
            }
            throw "Valimuistiosuma kaynnisti odottamattoman prosessin."
        }

        Invoke-CodeQlLocalOutcome -Context $Context -GitState $GitState -ReportPath $ReportPath -VerifiedRemoteCodeQl
    } $context $gitState $reportPath
    Assert-Equal "FINDINGS" $cached.State "Valimuisti ei sailyttanyt CodeQL-loydostilaa."
    Assert-Equal "LOCAL_CACHE_FINDINGS" $cached.ReasonCode "Muuttumaton input ei kayttanyt varmennettua CodeQL-valimuistia."
    Assert-True (Test-Path -LiteralPath (Join-Path $context.ReportsDir "codeql.sarif")) "Valimuistiosuma ei julkaissut SARIF-todistetta nykyajoon."

    $publicUse = & $androidModule {
        param($Context)
        function Resolve-LockedToolExecutable { return "gh-fixture.exe" }
        function Invoke-ManagedProcess {
            return [pscustomobject]@{
                ExitCode = 0
                TimedOut = $false
                StandardOutput = '{"nameWithOwner":"owner/public","visibility":"PUBLIC"}'
                StandardError = ""
            }
        }
        Assert-CodeQlLocalCliUseAllowed -Context $Context
        return "ALLOWED"
    } $context
    Assert-Equal "ALLOWED" $publicUse "Julkisen GitHub-repon paikallinen CodeQL-kaytto estettiin."

    $privateUseBlocked = $false
    try {
        & $androidModule {
            param($Context)
            function Resolve-LockedToolExecutable { return "gh-fixture.exe" }
            function Invoke-ManagedProcess {
                return [pscustomobject]@{
                    ExitCode = 0
                    TimedOut = $false
                    StandardOutput = '{"nameWithOwner":"owner/private","visibility":"PRIVATE"}'
                    StandardError = ""
                }
            }
            Assert-CodeQlLocalCliUseAllowed -Context $Context
        } $context
    }
    catch {
        $privateUseBlocked = $_.Exception.Message -match "ei ole julkinen"
    }
    Assert-True $privateUseBlocked "Lisensoimattoman yksityisrepon paikallinen CodeQL-kaytto ei pysahtynyt fail-closed."
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        $resolvedTempBase = (Resolve-Path -LiteralPath ([IO.Path]::GetTempPath())).Path
        $resolvedFixture = (Resolve-Path -LiteralPath $tempRoot).Path
        Assert-True ($resolvedFixture.StartsWith($resolvedTempBase, [StringComparison]::OrdinalIgnoreCase)) "Valiaikainen CodeQL-testihakemisto ei ole temp-hakemiston alla."
        Remove-Item -LiteralPath $resolvedFixture -Recurse -Force
    }
}

Write-Output "CodeQlCheck.Tests.ps1 OK"
