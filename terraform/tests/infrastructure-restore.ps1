$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../scripts/Team-Lifecycle.ps1')
$testRoot=Join-Path $env:TEMP ('infra-restore-'+[guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $testRoot -Force | Out-Null
foreach($stack in @('01-network','02-eks','09-monitoring-storage','07-management')){
    $path=Join-Path $testRoot "stacks/$stack"
    New-Item -ItemType Directory -Path $path -Force | Out-Null
    $settings=@{account_id='123456789012';project_name='worker-ants';environment='dev'}
    if($stack -in @('02-eks','07-management')){
        $settings.state_bucket='worker-ants-dev-123456789012-tfstate'
        $settings.network_state_key='stacks/01-network/terraform.tfstate'
    }
    if($stack -eq '07-management'){$settings.eks_state_key='stacks/02-eks/terraform.tfstate'}
    $settings | ConvertTo-Json | Set-Content -LiteralPath "$path/terraform.tfvars.json"
    "bucket = `"worker-ants-dev-123456789012-tfstate`"`nkey = `"stacks/$stack/terraform.tfstate`"`nregion = `"ap-northeast-2`"" | Set-Content -LiteralPath "$path/backend.hcl"
}
function Protect-TeamRun {param([string]$Path)}
function Test-TeamDbInputs {throw 'DB inputs must not be accessed'}
function Invoke-TeamDbConnect {throw 'DB connection must not run'}
function Read-Host {throw 'DB password must not be requested'}
function aws {
    $global:LASTEXITCODE=0
    $script:calls.Add("aws/$($args[0])/$($args[1])")
    switch($args[0]){
        'sts' {return '{"Account":"123456789012"}'}
        'iam' {
            if($args[1] -eq 'get-instance-profile'){
                if($script:scenario -eq 'missing-profile'){$global:LASTEXITCODE=1;return ''}
                return '{"InstanceProfile":{"Roles":[{"Arn":"arn:aws:iam::123456789012:role/bastion-eks-access-role"}]}}'
            }
            if($script:scenario -eq 'bad-monitoring-trust'){$global:LASTEXITCODE=1;return ''}
            $role=$args[([array]::IndexOf($args,'--role-name')+1)]
            $name=switch($role){
                'worker-ants-dev-loki-s3' {'loki'}
                'worker-ants-dev-tempo-s3' {'tempo'}
                'worker-ants-dev-grafana-cloudwatch' {'metrics-grafana'}
                default {throw "Unexpected monitoring role: $role"}
            }
            $issuer='oidc.eks.ap-northeast-2.amazonaws.com/id/NEW123'
            return (@{Role=@{AssumeRolePolicyDocument=@{Statement=@(@{Effect='Allow';Action='sts:AssumeRoleWithWebIdentity';Principal=@{Federated="arn:aws:iam::123456789012:oidc-provider/$issuer"};Condition=@{StringEquals=@{"${issuer}:aud"='sts.amazonaws.com';"${issuer}:sub"="system:serviceaccount:monitoring:lgtm-$name"}}})}}} | ConvertTo-Json -Depth 12 -Compress)
        }
        'ec2' {
            if($script:scenario -eq 'missing-eip'){return '{"Addresses":[]}'}
            return '{"Addresses":[{"AllocationId":"eipalloc-test","Domain":"vpc","PublicIp":"203.0.113.2"}]}'
        }
        'eks' {
            if(-not $script:existing -and -not $script:completed.Contains('02-eks')){throw 'EKS does not exist yet'}
            return '{"cluster":{"arn":"arn:aws:eks:ap-northeast-2:123456789012:cluster/worker-ants-dev","status":"ACTIVE","identity":{"oidc":{"issuer":"https://oidc.eks.ap-northeast-2.amazonaws.com/id/NEW123"}}}}'
        }
        default {throw "Unexpected AWS request: $($args[0])"}
    }
}
function terraform {
    $global:LASTEXITCODE=0
    $stack=Split-Path -Leaf ($args[0] -replace '^-chdir=','')
    $verb=$args[1]
    $script:calls.Add("$stack/$verb")
    if($stack -eq '08-postgresql-rds'){throw 'RDS stack must not run'}
    switch($verb){
        'init' {return}
        'validate' {if($script:scenario -eq 'invalid-management' -and $stack -eq '07-management'){$global:LASTEXITCODE=1};return}
        'workspace' {if($script:scenario -eq 'wrong-workspace' -and $stack -eq '07-management'){return 'other'};return 'default'}
        'plan' {
            if(-not $script:existing){
                if($stack -eq '02-eks' -and -not $script:completed.Contains('01-network')){throw 'Network outputs unavailable: premature EKS plan'}
                if($stack -in @('09-monitoring-storage','07-management') -and -not $script:completed.Contains('02-eks')){throw 'EKS outputs unavailable: premature dependent plan'}
            }
            if($stack -eq '07-management' -and $args -notcontains '-var=install_kafka_on_boot=false'){throw 'Bastion would install Kafka'}
            if($script:scenario -eq 'eks-plan-failed' -and $stack -eq '02-eks'){$global:LASTEXITCODE=1;return}
            $script:lastPlan[$stack]=($args | Where-Object {$_ -like '-out=*'}) -replace '^-out=',''
            'saved plan' | Set-Content -LiteralPath $script:lastPlan[$stack]
            return
        }
        'show' {
            $actions=@('create')
            if($script:existing -or $script:completed.Contains($stack)){$actions=@('no-op')}
            $type='aws_instance'
            if($script:scenario -eq 'network-replacement' -and $stack -eq '01-network'){$actions=@('delete','create')}
            if($script:scenario -eq 'management-forget' -and $stack -eq '07-management'){$actions=@('forget')}
            if($script:scenario -eq 'monitoring-forget' -and $stack -eq '09-monitoring-storage'){$actions=@('forget')}
            if($script:scenario -eq 'monitoring-db' -and $stack -eq '09-monitoring-storage'){$type='aws_db_instance'}
            if($script:scenario -eq 'unexpected-db' -and $stack -eq '02-eks'){$type='aws_db_instance'}
            $before=@{};$after=@{}
            if($script:scenario -eq 'addon-change' -and $stack -eq '02-eks'){$type='aws_eks_addon';$actions=@('update');$before=@{addon_version='v1.2.3'};$after=@{addon_version='v1.2.4'}}
            $handoff=@{actions=@('no-op');after_unknown=$false}
            if(-not $script:existing -and -not $script:completed.Contains($stack)){$handoff=@{actions=@('create');after_unknown=@{vpc_id=$true}}}
            if($script:scenario -eq 'preview-eks-change' -and $stack -eq '02-eks'){$handoff=@{actions=@('update');after_unknown=$true}}
            if($script:scenario -eq 'tampered-plan' -and $stack -eq '02-eks'){'tampered' | Set-Content -LiteralPath $script:lastPlan[$stack]}
            $variables=@{account_id=@{value='123456789012'};project_name=@{value='worker-ants'};environment=@{value='dev'};state_bucket=@{value='worker-ants-dev-123456789012-tfstate'};network_state_key=@{value='stacks/01-network/terraform.tfstate'};eks_state_key=@{value='stacks/02-eks/terraform.tfstate'};install_kafka_on_boot=@{value=$false}}
            if($script:scenario -eq 'wrong-plan-state' -and $stack -eq '02-eks'){$variables.network_state_key.value='other/network.tfstate'}
            return (@{variables=$variables;resource_changes=@(@{mode='managed';type=$type;change=@{actions=$actions;before=$before;after=$after}});output_changes=@{handoff=$handoff}} | ConvertTo-Json -Depth 10 -Compress)
        }
        'apply' {
            if($script:scenario -eq 'eks-apply-failed' -and $stack -eq '02-eks'){$global:LASTEXITCODE=1;return}
            $script:completed.Add($stack)
            return
        }
        'output' {
            if(-not $script:existing -and -not $script:completed.Contains($stack)){throw 'Output requested before successful apply'}
            if($stack -eq '09-monitoring-storage'){return '{"cluster_name":"worker-ants-dev","region":"ap-northeast-2","namespace":"monitoring"}'}
            if($stack -eq '01-network'){
                $vpc=if($script:scenario -eq 'bad-network-output'){'wrong'}else{'vpc-new'}
                if($script:scenario -eq 'dependency-changed' -and $script:calls.Contains('02-eks/show')){$vpc='vpc-other'}
                if($script:scenario -eq 'monitoring-dependency-changed' -and $script:calls.Contains('09-monitoring-storage/show')){$vpc='vpc-other'}
                return (@{name='worker-ants-dev';region='ap-northeast-2';vpc_id=$vpc;zones=@{a=@{app_subnet_id='subnet-a'};c=@{app_subnet_id='subnet-c'}}} | ConvertTo-Json -Depth 6 -Compress)
            }
            if($stack -eq '02-eks'){
                $subnets=if($script:scenario -eq 'bad-eks-output'){@('subnet-other')}else{@('subnet-a','subnet-c')}
                return (@{cluster_name='worker-ants-dev';region='ap-northeast-2';endpoint='https://test.eks.amazonaws.com';node_security_group_id='sg-new';subnet_ids=$subnets} | ConvertTo-Json -Depth 5 -Compress)
            }
            return '{"name":"worker-ants-dev","region":"ap-northeast-2","cluster_name":"worker-ants-dev","instance_id":"i-new","public_ip":"203.0.113.2","username":"ubuntu"}'
        }
        default {throw "Unexpected Terraform verb: $verb"}
    }
}
$cases=@('empty-restore','existing-restore','preview-empty','preview-existing','preview-eks-change','missing-profile','missing-eip','invalid-management','wrong-workspace','wrong-backend','network-replacement','eks-plan-failed','eks-apply-failed','bad-network-output','bad-eks-output','dependency-changed','tampered-plan','bad-monitoring-trust','management-forget','unexpected-db','addon-change','wrong-plan-state','shared-data-directory','conflicting-scope')
$cases+=@('monitoring-forget','monitoring-db','monitoring-dependency-changed')
foreach($case in $cases){
    $script:scenario=$case
    $script:existing=$case -in @('existing-restore','preview-existing','preview-eks-change')
    $script:calls=[Collections.Generic.List[string]]::new()
    $script:completed=[Collections.Generic.List[string]]::new()
    $script:lastPlan=@{}
    $env:AWS_PROFILE='original';$env:AWS_REGION='original-region';$env:TF_VAR_db_password=$null
    $backend=Join-Path $testRoot 'stacks/07-management/backend.hcl'
    $original=Get-Content -Raw -LiteralPath $backend
    $originalDataDirectory=$env:TF_DATA_DIR
    $env:TF_DATA_DIR=$null
    if($case -eq 'shared-data-directory'){$env:TF_DATA_DIR=Join-Path $testRoot 'shared-tfdata'}
    $extra=@{}
    if($case -eq 'conflicting-scope'){$extra.RdsOnly=$true}
    $previousReports=@(Get-ChildItem -Path "$testRoot/.local/lifecycle/*/infrastructure-restore.json" -ErrorAction SilentlyContinue | ForEach-Object FullName)
    if($case -eq 'wrong-backend'){Set-Content -LiteralPath $backend -Value ($original.Replace('ap-northeast-2','ap-southeast-2'))}
    $failed=$false
    try{Invoke-TeamLifecycle -SourceRoot $testRoot -Mode deploy -Profile fixture -RebuildInfrastructure -Apply:($case -notlike 'preview-*') @extra}
    catch{$failed=$true;Write-Host $_.Exception.Message}
    finally{Set-Content -LiteralPath $backend -Value $original;$env:TF_DATA_DIR=$originalDataDirectory}
    $success=$case -in @('empty-restore','existing-restore','missing-eip','preview-empty','preview-existing','preview-eks-change')
    if($failed -eq $success){throw "Unexpected result: $case (failed=$failed)"}
    if($env:AWS_PROFILE -ne 'original' -or $env:AWS_REGION -ne 'original-region' -or $env:TF_VAR_db_password){throw 'Caller environment was not restored'}
    $applied=@($script:calls | Where-Object {$_ -like '*/apply'})
    if($case -in @('empty-restore','existing-restore','missing-eip') -and ($applied -join ',') -ne '01-network/apply,02-eks/apply,09-monitoring-storage/apply,07-management/apply'){throw 'Wrong restoration order'}
    if($case -eq 'empty-restore'){
        if($script:calls.IndexOf('02-eks/plan') -lt $script:calls.IndexOf('01-network/apply') -or $script:calls.IndexOf('07-management/plan') -lt $script:calls.IndexOf('09-monitoring-storage/apply')){throw 'Plans were prepared before new dependencies'}
    }
    if($case -like 'preview-*' -and $applied.Count){throw 'Preview changed infrastructure'}
    if($case -eq 'preview-empty' -and $script:calls.Contains('02-eks/plan')){throw 'Preview planned using missing network'}
    if($case -eq 'preview-eks-change' -and $script:calls.Contains('09-monitoring-storage/plan')){throw 'Preview used changing EKS identity'}
    if($case -in @('missing-profile','invalid-management','wrong-workspace','wrong-backend','network-replacement','shared-data-directory','conflicting-scope') -and $applied.Count){throw 'Preflight failure allowed apply'}
    if($case -in @('eks-plan-failed','bad-network-output','dependency-changed','tampered-plan','unexpected-db','addon-change','wrong-plan-state') -and ($applied -join ',') -ne '01-network/apply'){throw 'Unsafe EKS stage was applied'}
    if($case -in @('eks-apply-failed','bad-eks-output') -and $script:calls.Contains('09-monitoring-storage/plan')){throw 'Failed EKS stage allowed downstream planning'}
    if($case -in @('bad-monitoring-trust','management-forget') -and $script:calls.Contains('07-management/apply')){throw 'Unsafe management stage was applied'}
    if($case -in @('monitoring-forget','monitoring-db','monitoring-dependency-changed') -and ($script:calls.Contains('09-monitoring-storage/apply') -or $script:calls.Contains('07-management/plan'))){throw 'Unsafe monitoring stage was applied'}
    if($case -notin @('wrong-backend','shared-data-directory','conflicting-scope')){
        $reports=@(Get-ChildItem -Path "$testRoot/.local/lifecycle/*/infrastructure-restore.json" | Where-Object {$_.FullName -notin $previousReports})
        if($reports.Count -ne 1){throw 'Missing or ambiguous run report'}
        $report=Get-Content -Raw -LiteralPath $reports[0].FullName | ConvertFrom-Json
        $expectedStatus=if($failed){'failed'}elseif($case -in @('preview-empty','preview-eks-change')){'preview-partial'}elseif($case -eq 'preview-existing'){'preview-complete'}else{'infrastructure-applied'}
        if($report.status -ne $expectedStatus){throw 'Incorrect run status'}
        if($case -like 'preview-*' -and @($report.completed_stacks).Count){throw 'Preview report claimed resources were applied'}
    }
    Write-Host "PASS $case"
}
Write-Host "$($cases.Count) infrastructure restore scenarios passed. Test fixtures: $testRoot"
