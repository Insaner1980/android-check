[CmdletBinding(DefaultParameterSetName = "Plan")]
param(
    [string[]]$Tool,
    [Parameter(ParameterSetName = "Install")]
    [switch]$Install,
    [Parameter(ParameterSetName = "Plan")]
    [switch]$PlanOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$sharedRoot = Split-Path -Parent $PSScriptRoot
$lockPath = Join-Path $sharedRoot "config\tools.lock.json"
$toolsRoot = Join-Path $sharedRoot ".tools"
Import-Module (Join-Path $PSScriptRoot "CheckRuntime.psm1") -Force

function Get-Lock {
    $lock = Get-Content -Raw -LiteralPath $lockPath -Encoding utf8 | ConvertFrom-Json -ErrorAction Stop
    if ([int]$lock.schemaVersion -ne 1) {
        throw "Tuntematon tools.lock.json schemaVersion: $($lock.schemaVersion)"
    }
    return $lock
}

function Get-LocalToolState {
    param(
        [Parameter(Mandatory)]$Definition,
        [Parameter(Mandatory)][string]$Executable
    )

    if (-not (Test-Path -LiteralPath $Executable -PathType Leaf)) {
        return "PUUTTUU"
    }
    try {
        $versionResult = Invoke-ManagedProcess `
            -Executable $Executable `
            -Arguments @($Definition.versionArguments) `
            -WorkingDirectory $sharedRoot `
            -TimeoutSeconds 30
        $versionText = "$($versionResult.StandardOutput)`n$($versionResult.StandardError)"
        if ($versionResult.ExitCode -eq 0 -and $versionText -match [regex]::Escape([string]$Definition.version)) {
            return "ASENNETTU"
        }
    }
    catch {
    }
    return "RIKKI"
}

function Remove-StagingDirectory {
    param([Parameter(Mandatory)][string]$Path)

    $resolvedToolsRoot = [System.IO.Path]::GetFullPath($toolsRoot).TrimEnd("\", "/") + [System.IO.Path]::DirectorySeparatorChar
    $resolvedPath = [System.IO.Path]::GetFullPath($Path)
    if (-not $resolvedPath.StartsWith($resolvedToolsRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Valiaikaishakemisto ei ole .tools-hakemiston alla: $resolvedPath"
    }
    Remove-Item -LiteralPath $resolvedPath -Recurse -Force -ErrorAction SilentlyContinue
}

function Install-PinnedBinary {
    param([Parameter(Mandatory)]$Definition)

    if ([string]::IsNullOrWhiteSpace([string]$Definition.artifactUrl) -or
        [string]::IsNullOrWhiteSpace([string]$Definition.windowsAmd64Sha256)) {
        throw "Tyokalulla '$($Definition.id)' ei ole lukittua Windows-asennusartefaktia."
    }

    $destinationRoot = Join-Path (Join-Path $toolsRoot $Definition.id) $Definition.version
    $destinationExecutable = Join-Path $destinationRoot ([string]$Definition.localExecutable)
    $stagingRoot = Join-Path (Join-Path $toolsRoot ".staging") ([guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Force -Path $stagingRoot | Out-Null
    try {
        $downloadPath = Join-Path $stagingRoot "artifact"
        Invoke-WebRequest -Uri $Definition.artifactUrl -OutFile $downloadPath -UseBasicParsing
        $actualHash = (Get-FileHash -LiteralPath $downloadPath -Algorithm SHA256).Hash.ToLowerInvariant()
        $expectedHash = ([string]$Definition.windowsAmd64Sha256).ToLowerInvariant()
        if ($actualHash -ne $expectedHash) {
            throw "SHA256 ei tasmaa tyokalulle '$($Definition.id)': $actualHash"
        }

        $extractRoot = Join-Path $stagingRoot "extract"
        New-Item -ItemType Directory -Force -Path $extractRoot | Out-Null
        switch ([string]$Definition.archiveType) {
            "file" {
                New-Item -ItemType Directory -Force -Path (Split-Path -Parent $destinationExecutable) | Out-Null
                Copy-Item -LiteralPath $downloadPath -Destination $destinationExecutable -Force
            }
            "zip" {
                Expand-Archive -LiteralPath $downloadPath -DestinationPath $extractRoot -Force
                $relativeExecutable = ([string]$Definition.archiveExecutable).Replace("/", "\")
                $sourceExecutable = Get-ChildItem -LiteralPath $extractRoot -Recurse -File |
                    Where-Object {
                        $_.FullName.EndsWith($relativeExecutable, [System.StringComparison]::OrdinalIgnoreCase)
                    } |
                    Select-Object -First 1
                if ($null -eq $sourceExecutable) {
                    throw "Asennettava tiedosto puuttuu arkistosta: $relativeExecutable"
                }
                New-Item -ItemType Directory -Force -Path (Split-Path -Parent $destinationExecutable) | Out-Null
                if ($Definition.id -eq "pmd") {
                    $sourceRoot = Split-Path -Parent (Split-Path -Parent $sourceExecutable.FullName)
                    New-Item -ItemType Directory -Force -Path $destinationRoot | Out-Null
                    Get-ChildItem -LiteralPath $sourceRoot -Force |
                        Copy-Item -Destination $destinationRoot -Recurse -Force
                } else {
                    Copy-Item -LiteralPath $sourceExecutable.FullName -Destination $destinationExecutable -Force
                }
            }
            "tar.gz" {
                $tar = Get-Command tar -CommandType Application -ErrorAction SilentlyContinue
                if ($null -eq $tar) {
                    throw "tar puuttuu PATHista."
                }
                & $tar.Source "-xzf" $downloadPath "-C" $extractRoot
                if ($LASTEXITCODE -ne 0) {
                    throw "tar palautti virhekoodin $LASTEXITCODE."
                }
                $relativeExecutable = ([string]$Definition.archiveExecutable).Replace("/", "\")
                $sourceExecutable = Get-ChildItem -LiteralPath $extractRoot -Recurse -File |
                    Where-Object {
                        $_.FullName.EndsWith($relativeExecutable, [System.StringComparison]::OrdinalIgnoreCase)
                    } |
                    Select-Object -First 1
                if ($null -eq $sourceExecutable) {
                    throw "Asennettava tiedosto puuttuu tar-arkistosta: $relativeExecutable"
                }
                $copyArchiveRootProperty = $Definition.PSObject.Properties["copyArchiveRoot"]
                $copyArchiveRoot = $null -ne $copyArchiveRootProperty -and [bool]$copyArchiveRootProperty.Value
                if ($copyArchiveRoot) {
                    if (Test-Path -LiteralPath $destinationRoot) {
                        $resolvedToolsRoot = [System.IO.Path]::GetFullPath($toolsRoot).TrimEnd("\", "/") + [System.IO.Path]::DirectorySeparatorChar
                        $resolvedDestinationRoot = [System.IO.Path]::GetFullPath($destinationRoot)
                        if (-not $resolvedDestinationRoot.StartsWith($resolvedToolsRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
                            throw "Asennuskohde ei ole .tools-hakemiston alla: $resolvedDestinationRoot"
                        }
                        Remove-Item -LiteralPath $resolvedDestinationRoot -Recurse -Force
                    }
                    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $destinationRoot) | Out-Null
                    Move-Item -LiteralPath $extractRoot -Destination $destinationRoot
                }
                else {
                    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $destinationExecutable) | Out-Null
                    Copy-Item -LiteralPath $sourceExecutable.FullName -Destination $destinationExecutable -Force
                }
            }
            default {
                throw "Tuntematon archiveType '$($Definition.archiveType)'."
            }
        }
    }
    finally {
        Remove-StagingDirectory -Path $stagingRoot
    }

    Write-Output "ASENNETTU $($Definition.id) $($Definition.version) -> $destinationExecutable"
}

$lock = Get-Lock
$definitions = @($lock.tools)
$selectedTools = @($Tool | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
if ($selectedTools.Count -gt 0) {
    $unknown = @($selectedTools | Where-Object { $_ -notin @($definitions.id) })
    if ($unknown.Count -gt 0) {
        throw "Tuntematon tyokalu: $($unknown -join ', ')"
    }
    $definitions = @($definitions | Where-Object { $_.id -in $selectedTools })
}

foreach ($definition in $definitions) {
    $localExecutable = Join-Path (Join-Path (Join-Path $toolsRoot $definition.id) $definition.version) ([string]$definition.localExecutable)
    $artifactUrlProperty = $definition.PSObject.Properties["artifactUrl"]
    $installable = $null -ne $artifactUrlProperty -and -not [string]::IsNullOrWhiteSpace([string]$artifactUrlProperty.Value)
    $state = Get-LocalToolState -Definition $definition -Executable $localExecutable
    Write-Output "$($definition.id) $($definition.version): $state; installable=$installable; source=$($definition.source)"
    if ($Install) {
        if (-not $installable) {
            Write-Output "OHITA $($definition.id): hallitse pakettiversio erikseen projektin package managerilla."
            continue
        }
        Install-PinnedBinary -Definition $definition
    }
}

if (-not $Install) {
    Write-Output "PLAN_ONLY: tiedostoja ei ladattu eika asennettu. Kayta -Install vain erillisella luvalla."
}
