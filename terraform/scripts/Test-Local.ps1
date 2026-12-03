[CmdletBinding()]
param(
    [switch]$Initialize,
    [string]$TerraformExecutable = 'terraform',
    [string]$ProviderCacheDirectory
)
$ErrorActionPreference = 'Stop'
$taskRoot = Split-Path -Parent $PSScriptRoot
$taskTerraform = (Get-Command $TerraformExecutable -ErrorAction Stop).Source
if ($ProviderCacheDirectory) {
    if (-not (Test-Path -LiteralPath $ProviderCacheDirectory)) { throw 'Provider cache directory does not exist.' }
    $env:TF_PLUGIN_CACHE_DIR = (Resolve-Path -LiteralPath $ProviderCacheDirectory).Path
}
$env:PATH = (Split-Path -Parent $taskTerraform) + [IO.Path]::PathSeparator + $env:PATH
& $taskTerraform "-chdir=$taskRoot" fmt -check -recursive
if ($LASTEXITCODE -ne 0) { throw 'Terraform formatting failed.' }
$taskRoots = @('bootstrap','modules/network','stacks/01-network','stacks/02-eks','stacks/05-edge','stacks/07-management','stacks/09-monitoring-storage','stacks/10-db-backup-storage','stacks/11-container-registry')
foreach ($taskRelative in $taskRoots) {
    $taskPath = Join-Path $taskRoot $taskRelative
    Write-Host "Checking $taskRelative"
    if ($Initialize) {
        & $taskTerraform "-chdir=$taskPath" init -backend=false -input=false -lockfile=readonly -no-color
        if ($LASTEXITCODE -ne 0) { throw "Init failed: $taskRelative" }
    }
    & $taskTerraform "-chdir=$taskPath" validate -no-color
    if ($LASTEXITCODE -ne 0) { throw "Validation failed: $taskRelative" }
    $taskTests = Join-Path $taskPath 'tests'
    if ((Test-Path -LiteralPath $taskTests) -and @(Get-ChildItem -LiteralPath $taskTests -Filter '*.tftest.hcl').Count -gt 0) {
        & $taskTerraform "-chdir=$taskPath" test -no-color
        if ($LASTEXITCODE -ne 0) { throw "Mock tests failed: $taskRelative" }
    }
}
& (Join-Path $taskRoot 'stacks/02-eks/tests/guardrails.ps1')
Write-Host 'Infrastructure checks passed. No AWS deployment or live health check was performed.'
