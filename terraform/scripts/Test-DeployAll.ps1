$ErrorActionPreference='Stop'
$source=Join-Path $PSScriptRoot '../deploy-all.ps1'
$testRoot=Join-Path $PSScriptRoot ('../.local/deploy-test-'+[Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $testRoot -Force | Out-Null
Copy-Item -LiteralPath $source -Destination (Join-Path $testRoot 'deploy-all.ps1')
foreach($stack in @('01-network','02-eks','09-monitoring-storage','07-management')) {
    $path=Join-Path $testRoot ('stacks/'+$stack)
    New-Item -ItemType Directory -Path $path -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $path 'backend.hcl') -Value '# Mock only'
}
New-Item -ItemType Directory -Path (Join-Path $testRoot 'scripts') -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Monitoring-Storage.ps1') -Destination (Join-Path $testRoot 'scripts/Monitoring-Storage.ps1')
@'
param([string]$Profile,[switch]$Preflight)
if($Preflight){
    if($global:DeployTestWrongAccount){throw 'Wrong AWS account'}
    $global:DeployTestProfiles.Add('preflight:'+ $Profile)
}else{
    $global:DeployTestProfiles.Add('restore:'+ $Profile+':'+$env:AWS_PROFILE)
    if($global:DeployTestRestoreFailure){throw 'DB Secret restore stopped safely'}
}
'@ | Set-Content -LiteralPath (Join-Path $testRoot 'scripts/Restore-DbSecrets.ps1')
$original=Get-Location
$oldProfile=$env:AWS_PROFILE
$global:DeployTestCalls=[Collections.Generic.List[string]]::new()
$global:DeployTestProfiles=[Collections.Generic.List[string]]::new()
$global:DeployTestWrongAccount=$false
$global:DeployTestRestoreFailure=$false
$global:DeployTestFailAt=0
$global:DeployTestMonitoringFailure=$false
$global:DeployTestRoles=[Collections.Generic.List[string]]::new()
function aws {
    $global:LASTEXITCODE=0
    $issuer='oidc.eks.ap-northeast-2.amazonaws.com/id/TEST'
    if($args[0] -eq 'eks'){
        return (@{cluster=@{arn='arn:aws:eks:ap-northeast-2:123456789012:cluster/worker-ants-dev';status='ACTIVE';identity=@{oidc=@{issuer="https://$issuer"}}}} | ConvertTo-Json -Depth 8)
    }
    if($args[0] -ne 'iam' -or $args[1] -ne 'get-role'){throw 'Unexpected AWS request'}
    $role=$args[3];$global:DeployTestRoles.Add($role)
    $sa=switch($role){
        'worker-ants-dev-loki-s3' {'lgtm-loki'}
        'worker-ants-dev-tempo-s3' {'lgtm-tempo'}
        'worker-ants-dev-grafana-cloudwatch' {'lgtm-metrics-grafana'}
        default {throw 'Unexpected monitoring role'}
    }
    if($global:DeployTestMonitoringFailure -and $sa -eq 'lgtm-metrics-grafana'){$sa='wrong-account'}
    return (@{Role=@{AssumeRolePolicyDocument=@{Statement=@(@{Effect='Allow';Action='sts:AssumeRoleWithWebIdentity';Principal=@{Federated="arn:aws:iam::123456789012:oidc-provider/$issuer"};Condition=@{StringEquals=@{"${issuer}:aud"='sts.amazonaws.com';"${issuer}:sub"="system:serviceaccount:monitoring:$sa"}}})}}} | ConvertTo-Json -Depth 12)
}
function Invoke-DeployTestTerraform {
    $global:DeployTestCalls.Add((Split-Path -Leaf (Get-Location).Path)+':'+$args[0])
    $global:LASTEXITCODE=0
    if($global:DeployTestCalls.Count -eq $global:DeployTestFailAt){$global:LASTEXITCODE=37}
}
Set-Alias -Name terraform -Value Invoke-DeployTestTerraform -Scope Script
function Assert-DeployTest($condition,$message){if(-not $condition){throw $message}}
try {
    for($failure=0;$failure -le 8;$failure++) {
        $global:DeployTestRoles.Clear()
        $global:DeployTestCalls.Clear();$global:DeployTestProfiles.Clear();$global:DeployTestFailAt=$failure
        # Run outside the script directory to exercise path handling.
        Set-Location -LiteralPath $PSScriptRoot
        $before=(Get-Location).Path;$caught=$null
        try{& (Join-Path $testRoot 'deploy-all.ps1') -Profile 'sugeun-team' *> $null}catch{$caught=$_.Exception.Message}
        if($failure -eq 0){
            Assert-DeployTest (-not $caught) "Successful mock run failed: $caught"
            Assert-DeployTest (($global:DeployTestCalls -join ',') -eq '01-network:init,01-network:apply,02-eks:init,02-eks:apply,09-monitoring-storage:init,09-monitoring-storage:apply,07-management:init,07-management:apply') 'Wrong deployment order'
            Assert-DeployTest (($global:DeployTestProfiles -join ',') -eq 'preflight:sugeun-team,restore:sugeun-team:sugeun-team') 'Profile or final DB restore hook was lost'
            Assert-DeployTest ($global:DeployTestRoles.Count -eq 3 -and $global:DeployTestRoles.Contains('worker-ants-dev-grafana-cloudwatch')) 'Normal restore skipped Grafana trust verification'
        }else{
            Assert-DeployTest ($caught -like '*Terraform*') "Failure $failure was not reported"
            Assert-DeployTest ($global:DeployTestCalls.Count -eq $failure) "Continued after failure $failure"
            Assert-DeployTest ($global:DeployTestProfiles.Count -eq 1) 'DB restore began after Terraform failure'
        }
        Assert-DeployTest ((Get-Location).Path -eq $before) 'Caller directory changed'
        Assert-DeployTest ($env:AWS_PROFILE -eq $oldProfile) 'Caller profile was not restored'
    }
    $global:DeployTestCalls.Clear();$global:DeployTestFailAt=0;$global:DeployTestWrongAccount=$true
    $caught=$null
    try{& (Join-Path $testRoot 'deploy-all.ps1') *> $null}catch{$caught=$_.Exception.Message}
    Assert-DeployTest ($caught -like '*Wrong AWS account*') 'Wrong account was not rejected'
    Assert-DeployTest ($global:DeployTestCalls.Count -eq 0) 'Terraform ran before account guard'
    $global:DeployTestWrongAccount=$false;$global:DeployTestRestoreFailure=$true
    $caught=$null
    try{& (Join-Path $testRoot 'deploy-all.ps1') -Profile 'sugeun-team' *> $null}catch{$caught=$_.Exception.Message}
    Assert-DeployTest ($caught -like '*DB Secret restore stopped*') 'DB restore failure was hidden'
    Assert-DeployTest ($env:AWS_PROFILE -eq $oldProfile) 'Failure leaked caller profile'
    $global:DeployTestRestoreFailure=$false
    $global:DeployTestCalls.Clear();$global:DeployTestProfiles.Clear();$global:DeployTestMonitoringFailure=$true
    $caught=$null
    try{& (Join-Path $testRoot 'deploy-all.ps1') -Profile 'sugeun-team' *> $null}catch{$caught=$_.Exception.Message}
    Assert-DeployTest ($caught -like '*worker-ants-dev-grafana-cloudwatch*') 'Grafana trust failure was not reported'
    Assert-DeployTest ($global:DeployTestCalls.Count -eq 6 -and $global:DeployTestProfiles.Count -eq 1) 'Bastion or DB Secret recovery continued after invalid Grafana trust'
    Assert-DeployTest ($env:AWS_PROFILE -eq $oldProfile) 'Monitoring failure leaked caller profile'
    $global:DeployTestMonitoringFailure=$false
    $global:DeployTestCalls.Clear();$global:DeployTestFailAt=0
    Remove-Item -LiteralPath (Join-Path $testRoot 'stacks/07-management/backend.hcl')
    $caught=$null
    try{& (Join-Path $testRoot 'deploy-all.ps1') *> $null}catch{$caught=$_.Exception.Message}
    Assert-DeployTest ($caught -like '*backend.hcl*') 'Missing final stack config was not detected'
    Assert-DeployTest ($global:DeployTestCalls.Count -eq 0) 'Partial deployment began with a missing config'
    $global:LASTEXITCODE=0
    Write-Output 'PASS: 13 deployment mock scenarios; no Terraform executable or AWS calls.'
} finally {
    Set-Location -LiteralPath $original
    Remove-Item Alias:terraform
    $resolved=[IO.Path]::GetFullPath($testRoot)
    $parent=[IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../.local'))+[IO.Path]::DirectorySeparatorChar
    if(-not $resolved.StartsWith($parent,[StringComparison]::OrdinalIgnoreCase)){throw 'Unsafe test cleanup path'}
    Remove-Item -LiteralPath $resolved -Recurse -Force
    $env:AWS_PROFILE=$oldProfile
    Remove-Variable DeployTestCalls,DeployTestFailAt,DeployTestProfiles,DeployTestWrongAccount,DeployTestRestoreFailure,DeployTestMonitoringFailure,DeployTestRoles -Scope Global
}
