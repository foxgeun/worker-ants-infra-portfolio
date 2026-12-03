# Offline contract tests: AWS is a function, not an executable.
$ErrorActionPreference='Stop'
$testRoot=Join-Path $PSScriptRoot ('../.local/restore-contract-'+[Guid]::NewGuid().ToString('N'))
$scriptDir=Join-Path $testRoot 'infra/terraform/scripts'
New-Item -ItemType Directory -Path $scriptDir -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $testRoot 'infra/database/scripts') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $testRoot 'charts/backend') -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Restore-DbSecrets.ps1') -Destination $scriptDir
Set-Content -LiteralPath (Join-Path $testRoot 'infra/database/scripts/restore_db_secrets_worker.py') -Value '# mock public worker'
Set-Content -LiteralPath (Join-Path $testRoot 'charts/backend/values.yaml') -Value @"
image:
  repository: 123456789012.dkr.ecr.ap-northeast-2.amazonaws.com/ant-backend
  tag: "test@sha256:$('a'*64)"
"@
$global:RestoreMockCalls=[Collections.Generic.List[string]]::new()
$global:RestoreMockAccount='123456789012'
$global:RestoreMockStatus='Success'
$global:RestoreMockRequest=$null
$global:RestoreMockFail=$false
function Invoke-RestoreMockAws {
    $global:LASTEXITCODE=0
    $global:RestoreMockCalls.Add(($args -join ' '))
    if($global:RestoreMockFail){$global:LASTEXITCODE=49;return}
    switch ($args[0]+':'+$args[1]) {
        'sts:get-caller-identity' { @{Account=$global:RestoreMockAccount}|ConvertTo-Json -Compress }
        'eks:describe-cluster' { @{cluster=@{status='ACTIVE';arn='arn:aws:eks:ap-northeast-2:123456789012:cluster/worker-ants-dev';endpoint='https://cluster.example';certificateAuthority=@{data='public-ca'};resourcesVpcConfig=@{vpcId='vpc-team'}}}|ConvertTo-Json -Depth 8 -Compress }
        'ec2:describe-instances' { @{Reservations=@(@{Instances=@(@{InstanceId='i-0123456789abcdef0'})})}|ConvertTo-Json -Depth 8 -Compress }
        'rds:describe-db-instances' { '{"DBInstances":[]}' }
        'ssm:describe-instance-information' { '{"InstanceInformationList":[{"PingStatus":"Online"}]}' }
        'ssm:send-command' {
            $index=[Array]::IndexOf([object[]]$args,'--cli-input-json')
            $global:RestoreMockRequest=Get-Content -LiteralPath ($args[$index+1].Substring(7)) -Raw | ConvertFrom-Json
            '{"Command":{"CommandId":"00000000-0000-0000-0000-000000000000"}}'
        }
        'ssm:list-command-invocations' { @{CommandInvocations=@(@{Status=$global:RestoreMockStatus;CommandPlugins=@(@{Output='{"status":"checked","created":[],"unchanged":["rds-postgresql-admin","rds-postgresql-app"]}'})})}|ConvertTo-Json -Depth 8 -Compress }
        default { throw 'Unexpected mock AWS operation' }
    }
}
Set-Alias -Name aws -Value Invoke-RestoreMockAws -Scope Script
function Assert-Restore($condition,$message){if(-not $condition){throw $message}}
try {
    $entry=Join-Path $scriptDir 'Restore-DbSecrets.ps1'
    & $entry -Profile 'sugeun-team' -Preflight | Out-Null
    Assert-Restore ($global:RestoreMockCalls.Count -eq 1) 'Preflight made remote mutations'
    $global:RestoreMockCalls.Clear()
    & $entry -Profile 'sugeun-team' -CheckOnly | Out-Null
    Assert-Restore (@($global:RestoreMockCalls | Where-Object {$_ -notlike '*--profile sugeun-team*'}).Count -eq 0) 'Custom profile was lost'
    Assert-Restore ($global:RestoreMockRequest.InstanceIds[0] -eq 'i-0123456789abcdef0') 'Wrong SSM target'
    $publicCommand=$global:RestoreMockRequest.Parameters.commands[0]
    Assert-Restore ($publicCommand -like '*base64*') 'Public worker was not transported'
    Assert-Restore ($publicCommand -notlike '*--value*' -and $publicCommand -notlike '*WithDecryption*') 'Credentials were requested on the operator PC'
    $encoded=[regex]::Match($publicCommand,"io.StringIO\(base64.b64decode\('([^']+)'").Groups[1].Value
    $transport=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encoded)) | ConvertFrom-Json
    Assert-Restore ($transport.check_only -eq $true -and $transport.account_id -eq '123456789012') 'Worker check-only/account contract was lost'
    Assert-Restore ($transport.rds.PSObject.Properties.Name -contains 'DBInstances') 'Operator RDS discovery snapshot was not transported'
    Assert-Restore ($transport.image -like '*@sha256:*' -and $transport.parameter -eq '/worker-ants/dev/postgresql/credentials') 'Worker credential/image target contract was lost'
    $global:RestoreMockCalls.Clear();$global:RestoreMockAccount='425389088724';$caught=$null
    try{& $entry -Preflight | Out-Null}catch{$caught=$_.Exception.Message}
    Assert-Restore ($caught -like '*Wrong AWS account*') 'Wrong account guard missing'
    Assert-Restore ($global:RestoreMockCalls.Count -eq 1) 'Wrong account reached SSM'
    $global:RestoreMockAccount='123456789012';$global:RestoreMockStatus='Failed';$caught=$null
    try{& $entry -CheckOnly | Out-Null}catch{$caught=$_.Exception.Message}
    Assert-Restore ($caught -like '*stopped safely*') 'Worker failure was hidden'
    $global:RestoreMockFail=$true;$caught=$null
    try{& $entry -Preflight | Out-Null}catch{$caught=$_.Exception.Message}
    Assert-Restore ($caught -like '*AWS operation failed*') 'Native AWS failure was hidden'
    $global:LASTEXITCODE=0
    Write-Output 'PASS: 5 DB restore launcher scenarios; fake AWS only.'
} finally {
    Remove-Item Alias:aws
    $resolved=[IO.Path]::GetFullPath($testRoot)
    $parent=[IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../.local'))+[IO.Path]::DirectorySeparatorChar
    if(-not $resolved.StartsWith($parent,[StringComparison]::OrdinalIgnoreCase)){throw 'Unsafe test cleanup path'}
    Remove-Item -LiteralPath $resolved -Recurse -Force
    Remove-Variable RestoreMockCalls,RestoreMockAccount,RestoreMockStatus,RestoreMockRequest,RestoreMockFail -Scope Global
}
