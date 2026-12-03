[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$source = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$entry = Join-Path $source 'destroy-db.ps1'
if (-not (Test-Path -LiteralPath $entry)) { throw 'FAIL: the separate DB-only destroy entry point is missing.' }
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('db-destroy-test-' + [guid]::NewGuid().ToString('N'))
$failures = [Collections.Generic.List[string]]::new()
$passes = 0
$originalLocation = (Get-Location).Path
$saved = @{}
foreach ($key in @('AWS_PROFILE','AWS_ACCESS_KEY_ID','TF_CLI_ARGS','TF_VAR_db_password')) { $saved[$key] = [Environment]::GetEnvironmentVariable($key,'Process') }
New-Item -ItemType Directory -Path (Join-Path $fixture 'scripts') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $fixture 'stacks/08-postgresql-rds') -Force | Out-Null
Copy-Item -LiteralPath $entry -Destination $fixture
foreach ($name in @('Safe-Destroy.ps1','Db-OnlyDestroy.ps1','Export-TeamCredentials.ps1')) { Copy-Item -LiteralPath (Join-Path $source "scripts/$name") -Destination (Join-Path $fixture 'scripts') }
$backend = "bucket = `"worker-ants-dev-123456789012-tfstate`"`nkey = `"stacks/08-postgresql-rds/terraform.tfstate`"`nregion = `"ap-northeast-2`"`nencrypt = true`nuse_lockfile = true`n"
$backendPath = Join-Path $fixture 'stacks/08-postgresql-rds/backend.hcl'
Set-Content -LiteralPath $backendPath -Value $backend
Copy-Item -LiteralPath (Join-Path $source 'stacks/08-postgresql-rds/.terraform.lock.hcl') -Destination (Join-Path $fixture 'stacks/08-postgresql-rds')
function New-DbTestResource($type,$name,$attributes) {
    if ($type -ne 'terraform_data') { $attributes.tags_all = @{Project='worker-ants';Environment='dev'} }
    $provider = if ($type -eq 'terraform_data') { 'provider["terraform.io/builtin/terraform"]' } else { 'provider["registry.terraform.io/hashicorp/aws"]' }
    return @{mode='managed';type=$type;name=$name;provider=$provider;instances=@(@{attributes=$attributes})}
}
function New-DbTestPvcVolume {
    return @{VolumeId='vol-0123456789abcdef0';State='available';Size=10;AvailabilityZone='ap-northeast-2a';CreateTime='2026-10-20T00:00:00Z';Attachments=@();Tags=@(
        @{Key='KubernetesCluster';Value='worker-ants-dev'},
        @{Key='ebs.csi.aws.com/cluster-name';Value='worker-ants-dev'},
        @{Key='kubernetes.io/cluster/worker-ants-dev';Value='owned'},
        @{Key='kubernetes.io/created-for/pvc/namespace';Value='kafka'},
        @{Key='kubernetes.io/created-for/pvc/name';Value='data-my-kafka-cluster-dual-role-0'},
        @{Key='kubernetes.io/created-for/pv/name';Value='pvc-11111111-1111-4111-a111-111111111111'},
        @{Key='CSIVolumeName';Value='pvc-11111111-1111-4111-a111-111111111111'}
    )}
}
function Reset-DbTest($case) {
    $global:DbTestCase=$case
    $global:DbTestCalls=[Collections.Generic.List[string]]::new()
    $global:DbTestPrompts=0
    $global:DbTestAnswer='DELETE DB'
    $global:DbTestApplied=$false
    $global:DbTestVolumes=@()
    $global:DbTestDeletedVolumes=[Collections.Generic.List[string]]::new()
    if($case -like 'pvc-*'){$global:DbTestVolumes=@((New-DbTestPvcVolume))}
    if($case -eq 'pvc-foreign'){foreach($tag in $global:DbTestVolumes[0].Tags){if($tag.Value -eq 'worker-ants-dev'){$tag.Value='other-project'};if($tag.Key -eq 'kubernetes.io/cluster/worker-ants-dev'){$tag.Key='kubernetes.io/cluster/other-project'}}}
    if($case -eq 'pvc-root-only'){$global:DbTestVolumes[0].Tags=@($global:DbTestVolumes[0].Tags | Where-Object {$_.Key -notlike '*created-for*' -and $_.Key -ne 'CSIVolumeName'})}
    if($case -eq 'pvc-multiple'){$extra=New-DbTestPvcVolume;$extra.VolumeId='vol-0123456789abcdef1';$global:DbTestVolumes+=@($extra)}
    if($case -in @('pvc-attached','pvc-preview')){$global:DbTestVolumes[0].State='in-use';$global:DbTestVolumes[0].Attachments=@(@{InstanceId='i-live'})}
    if($case -eq 'pvc-conflicting-owner'){($global:DbTestVolumes[0].Tags | Where-Object Key -eq 'ebs.csi.aws.com/cluster-name').Value='other-project'}
    if($case -eq 'pvc-missing-proof'){$global:DbTestVolumes[0].Tags=@($global:DbTestVolumes[0].Tags | Where-Object Key -ne 'CSIVolumeName')}
    if($case -eq 'pvc-malformed-attachments'){$global:DbTestVolumes[0].Attachments=$null}
    if($case -eq 'pvc-duplicate-tags'){$global:DbTestVolumes[0].Tags+=@(@{Key='KubernetesCluster';Value='worker-ants-dev'})}
    if($case -eq 'pvc-foreign-cluster-tag'){$global:DbTestVolumes[0].Tags+=@(@{Key='kubernetes.io/cluster/other-project';Value='owned'})}
    if($case -eq 'pvc-wrong-case-key'){($global:DbTestVolumes[0].Tags | Where-Object Key -eq 'KubernetesCluster').Key='kubernetescluster'}
    if($case -eq 'pvc-available-but-attached'){$global:DbTestVolumes[0].Attachments=@(@{InstanceId='i-live'})}
    $global:DbTestProfiles=@('team-local')
    $global:DbTestState=@{version=4;lineage='db-state-lineage';serial=1;resources=@(
        (New-DbTestResource 'aws_db_instance' 'this' @{id='db-TEST';resource_id='db-TEST';identifier='worker-ants-dev-postgresql';engine='postgres';arn='arn:aws:rds:ap-northeast-2:123456789012:db:worker-ants-dev-postgresql';db_subnet_group_name='worker-ants-dev-postgresql';skip_final_snapshot=$true;delete_automated_backups=$true;deletion_protection=$false}),
        (New-DbTestResource 'aws_db_subnet_group' 'this' @{id='worker-ants-dev-postgresql';name='worker-ants-dev-postgresql';vpc_id='vpc-db'}),
        (New-DbTestResource 'aws_db_parameter_group' 'this' @{id='worker-ants-dev-postgresql17';name='worker-ants-dev-postgresql17';family='postgres17'}),
        (New-DbTestResource 'aws_security_group' 'this' @{id='sg-db';name='worker-ants-dev-postgresql';owner_id='123456789012';vpc_id='vpc-db'}),
        (New-DbTestResource 'aws_vpc_security_group_ingress_rule' 'application' @{id='sgr-db';security_group_id='sg-db';referenced_security_group_id='sg-eks';ip_protocol='tcp';from_port=5432;to_port=5432}),
        (New-DbTestResource 'aws_cloudwatch_log_group' 'postgresql' @{id='/aws/rds/instance/worker-ants-dev-postgresql/postgresql';name='/aws/rds/instance/worker-ants-dev-postgresql/postgresql'}),
        (New-DbTestResource 'terraform_data' 'network_contract' @{id='contract';input=@{value=@{name='worker-ants-dev';region='ap-northeast-2';vpc_id='vpc-db'};type=@('object',@{})}})
    )}
    if ($case -in @('empty','pvc-only','pvc-only-preview')) { $global:DbTestState.resources=@() }
    if ($case -eq 'stale-rds-only') { $global:DbTestState.resources=@($global:DbTestState.resources[0]) }
    if ($case -eq 'unmanaged-db') { $global:DbTestState.resources=@() }
    if ($case -eq 'stale-only') { $global:DbTestState.resources=@($global:DbTestState.resources | Where-Object type -ne 'aws_db_instance') }
    if ($case -eq 'storage-state') { $global:DbTestState.resources+=New-DbTestResource 'aws_s3_bucket' 'backup' @{id='preserve-s3'} }
    if ($case -eq 'image-state') { $global:DbTestState.resources+=New-DbTestResource 'aws_ecr_repository' 'images' @{id='preserve-ecr'} }
    if ($case -eq 'foreign-owner') { $global:DbTestState.resources[3].instances[0].attributes.tags_all.Project='other' }
    if ($case -eq 'foreign-vpc') { $global:DbTestState.resources[3].instances[0].attributes.vpc_id='vpc-other' }
    if ($case -eq 'foreign-arn') { $global:DbTestState.resources[0].instances[0].attributes.arn='arn:aws:rds:ap-northeast-2:000000000000:db:worker-ants-dev-postgresql' }
    if ($case -eq 'foreign-provider') { $global:DbTestState.resources[0].provider='provider["registry.terraform.io/hashicorp/aws"].other' }
    if ($case -eq 'module-state') { $global:DbTestState.resources[0].module='module.other' }
    if ($case -eq 'deposed-state') { $global:DbTestState.resources[0].instances[0].deposed='old' }
    if ($case -eq 'unexpected-port') { $global:DbTestState.resources[4].instances[0].attributes.to_port=5433 }
    if ($case -eq 'snapshot-policy') { $global:DbTestState.resources[0].instances[0].attributes.skip_final_snapshot=$false }
    if ($case -in @('cancel','pvc-cancel')) { $global:DbTestAnswer='NO' }
    if ($case -eq 'default-profile') { $global:DbTestProfiles=@('default') }
    if ($case -eq 'multiple-profiles') { $global:DbTestProfiles=@('alice','bob') }
    if ($case -eq 'backend-wrong') { Set-Content -LiteralPath $backendPath -Value ($backend.Replace('08-postgresql-rds','02-eks')) } else { Set-Content -LiteralPath $backendPath -Value $backend }
    if ($case -eq 'backend-unlocked') { Set-Content -LiteralPath $backendPath -Value ($backend.Replace('use_lockfile = true','use_lockfile = false')) }
    if ($case -eq 'backend-unencrypted') { Set-Content -LiteralPath $backendPath -Value ($backend.Replace('encrypt = true','encrypt = false')) }
    if ($case -eq 'backend-extra') { Add-Content -LiteralPath $backendPath -Value 'assume_role { role_arn = "arn:aws:iam::000000000000:role/other" }' }
}
function aws {
    $global:LASTEXITCODE=0
    $operation="$($args[0])/$($args[1])"
    $global:DbTestCalls.Add("aws/$operation")
    if ($operation -eq 'configure/list-profiles') { return $global:DbTestProfiles }
    if ($args -notcontains '--profile' -or $args -notcontains 'ap-northeast-2') { throw 'Mock requires explicit AWS account profile and Seoul region.' }
    switch ($operation) {
        'sts/get-caller-identity' { return (@{Account=$(if($global:DbTestCase -eq 'wrong-account'){'000000000000'}else{'123456789012'})} | ConvertTo-Json -Compress) }
        's3api/list-objects-v2' {
            if ($global:DbTestCase -eq 'missing-state') { return '{"Contents":[]}' }
            return '{"Contents":[{"Key":"stacks/08-postgresql-rds/terraform.tfstate"}]}'
        }
        's3/cp' {
            if ($args[2] -ne 's3://worker-ants-dev-123456789012-tfstate/stacks/08-postgresql-rds/terraform.tfstate' -or $args[3] -ne '-') { throw 'Out-of-scope state access.' }
            return ($global:DbTestState | ConvertTo-Json -Depth 30 -Compress)
        }
        'rds/describe-db-instances' {
            if ($global:DbTestCase -eq 'read-denied') { $global:LASTEXITCODE=254;return }
            if ($global:DbTestCase -eq 'malformed-inventory') { return '{}' }
            $dbs=@()
            if ((-not $global:DbTestApplied -and $global:DbTestCase -notin @('empty','pvc-only','pvc-only-preview','stale-only','stale-rds-only')) -or $global:DbTestCase -eq 'residual-db') {
                $dbs+=@{DBInstanceIdentifier='worker-ants-dev-postgresql';DbiResourceId=$(if($global:DbTestCase -eq 'recreated-db'){'db-NEW'}else{'db-TEST'});DBInstanceArn='arn:aws:rds:ap-northeast-2:123456789012:db:worker-ants-dev-postgresql';DBInstanceStatus='available';DeletionProtection=($global:DbTestCase -eq 'protected-live');DBSubnetGroup=@{DBSubnetGroupName='worker-ants-dev-postgresql';VpcId='vpc-db'};VpcSecurityGroups=@(@{VpcSecurityGroupId='sg-db'});DBParameterGroups=@(@{DBParameterGroupName='worker-ants-dev-postgresql17'})}
            }
            if ($global:DbTestCase -eq 'shared-parameter') { $dbs+=@{DBInstanceIdentifier='other-db';DBParameterGroups=@(@{DBParameterGroupName='worker-ants-dev-postgresql17'});VpcSecurityGroups=@();DBSubnetGroup=@{DBSubnetGroupName='other'}} }
            return (@{DBInstances=$dbs} | ConvertTo-Json -Depth 12 -Compress)
        }
        'rds/describe-db-subnet-groups' { $items=@();if(-not $global:DbTestApplied -and $global:DbTestCase -notin @('empty','pvc-only','pvc-only-preview','stale-rds-only')){$items=@(@{DBSubnetGroupName='worker-ants-dev-postgresql';VpcId='vpc-db'})};return (@{DBSubnetGroups=$items} | ConvertTo-Json -Depth 5 -Compress) }
        'rds/describe-db-parameter-groups' { $items=@();if(-not $global:DbTestApplied -and $global:DbTestCase -notin @('empty','pvc-only','pvc-only-preview','stale-rds-only')){$items=@(@{DBParameterGroupName='worker-ants-dev-postgresql17'})};return (@{DBParameterGroups=$items} | ConvertTo-Json -Depth 5 -Compress) }
        'ec2/describe-security-groups' {
            $items=@();if((-not $global:DbTestApplied -and $global:DbTestCase -notin @('empty','pvc-only','pvc-only-preview','stale-rds-only')) -or $global:DbTestCase -eq 'residual-sg'){$items=@(@{GroupId='sg-db';GroupName='worker-ants-dev-postgresql';VpcId='vpc-db';OwnerId='123456789012'})}
            if($global:DbTestCase -eq 'same-name-other-vpc'){$items+=@{GroupId='sg-other';GroupName='worker-ants-dev-postgresql';VpcId='vpc-other';OwnerId='123456789012'}}
            return (@{SecurityGroups=$items} | ConvertTo-Json -Depth 5 -Compress)
        }
        'logs/describe-log-groups' { $items=@();if(-not $global:DbTestApplied -and $global:DbTestCase -notin @('empty','pvc-only','pvc-only-preview','stale-rds-only')){$items=@(@{logGroupName='/aws/rds/instance/worker-ants-dev-postgresql/postgresql'})};return (@{logGroups=$items} | ConvertTo-Json -Depth 5 -Compress) }
        'ec2/describe-volumes' {
            if($global:DbTestCase -eq 'pvc-read-denied'){$global:LASTEXITCODE=254;return}
            if($global:DbTestCase -eq 'pvc-poll-read-denied' -and $global:DbTestDeletedVolumes.Count){$global:LASTEXITCODE=254;return}
            $items=@($global:DbTestVolumes)
            if($args -contains '--filters'){
                $filter=[string]$args[[array]::IndexOf($args,'--filters')+1]
                if($filter -notmatch '^Name=volume-id,Values=(vol-[a-f0-9]+)$'){throw 'Unexpected PVC disk filter'}
                $selected=$Matches[1];$items=@($items | Where-Object VolumeId -ceq $selected)
            }
            return (@{Volumes=$items} | ConvertTo-Json -Depth 10 -Compress)
        }
        'ec2/delete-volume' {
            if($global:DbTestCase -eq 'pvc-delete-denied'){$global:LASTEXITCODE=254;return}
            $id=[string]$args[[array]::IndexOf($args,'--volume-id')+1]
            $allowed=@('vol-0123456789abcdef0');if($global:DbTestCase -eq 'pvc-multiple'){$allowed+=@('vol-0123456789abcdef1')}
            if($id -cnotin $allowed){throw 'Unreviewed volume deletion'}
            $global:DbTestDeletedVolumes.Add($id)
            if($global:DbTestCase -ne 'pvc-residual'){$global:DbTestVolumes=@($global:DbTestVolumes | Where-Object VolumeId -cne $id)}
            if($global:DbTestCase -eq 'pvc-final-addition-race'){$extra=New-DbTestPvcVolume;$extra.VolumeId='vol-0123456789abcdef1';$global:DbTestVolumes+=@($extra)}
            return # AWS DeleteVolume succeeds with empty stdout.
        }
        default { throw "Forbidden real or unmodeled AWS operation: $operation" }
    }
}
function terraform {
    $global:LASTEXITCODE=0
    $directory=([string]$args[0]).Substring(7)
    $verb=$args[1]
    $global:DbTestCalls.Add("tf/$verb")
    if ($directory -like '*stacks*' -or -not (Test-Path -LiteralPath (Join-Path $directory 'main.tf.json'))) { throw 'Terraform must use isolated DB-only config.' }
    $config=Get-Content -LiteralPath (Join-Path $directory 'main.tf.json') -Raw | ConvertFrom-Json
    if ($config.resource -or $config.data -or $config.module -or $config.variable.db_password) { throw 'Unexpected create configuration or password dependency.' }
    if ($global:DbTestCase -eq 'init-failed' -and $verb -eq 'init') { $global:LASTEXITCODE=1;return }
    if ($global:DbTestCase -eq 'plan-failed' -and $verb -eq 'plan') { $global:LASTEXITCODE=1;return }
    if ($global:DbTestCase -in @('apply-failed','pvc-db-apply-failed') -and $verb -eq 'apply') { $global:LASTEXITCODE=1;return }
    switch ($verb) {
        'init' { return }
        'workspace' { if($global:DbTestCase -eq 'wrong-workspace'){return 'other'};return 'default' }
        'state' { if($args[2] -ne 'pull'){throw 'Direct state modification is forbidden'};return ($global:DbTestState | ConvertTo-Json -Depth 30 -Compress) }
        'plan' { if($args -notcontains '-destroy'){throw 'Non-destroy plan is forbidden'};return }
        'show' {
            $changes=@($global:DbTestState.resources | ForEach-Object {@{mode='managed';address="$($_.type).$($_.name)";type=$_.type;name=$_.name;change=@{actions=@('delete');before=$_.instances[0].attributes}}})
            if ($global:DbTestCase -eq 'storage-plan') { $changes+=@{mode='managed';type='aws_s3_bucket';name='backup';address='aws_s3_bucket.backup';change=@{actions=@('delete');before=@{id='backups'}}} }
            if ($global:DbTestCase -eq 'image-plan') { $changes+=@{mode='managed';type='aws_ecr_repository';name='images';address='aws_ecr_repository.images';change=@{actions=@('delete');before=@{id='images'}}} }
            if ($global:DbTestCase -eq 'replacement-plan') { $changes[0].change.actions=@('delete','create') }
            if ($global:DbTestCase -eq 'plan-owner-changed') { $changes[0].change.before.tags_all.Environment='prod' }
            if ($global:DbTestCase -eq 'plan-address-changed') { $changes[0].address='module.other.aws_db_instance.this' }
            if ($global:DbTestCase -eq 'plan-omits-state-resource') { $changes=@($changes | Where-Object type -ne 'aws_db_instance') }
            $plan=@{format_version='1.2';errored=$false;variables=@{account_id=@{value='123456789012'};project_name=@{value='worker-ants'};environment=@{value='dev'}};resource_changes=$changes}
            if($global:DbTestCase -eq 'stale-rds-only'){$plan.Remove('resource_changes');$plan.resource_drift=@(@{address='aws_db_instance.this';change=@{actions=@('delete');before=$global:DbTestState.resources[0].instances[0].attributes;after=$null}})}
            return ($plan | ConvertTo-Json -Depth 30 -Compress)
        }
        'apply' {
            if($args -contains '-destroy' -or @($args | Where-Object {$_ -like '*.tfplan'}).Count -ne 1){throw 'Only a reviewed saved plan may be applied'}
            $global:DbTestApplied=$true
            if($global:DbTestCase -ne 'residual-state'){$global:DbTestState.resources=@();$global:DbTestState.serial++}
            if($global:DbTestCase -eq 'pvc-attachment-during-db-apply'){$global:DbTestVolumes[0].State='in-use';$global:DbTestVolumes[0].Attachments=@(@{InstanceId='i-new'})}
            if($global:DbTestCase -eq 'pvc-owner-during-db-apply'){($global:DbTestVolumes[0].Tags | Where-Object Key -eq 'ebs.csi.aws.com/cluster-name').Value='other-project'}
            return
        }
        default { throw "Unexpected Terraform operation: $verb" }
    }
}
function Read-Host {
    $global:DbTestPrompts++
    if ($global:DbTestCase -eq 'state-race') { $global:DbTestState.serial++ }
    if ($global:DbTestCase -eq 'pvc-attachment-race') { $global:DbTestVolumes[0].State='in-use';$global:DbTestVolumes[0].Attachments=@(@{InstanceId='i-new'}) }
    if ($global:DbTestCase -eq 'pvc-addition-race') { $extra=New-DbTestPvcVolume;$extra.VolumeId='vol-0123456789abcdef1';$global:DbTestVolumes+=@($extra) }
    if ($global:DbTestCase -eq 'pvc-size-race') { $global:DbTestVolumes[0].Size=11 }
    return $global:DbTestAnswer
}
function Start-Sleep { param([int]$Seconds) } # Bounded polling is simulated too.
try {
    $expected=@{
        'wrong-account'='Wrong AWS account';'missing-profile'='was not found';'multiple-profiles'='Multiple AWS CLI profiles';
        'backend-unlocked'='Unexpected backend';'backend-unencrypted'='Unexpected backend';'backend-extra'='Unexpected backend';
        'missing-state'='Missing shared state';'backend-wrong'='Unexpected backend';'read-denied'='AWS rds describe-db-instances failed';
        'malformed-inventory'="expected array 'DBInstances'";'unmanaged-db'='not represented in the reviewed DB state';
        'storage-state'='Unrecognized DB resource';'image-state'='Unrecognized DB resource';'foreign-owner'='Unrecognized DB resource';
        'foreign-vpc'='Unrecognized DB resource';'foreign-arn'='Unrecognized DB resource';'foreign-provider'='Unrecognized DB resource';
        'module-state'='Unrecognized DB resource';'deposed-state'='Unrecognized DB resource';'unexpected-port'='Unrecognized DB resource';
        'snapshot-policy'='Unrecognized DB resource';'protected-live'='deletion protection';'recreated-db'='DB incarnation differs';
        'shared-parameter'='Shared DB dependency';'wrong-workspace'='default workspace';'init-failed'='Terraform init failed';
        'plan-failed'='Terraform plan failed';'apply-failed'='Terraform apply failed';'storage-plan'='Unrecognized DB resource';
        'image-plan'='Unrecognized DB resource';'replacement-plan'='Unexpected plan action';'plan-owner-changed'='Unrecognized DB resource';
        'plan-address-changed'='Unexpected DB plan address';'plan-omits-state-resource'='omitted a reviewed DB resource';
        'cancel'='Cancelled';'state-race'='Shared state changed';'residual-state'='DB managed resources remain';
        'pvc-cancel'='Cancelled';'pvc-attached'='PVC EBS is not detached';'pvc-conflicting-owner'='Ambiguous project PVC EBS';
        'pvc-missing-proof'='Ambiguous project PVC EBS';'pvc-malformed-attachments'="expected array 'Attachments'";
        'pvc-attachment-race'='PVC EBS is not detached';'pvc-addition-race'='PVC EBS selection changed';
        'pvc-read-denied'='AWS ec2 describe-volumes failed';'pvc-delete-denied'='AWS ec2 delete-volume failed';
        'pvc-residual'='PVC EBS deletion is incomplete';
        'pvc-duplicate-tags'='Ambiguous project PVC EBS';'pvc-foreign-cluster-tag'='Ambiguous project PVC EBS';
        'pvc-wrong-case-key'='Ambiguous project PVC EBS';
        'pvc-available-but-attached'='PVC EBS is not detached';'pvc-size-race'='PVC EBS selection changed';
        'pvc-db-apply-failed'='Terraform apply failed';'pvc-attachment-during-db-apply'='PVC EBS is not detached';
        'pvc-owner-during-db-apply'='Ambiguous project PVC EBS';'pvc-poll-read-denied'='AWS ec2 describe-volumes failed';
        'pvc-final-addition-race'='PVC EBS selection changed';
        'residual-db'='DB resources remain';'residual-sg'='DB resources remain';'conflicting-flags'='Choose -PlanOnly or -Apply'
    }
    # PVC lifecycle belongs to destroy-all, never the DB entrypoint.
    foreach ($key in @($expected.Keys)) { if ($key -like 'pvc-*') { $expected.Remove($key) } }
    foreach ($case in @('success','preview','preview-false','default-profile','empty','stale-only','stale-rds-only','same-name-other-vpc','pvc-attached','pvc-preview','pvc-only','pvc-only-preview','pvc-read-denied')+@($expected.Keys | Sort-Object)) {
        Reset-DbTest $case
        $env:AWS_PROFILE='caller-profile';$env:AWS_ACCESS_KEY_ID='test-only-not-real';$env:TF_CLI_ARGS='-target=do-not-use';$env:TF_VAR_db_password='keep-existing-value'
        $options=@{Profile='team-local'}
        if($case -eq 'preview'){$options.PlanOnly=$true}
        if($case -in @('pvc-preview','pvc-only-preview')){$options.PlanOnly=$true}
        if($case -eq 'preview-false'){$options.Apply=$false}
        if($case -eq 'default-profile'){$options=@{PlanOnly=$true};Remove-Item Env:AWS_PROFILE}
        if($case -eq 'multiple-profiles'){$options=@{PlanOnly=$true};Remove-Item Env:AWS_PROFILE}
        if($case -eq 'missing-profile'){$options.Profile='team-sydney'}
        if($case -eq 'conflicting-flags'){$options.PlanOnly=$true;$options.Apply=$true}
        $before=@{};foreach($key in $saved.Keys){$before[$key]=[Environment]::GetEnvironmentVariable($key,'Process')}
        $caught=$false;$message=''
        try { $message=(@(& (Join-Path $fixture 'destroy-db.ps1') @options 6>&1 | ForEach-Object {$_.ToString()}) -join "`n") } catch { $caught=$true;$message=$_.Exception.Message }
        try {
            if($expected.ContainsKey($case)) { if(-not $caught -or -not $message.Contains($expected[$case])){throw "Expected safe failure: $($expected[$case]); got $message"} }
            elseif($caught) { throw "Unexpected error: $message" }
            $applied=$global:DbTestCalls.Contains('tf/apply')
            if($case -notin @('success','pvc-attached','pvc-read-denied','stale-only','stale-rds-only','same-name-other-vpc','apply-failed','residual-state','residual-db','residual-sg','pvc-with-db','pvc-foreign','pvc-root-only','pvc-delete-denied','pvc-residual','pvc-multiple','pvc-db-apply-failed','pvc-attachment-during-db-apply','pvc-owner-during-db-apply','pvc-poll-read-denied','pvc-final-addition-race') -and $applied){throw 'Deletion started before all guards/confirmation passed'}
            if($case -in @('success','stale-only','stale-rds-only','same-name-other-vpc') -and (-not $applied -or $global:DbTestState.resources.Count)){throw 'DB state was not emptied by the saved plan'}
            if($case -in @('preview','preview-false','default-profile') -and ($global:DbTestPrompts -or -not $global:DbTestCalls.Contains('tf/plan'))){throw 'Preview requested confirmation or omitted the deletion plan'}
            if($case -eq 'empty' -and @($global:DbTestCalls | Where-Object {$_ -like 'tf/*'}).Count){throw 'Empty DB state unnecessarily executed Terraform'}
            if(@($global:DbTestCalls | Where-Object {$_ -in @('aws/ec2/describe-volumes','aws/ec2/delete-volume')}).Count){throw 'DB-only entrypoint accessed PVC storage'}
            if($global:DbTestDeletedVolumes.Count){throw 'DB-only entrypoint deleted PVC storage'}
            if($case -in @('pvc-attached','pvc-read-denied') -and -not $applied){throw 'PVC disk blocked independent DB deletion'}
            if($case -eq 'pvc-preview' -and ($applied -or $global:DbTestPrompts -or -not $global:DbTestCalls.Contains('tf/plan'))){throw 'Attached PVC blocked DB preview or preview mutated state'}
            if($case -in @('pvc-only','pvc-only-preview') -and ($global:DbTestPrompts -or @($global:DbTestCalls | Where-Object {$_ -like 'tf/*'}).Count)){throw 'Empty DB must not operate on PVC storage'}
            foreach($key in $before.Keys){if([Environment]::GetEnvironmentVariable($key,'Process') -cne $before[$key]){throw "Caller environment was changed: $key"}}
            if((Get-Location).Path -cne $originalLocation){throw 'Caller location was changed'}
            $passes++;Write-Host "PASS $case"
        } catch { $failures.Add("${case}: $($_.Exception.Message)");Write-Host "FAIL $case $($_.Exception.Message)" }
    }
} finally {
    foreach($key in $saved.Keys){if($null -eq $saved[$key]){Remove-Item -LiteralPath "Env:$key" -ErrorAction SilentlyContinue}else{[Environment]::SetEnvironmentVariable($key,$saved[$key],'Process')}}
    $resolved=[IO.Path]::GetFullPath($fixture)
    $temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')+'\'
    if(-not $resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -or (Split-Path -Leaf $resolved) -notlike 'db-destroy-test-*'){throw 'Unsafe fixture cleanup path'}
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
Write-Host "RESULT $passes passed; $($failures.Count) failed; all AWS/Terraform operations were simulated."
if($failures.Count){throw ($failures -join "`n")}
