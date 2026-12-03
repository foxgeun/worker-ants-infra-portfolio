$ErrorActionPreference='Stop'
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('retained-ip-deploy-' + [guid]::NewGuid().ToString('N'))
$originalLocation=(Get-Location).Path
$originalProfile=$env:AWS_PROFILE
New-Item -ItemType Directory -Path (Join-Path $fixture 'scripts') -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $PSScriptRoot '../deploy-all.ps1') -Destination (Join-Path $fixture 'deploy-all.ps1')
# This test covers ordering; real trust validation is exercised by monitoring-connection.ps1.
@'
function Get-TeamMonitoringCluster {
    $global:RetainedDeployCalls.Add('monitoring/issuer')
    return @{identity=@{oidc=@{issuer='https://oidc.eks.ap-northeast-2.amazonaws.com/id/TEST'}}}
}
function Assert-TeamMonitoringConnection {
    param([string]$ExpectedIssuer)
    if($ExpectedIssuer -cne 'https://oidc.eks.ap-northeast-2.amazonaws.com/id/TEST'){throw 'EKS issuer was not passed to monitoring verification.'}
    $global:RetainedDeployCalls.Add('monitoring/verify')
}
'@ | Set-Content -LiteralPath (Join-Path $fixture 'scripts/Monitoring-Storage.ps1')
@'
param([string]$Profile,[switch]$Preflight)
if($Profile -cne 'test-team'){throw 'Selected profile was lost.'}
$global:RetainedDeployCalls.Add($(if($Preflight){'secrets/preflight'}else{'secrets/restore'}))
'@ | Set-Content -LiteralPath (Join-Path $fixture 'scripts/Restore-DbSecrets.ps1')
foreach($stack in @('01-network','02-eks','09-monitoring-storage','07-management')){
    $path=Join-Path $fixture "stacks/$stack"
    New-Item -ItemType Directory -Path $path -Force | Out-Null
    'mock backend' | Set-Content -LiteralPath (Join-Path $path 'backend.hcl')
}
function aws {throw 'AWS must not be called in this test.'}
function terraform {
    if($env:AWS_PROFILE -cne 'test-team'){throw 'Terraform did not use the selected profile.'}
    $stack=Split-Path -Leaf (Get-Location).Path
    $global:RetainedDeployCalls.Add("$stack/$($args[0])")
    $global:LASTEXITCODE=0
    if($global:RetainedDeployFailure -and $stack -eq '09-monitoring-storage' -and $args[0] -eq 'apply'){$global:LASTEXITCODE=1}
}
try {
    $env:AWS_PROFILE='original-profile'
    $global:RetainedDeployCalls=[Collections.Generic.List[string]]::new()
    $global:RetainedDeployFailure=$false
    & (Join-Path $fixture 'deploy-all.ps1') -Profile test-team
    $expected='secrets/preflight,01-network/init,01-network/apply,02-eks/init,02-eks/apply,09-monitoring-storage/init,monitoring/issuer,09-monitoring-storage/apply,monitoring/verify,07-management/init,07-management/apply,secrets/restore'
    if(($global:RetainedDeployCalls -join ',') -cne $expected){throw 'FAIL: monitoring IAM must be refreshed after EKS and before bastion/app restoration.'}
    if($env:AWS_PROFILE -cne 'original-profile' -or (Get-Location).Path -cne $originalLocation){throw 'Profile or working directory was not restored.'}
    Write-Host 'PASS ordered infrastructure, monitoring IAM and Secret restoration'

    $global:RetainedDeployCalls.Clear()
    $global:RetainedDeployFailure=$true
    $caught=$false
    try {& (Join-Path $fixture 'deploy-all.ps1') -Profile test-team} catch {
        if($_.Exception.Message -notlike '*Terraform apply failed in 09-monitoring-storage*'){throw}
        $caught=$true
    }
    if(-not $caught -or @($global:RetainedDeployCalls | Where-Object {$_ -like '07-management/*' -or $_ -in @('secrets/restore','monitoring/verify')}).Count){throw 'Monitoring failure did not stop later recovery.'}
    if($env:AWS_PROFILE -cne 'original-profile' -or (Get-Location).Path -cne $originalLocation){throw 'Failure did not restore local environment.'}
    Write-Host 'PASS monitoring failure stops bastion and Secret restoration'

    $global:RetainedDeployCalls.Clear()
    Remove-Item -LiteralPath (Join-Path $fixture 'stacks/09-monitoring-storage/backend.hcl')
    $caught=$false
    try {& (Join-Path $fixture 'deploy-all.ps1') -Profile test-team} catch {
        if($_.Exception.Message -notlike '*Missing backend.hcl for 09-monitoring-storage*'){throw}
        $caught=$true
    }
    if(-not $caught -or $global:RetainedDeployCalls.Count){throw 'Missing monitoring backend did not stop before any infrastructure work.'}
    Write-Host 'PASS missing monitoring backend stops before AWS/Terraform calls'
} finally {
    $env:AWS_PROFILE=$originalProfile
    Set-Location -LiteralPath $originalLocation
    $resolved=[IO.Path]::GetFullPath($fixture)
    $tempRoot=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')+'\'
    if(-not $resolved.StartsWith($tempRoot,[StringComparison]::OrdinalIgnoreCase) -or (Split-Path -Leaf $resolved) -notlike 'retained-ip-deploy-*'){throw 'Unexpected test cleanup path.'}
    Remove-Item -LiteralPath $resolved -Recurse -Force
    Remove-Variable -Name RetainedDeployCalls,RetainedDeployFailure -Scope Global -ErrorAction SilentlyContinue
}
