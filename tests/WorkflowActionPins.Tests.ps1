#Requires -Version 5.1

$ErrorActionPreference = "Stop"

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) {
        throw $Message
    }
}

$repositoryRoot = Split-Path -Parent $PSScriptRoot
$lockPath = Join-Path $repositoryRoot "config\github-actions.lock.json"
$lock = Get-Content -Raw -LiteralPath $lockPath -Encoding utf8 | ConvertFrom-Json
Assert-True ($lock.schemaVersion -eq 1) "GitHub Actions lock schema is unsupported."

$actionsByRepository = @{}
foreach ($action in @($lock.actions)) {
    Assert-True (-not [string]::IsNullOrWhiteSpace([string]$action.repository)) "Action repository is missing."
    Assert-True ([string]$action.sha -match '^[0-9a-f]{40}$') "Action SHA is not a full commit hash: $($action.repository)"
    Assert-True ([string]$action.version -match '^v[0-9]') "Action version is not a readable version tag: $($action.repository)"
    Assert-True ([Uri]::IsWellFormedUriString([string]$action.source, [UriKind]::Absolute)) "Action source URL is invalid: $($action.repository)"
    $actionsByRepository[[string]$action.repository.ToLowerInvariant()] = $action
}

$devRoot = Split-Path -Parent $repositoryRoot
$workflowCount = 0
$actionReferenceCount = 0
foreach ($projectName in @($lock.projects)) {
    $projectRoot = Join-Path $devRoot ([string]$projectName)
    $workflowRoot = Join-Path $projectRoot ".github\workflows"
    Assert-True (Test-Path -LiteralPath $workflowRoot -PathType Container) "Workflow directory is missing: $projectRoot"

    foreach ($workflow in Get-ChildItem -LiteralPath $workflowRoot -File | Where-Object { $_.Extension -in @(".yml", ".yaml") }) {
        $workflowCount++
        $lineNumber = 0
        foreach ($line in Get-Content -LiteralPath $workflow.FullName -Encoding utf8) {
            $lineNumber++
            if ($line -notmatch 'uses:\s*(?<Target>[^\s#]+)(?:\s*#\s*(?<Comment>.*))?$') {
                continue
            }
            $target = [string]$Matches.Target
            $comment = [string]$Matches.Comment
            if ($target.StartsWith("./") -or $target.StartsWith("docker://")) {
                continue
            }

            $actionReferenceCount++
            Assert-True ($target -match '^(?<Path>[^@]+)@(?<Ref>[^@]+)$') "Malformed action reference: $($workflow.FullName):$lineNumber"
            $actionPath = [string]$Matches.Path
            $reference = [string]$Matches.Ref
            $segments = @($actionPath -split '/')
            Assert-True ($segments.Count -ge 2) "Action repository cannot be resolved: $($workflow.FullName):$lineNumber"
            $repository = "$($segments[0])/$($segments[1])"
            $key = $repository.ToLowerInvariant()
            Assert-True $actionsByRepository.ContainsKey($key) "Action is not in github-actions.lock.json: $repository"

            $expected = $actionsByRepository[$key]
            Assert-True ($reference -ceq [string]$expected.sha) "Action is not pinned to the approved SHA at $($workflow.FullName):$lineNumber. Expected $($expected.sha), got $reference."
            Assert-True ($comment -match [regex]::Escape([string]$expected.version)) "Action comment does not match the approved tag at $($workflow.FullName):$lineNumber. Expected $($expected.version)."
        }
    }
}

Assert-True ($workflowCount -gt 0) "No workflows were inspected."
Assert-True ($actionReferenceCount -gt 0) "No external action references were inspected."

Write-Output "WorkflowActionPins.Tests.ps1 OK ($workflowCount workflows, $actionReferenceCount action references)"
