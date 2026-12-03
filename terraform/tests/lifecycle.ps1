$ErrorActionPreference = 'Stop'
$lifecycle=Join-Path $PSScriptRoot '../scripts/Team-Lifecycle.ps1'
if(-not (Test-Path $lifecycle)){throw 'FAIL: shared lifecycle backup/connect hooks are missing'}
. $lifecycle
$testRoot = Join-Path $env:TEMP ('team-lifecycle-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $testRoot -Force | Out-Null
foreach ($stack in @('01-network','02-eks','08-postgresql-rds','07-management','09-monitoring-storage')) {
    $path = Join-Path $testRoot "stacks/$stack"
    New-Item -ItemType Directory -Path "$path/.terraform" -Force | Out-Null
    '{"account_id":"123456789012","project_name":"worker-ants","environment":"dev","state_bucket":"worker-ants-dev-123456789012-tfstate"}' | Set-Content "$path/terraform.tfvars.json"
    if($stack -in @('01-network','09-monitoring-storage')){'{"account_id":"123456789012","project_name":"worker-ants","environment":"dev"}' | Set-Content "$path/terraform.tfvars.json"}
    "bucket = `"worker-ants-dev-123456789012-tfstate`"`nkey = `"stacks/$stack/terraform.tfstate`"`nregion = `"ap-northeast-2`"" | Set-Content "$path/backend.hcl"
}
function aws {
    $global:LASTEXITCODE = 0
    if ($args[0] -eq 'sts') {
        return (@{Account=$(if($script:scenario -eq 'wrong-account'){'000000000000'}else{'123456789012'})} | ConvertTo-Json -Compress)
    }
    if ($args[0] -eq 'rds') {
        if ($script:scenario -eq 'inventory-denied') { $global:LASTEXITCODE=1; return '' }
        $db = @()
        if ($script:mode -eq 'destroy' -and $script:scenario -notin @('legacy-storage','checkpoint-no-db') -and -not ($script:scenario -like 'checkpoint-resume-*' -and $script:scenario -ne 'checkpoint-resume-live-db') -and -not $script:calls.Contains('08-postgresql-rds/apply')) { $db = @(@{DBInstanceIdentifier='worker-ants-dev-postgresql';DBInstanceArn='arn:aws:rds:ap-northeast-2:123456789012:db:worker-ants-dev-postgresql';DbiResourceId='db-project';DBSubnetGroup=@{VpcId='vpc-test'}}) }
        if ($script:scenario -eq 'other-db') { $db = @(@{DBInstanceIdentifier='other';DBSubnetGroup=@{VpcId='vpc-test'}}) }
        if ($script:scenario -eq 'db-still-exists' -and $script:calls.Contains('08-postgresql-rds/apply')) { $db = @(@{DBInstanceIdentifier='worker-ants-dev-postgresql';DBSubnetGroup=@{VpcId='vpc-test'}}) }
        return (@{DBInstances=$db} | ConvertTo-Json -Depth 6 -Compress)
    }
    if($args[0] -eq 'eks') {
        $script:calls.Add('eks/describe-cluster')
        $issuer='https://oidc.eks.ap-northeast-2.amazonaws.com/id/NEW123'
        if($script:scenario -eq 'monitoring-cluster-changed' -and $script:calls.Contains('09-monitoring-storage/apply')){$issuer='https://oidc.eks.ap-northeast-2.amazonaws.com/id/NEW456'}
        return (@{cluster=@{name='worker-ants-dev';arn='arn:aws:eks:ap-northeast-2:123456789012:cluster/worker-ants-dev';status='ACTIVE';identity=@{oidc=@{issuer=$issuer}}}} | ConvertTo-Json -Depth 8 -Compress)
    }
    if($args[0] -eq 'iam') {
        $script:calls.Add('iam/get-role')
        if($script:scenario -eq 'monitoring-iam-denied'){$global:LASTEXITCODE=1;return ''}
        $role=$args[([array]::IndexOf($args,'--role-name')+1)]
        $name=switch($role){
            'worker-ants-dev-loki-s3' {'loki'}
            'worker-ants-dev-tempo-s3' {'tempo'}
            'worker-ants-dev-grafana-cloudwatch' {'metrics-grafana'}
            default {throw "Unexpected monitoring role: $role"}
        }
        $issuer='oidc.eks.ap-northeast-2.amazonaws.com/id/NEW123'
        if($script:scenario -eq 'monitoring-stale-trust'){$issuer='oidc.eks.ap-northeast-2.amazonaws.com/id/OLD123'}
        $subject="system:serviceaccount:monitoring:lgtm-$name"
        if($script:scenario -eq 'monitoring-wrong-sa'){$subject='system:serviceaccount:monitoring:*'}
        if($script:scenario -eq 'monitoring-sub-case'){$subject="System:serviceaccount:monitoring:lgtm-$name"}
        if($script:scenario -eq 'monitoring-empty-sub'){$subject=@()}
        if($script:scenario -eq 'monitoring-multiple-sub'){$subject=@($subject,'system:serviceaccount:monitoring:other')}
        $audience=if($script:scenario -eq 'monitoring-aud-case'){'STS.AMAZONAWS.COM'}else{'sts.amazonaws.com'}
        $federated="arn:aws:iam::123456789012:oidc-provider/$issuer"
        if($script:scenario -eq 'monitoring-arn-case'){$federated=$federated.Replace('NEW123','new123')}
        $statement=@{Effect='Allow';Action='sts:AssumeRoleWithWebIdentity';Principal=@{Federated=$federated};Condition=@{StringEquals=@{"${issuer}:aud"=$audience;"${issuer}:sub"=$subject}}}
        if($script:scenario -eq 'monitoring-singletons'){
            $statement.Action=@($statement.Action)
            $statement.Principal.Federated=@($federated)
            $statement.Condition.StringEquals["${issuer}:aud"]=@($audience)
            $statement.Condition.StringEquals["${issuer}:sub"]=@($subject)
        }
        $statements=@($statement)
        if($script:scenario -eq 'monitoring-extra-trust'){$statements+=$statement}
        return (@{Role=@{AssumeRolePolicyDocument=@{Statement=$statements}}} | ConvertTo-Json -Depth 12 -Compress)
    }
    throw "Unexpected AWS request: $($args[0])"
}
function terraform {
    $global:LASTEXITCODE=0
    $stack=Split-Path -Leaf ($args[0] -replace '^-chdir=','')
    $verb=$args[1]
    $script:calls.Add("$stack/$verb")
    switch($verb) {
        'init' { return }
        'workspace' { return 'default' }
        'state' {
            if($args[2] -ne 'pull'){throw 'Unexpected state mutation'}
            if($script:scenario -eq 'checkpoint-resume-state-error'){$global:LASTEXITCODE=1;return}
            if($script:scenario -eq 'checkpoint-resume-state-invalid'){return '{"resources":null}'}
            $resources=@(@{mode='managed';instances=@(@{attributes=@{id='tracked-resource'}})})
            if($script:scenario -like 'checkpoint-resume-*'){
                if($stack -ne '01-network' -or $script:scenario -eq 'checkpoint-resume-all-empty'){
                    $resources=@(@{mode='data';instances=@(@{attributes=@{id='obsolete-eks-query'}})},@{mode='managed';instances=@()})
                    if($stack -eq '08-postgresql-rds'){$resources=@()}
                }
                if($script:scenario -eq 'checkpoint-resume-managed-remains' -and $stack -eq '07-management'){$resources+=@{mode='managed';instances=@(@{attributes=@{id='remaining-bastion'}})}}
            }
            return (@{version=4;resources=$resources} | ConvertTo-Json -Depth 8 -Compress)
        }
        'output' {
            if($script:scenario -eq 'checkpoint-resume-network-handoff' -and $stack -eq '01-network'){return '{}'}
            if($stack -eq '09-monitoring-storage'){return '{"cluster_name":"worker-ants-dev","region":"ap-northeast-2","namespace":"monitoring","workloads":{}}'}
            return '{"account_id":"123456789012","region":"ap-northeast-2","vpc_id":"vpc-test","identifier":"worker-ants-dev-postgresql"}'
        }
        'plan' {
            if($script:scenario -like 'checkpoint-resume-*' -and ($script:scenario -eq 'checkpoint-resume-all-empty' -or ($stack -ne '01-network' -and -not ($stack -eq '07-management' -and $script:scenario -eq 'checkpoint-resume-managed-remains')))){throw 'Empty stack plan evaluated a removed dependency'}
            if($script:scenario -eq 'monitoring-plan-failed' -and $stack -eq '09-monitoring-storage'){$global:LASTEXITCODE=1;return}
            if($script:scenario -eq 'plan-failed' -or ($script:scenario -eq 'late-plan-failed' -and $stack -eq '07-management')) { $global:LASTEXITCODE=1; return }
            $out=($args | Where-Object {$_ -like '-out=*'}) -replace '^-out=',''
            'reviewed plan' | Set-Content -LiteralPath $out
            if($stack -eq '08-postgresql-rds'){$script:reviewedDbPlan=$out}
            return
        }
        'show' {
            $actions=if($script:mode -eq 'destroy'){@('delete')}elseif($script:scenario -eq 'replacement'){@('delete','create')}else{@('create')}
            if($script:scenario -eq 'late-replacement' -and $stack -eq '07-management'){$actions=@('delete','create')}
            if($script:scenario -eq 'monitoring-replacement' -and $stack -eq '09-monitoring-storage'){$actions=@('delete','create')}
            $type=if($stack -eq '08-postgresql-rds'){'aws_db_instance'}else{'aws_instance'}
            if($script:scenario -in @('legacy-storage','checkpoint-no-db') -and $type -eq 'aws_db_instance'){$actions=@('no-op')}
            $before=@{identifier='worker-ants-dev-postgresql';arn='arn:aws:rds:ap-northeast-2:123456789012:db:worker-ants-dev-postgresql';resource_id='db-project';db_name='app';engine='postgres'}
            if($script:scenario -eq 'foreign-db-plan'){$before.identifier='other-db'}
            $resources=@(@{mode='managed';type=$type;change=@{actions=$actions;before=$before}})
            if($script:scenario -like 'fresh-db-*' -and $type -eq 'aws_db_instance'){
                $dbAction=if($script:scenario -in @('fresh-db-create','fresh-db-empty-create')){'create'}else{'no-op'}
                $dbBefore=if($dbAction -eq 'create'){$null}else{$before}
                $resources=@(@{mode='managed';type=$type;change=@{actions=@($dbAction);before=$dbBefore;after=@{identifier='worker-ants-dev-postgresql';engine='postgres';db_name='app'}}})
            }
            if($script:scenario -eq 'managed-cache' -and $stack -eq '02-eks'){$type='aws_elasticache_serverless_cache';$resources=@(@{mode='managed';type=$type;change=@{actions=$actions;before=$before}})}
            if($script:mode -eq 'destroy' -and $stack -eq '02-eks'){
                $resources+=@{address='aws_elasticache_cluster.redis';mode='managed';type='aws_elasticache_cluster';change=@{actions=@('delete');before=@{cluster_id='worker-ants-dev-redis';arn='arn:aws:elasticache:ap-northeast-2:123456789012:cluster:worker-ants-dev-redis';engine='redis';tags=@{Project='worker-ants';Environment='dev'}}}}
            }
            if($script:scenario -eq 'ecr-deletion' -and $stack -eq '02-eks'){$resources=@(@{mode='managed';type='aws_ecr_repository';change=@{actions=$actions;before=@{force_delete=$true}}})}
            if($script:scenario -eq 'release-bastion-eip' -and $stack -eq '07-management'){
                $resources+=@(
                    @{address='aws_eip_association.management';mode='managed';type='aws_eip_association';change=@{actions=@('delete');before=@{allocation_id='eipalloc-test'}}},
                    @{address='aws_eip.management';mode='managed';type='aws_eip';change=@{actions=@('delete');before=@{id='eipalloc-test';domain='vpc'}}}
                )
            }
            if($script:scenario -eq 'password-rotation' -and $type -eq 'aws_db_instance'){$resources=@(@{mode='managed';type=$type;change=@{actions=@('update');before=@{password_wo_version=1};after=@{password_wo_version=2}}})}
            if($script:scenario -eq 'extra-db-plan' -and $type -eq 'aws_db_instance'){$resources+=$resources[0]}
            if($script:scenario -in @('addon-downgrade','addon-upgrade') -and $stack -eq '02-eks'){
                $version=if($script:scenario -eq 'addon-downgrade'){'v1.11.4-eksbuild.60'}else{'v1.11.4-eksbuild.80'}
                $resources=@(@{mode='managed';type='aws_eks_addon';change=@{actions=@('update');before=@{addon_version='v1.11.4-eksbuild.79'};after=@{addon_version=$version}}})
            }
            if($script:scenario -like 'forget-*'){
                if($stack -eq '02-eks' -and $script:scenario -ne 'forget-missing-owner'){
                    $ownerId=if($script:scenario -eq 'forget-wrong-owner'){'other-access'}else{'shared-access'}
                    $ownerAction=if($script:scenario -eq 'forget-changing-owner'){'update'}else{'no-op'}
                    $resources+=@{mode='managed';address='aws_eks_access_entry.bastion_access';type='aws_eks_access_entry';change=@{actions=@($ownerAction);before=@{id=$ownerId};after=@{id=$ownerId}}}
                }
                if($stack -eq '07-management'){
                    $address=if($script:scenario -eq 'forget-unapproved'){'aws_instance.management'}else{'aws_eks_access_entry.management_access'}
                    $resources=@(@{mode='managed';address=$address;type='aws_eks_access_entry';change=@{actions=@('forget');before=@{id='shared-access'}}})
                }
            }
            if($script:scenario -eq 'late-plan-tampered' -and $stack -eq '07-management'){
                $planFile=Join-Path (Split-Path -Parent $args[3]) '01-network.tfplan'
                'tampered plan' | Set-Content -LiteralPath $planFile
            }
            $outputs=@{handoff=@{actions=@('no-op');after_unknown=$false}}
            if(($script:scenario -eq 'network-handoff-change' -and $stack -eq '01-network') -or ($script:scenario -eq 'eks-handoff-change' -and $stack -eq '02-eks')){
                $outputs.handoff=@{actions=@('update');after_unknown=@{vpc_id=$true}}
            }
            if($script:scenario -eq 'network-handoff-unknown' -and $stack -eq '01-network'){
                $outputs.handoff=@{actions=@('no-op');after_unknown=@{data_subnet_ids=@{a=$true}}}
            }
            return (@{variables=@{account_id=@{value='123456789012'};environment=@{value='dev'};project_name=@{value='worker-ants'}};resource_changes=$resources;output_changes=$outputs} | ConvertTo-Json -Depth 9 -Compress)
        }
        'apply' {
            if(($stack -eq '08-postgresql-rds' -and $script:scenario -eq 'db-failed') -or ($stack -eq '09-monitoring-storage' -and $script:scenario -eq 'monitoring-apply-failed')){$global:LASTEXITCODE=1}
            return
        }
        default { throw "Unexpected Terraform verb: $verb" }
    }
}
function Invoke-TeamBackup {
    param([string]$Profile,[string]$RunId)
    $script:calls.Add('backup/verify')
    if($script:scenario -in @('backup-failed','s3-upload-failed')){throw 'Simulated backup or S3 upload failure'}
    return 'test-receipt.json'
}
function Assert-TeamBackupReceipt {
    param([string]$Profile,[string]$RunId,[string]$Receipt)
    $script:calls.Add('backup/recheck')
    if($script:scenario -like 'checkpoint-*' -and ($RunId -ne ('b'*32) -or $Receipt -notlike '*checkpoint-receipt.json')){throw 'Preserved backup identity was not used'}
    if($script:scenario -eq 'checkpoint-expired'){throw 'Preserved backup is no longer fresh'}
    if($script:scenario -eq 'checkpoint-expired-late' -and @($script:calls | Where-Object {$_ -eq 'backup/recheck'}).Count -gt 1){throw 'Preserved backup expired immediately before deletion'}
    if($script:scenario -eq 'receipt-changed'){throw 'Simulated receipt corruption'}
    if($script:scenario -eq 's3-removed-before-delete' -and @($script:calls | Where-Object {$_ -eq 'backup/recheck'}).Count -gt 1){throw 'S3 copy disappeared before RDS apply'}
}
function Assert-TeamPreservationCheckpoint {
    param([string]$SourceRoot,[string]$Profile,[string]$Checkpoint,[string]$Settings,[string]$BackupRun,[string]$BackupReceipt,[switch]$DiscardData)
    $script:calls.Add('checkpoint/verify')
    if($Checkpoint -cne ('a'*32) -or $Profile -ne 'team-lifecycle'){throw 'Wrong checkpoint identity or effective profile'}
    if($case -like 'discard-*'){
        if(-not $DiscardData -or $BackupRun -or $BackupReceipt){throw 'Discard mode lost its exact policy or invented a backup'}
        if($script:scenario -eq 'checkpoint-mismatch'){throw 'Discard checkpoint no longer matches live storage'}
        if($script:scenario -eq 'plan-changed'){'changed plan' | Set-Content -LiteralPath $script:reviewedDbPlan}
        return
    }
    if($DiscardData){throw 'Preservation path unexpectedly discarded data'}
    if($script:scenario -notin @('checkpoint-no-db','checkpoint-no-backup') -and $script:scenario -notlike 'checkpoint-resume-*' -and ($BackupRun -ne ('b'*32) -or $BackupReceipt -notlike '*checkpoint-receipt.json')){throw 'Verifier did not receive the backup selected for deletion'}
    if($script:scenario -in @('checkpoint-no-db','checkpoint-no-backup') -and ($BackupRun -or $BackupReceipt)){throw 'Absent checkpoint backup was invented'}
    if($script:scenario -eq 'checkpoint-mismatch'){throw 'Checkpoint no longer matches live storage'}
}
function Assert-TeamStorageScope {
    param([string]$Profile)
    $script:calls.Add('storage/check')
    if($script:scenario -eq 'legacy-storage'){throw 'Unbacked legacy PostgreSQL PVC'}
}
function Protect-TeamRun { param([string]$Path) }
function Test-TeamDbInputs { param([string]$Settings,[string]$Receipt,[string]$Image) }
function Invoke-TeamDbConnect { param([string]$Profile,[string]$Handoff,[string]$Settings,[string]$Receipt,[string]$Image)
    $script:calls.Add('db/connect')
    if($script:scenario -eq 'connect-failed'){throw 'Simulated DB connection failure'}
}
$cases=@('preview','deploy','destroy','db-failed','plan-failed','replacement','wrong-account','other-db','inventory-denied','db-still-exists','backup-failed','receipt-changed','foreign-db-plan','extra-db-plan','legacy-storage','connect-failed','infrastructure-only','writes-not-stopped','managed-cache','ecr-deletion','password-rotation','late-plan-failed','late-replacement','addon-downgrade','addon-upgrade','late-plan-tampered','forget-valid','forget-missing-owner','forget-wrong-owner','forget-changing-owner','forget-unapproved','network-handoff-change','eks-handoff-change','network-handoff-unknown')
$cases+=@('monitoring-only','monitoring-preview','rds-only','monitoring-plan-failed','monitoring-apply-failed','monitoring-replacement','monitoring-stale-trust','monitoring-wrong-sa','monitoring-extra-trust','monitoring-iam-denied','monitoring-cluster-changed','monitoring-bad-backend')
$cases+=@('monitoring-sub-case','monitoring-aud-case','monitoring-arn-case','monitoring-empty-sub','monitoring-multiple-sub','monitoring-singletons')
$cases+=@('s3-upload-failed','s3-removed-before-delete')
$cases+=@('fresh-db-create','fresh-db-existing')
$cases+=@('fresh-db-empty-create','fresh-db-empty-existing','fresh-db-empty-full-scope','fresh-db-empty-preview','fresh-db-empty-infrastructure-only','fresh-db-empty-monitoring-only','fresh-db-empty-rebuild','fresh-db-empty-destroy')
$cases+=@('release-bastion-eip')
$cases+=@('checkpoint-valid','checkpoint-mismatch','checkpoint-expired','checkpoint-expired-late','checkpoint-bad-id','checkpoint-missing-run','checkpoint-missing-receipt','checkpoint-unscoped-backup','checkpoint-rds-only','checkpoint-no-db','checkpoint-no-backup')
$cases+=@('checkpoint-resume-empty-states','checkpoint-resume-managed-remains','checkpoint-resume-all-empty','checkpoint-resume-live-db','checkpoint-resume-state-error','checkpoint-resume-state-invalid','checkpoint-resume-network-handoff')
$cases+=@('discard-valid','discard-checkpoint-no-db','discard-checkpoint-mismatch','discard-no-checkpoint','discard-bad-id','discard-rds-only','discard-preview','discard-deploy','discard-backup-run','discard-backup-receipt','discard-backup-pair','discard-restore-receipt','discard-writes-not-stopped','discard-foreign-db-plan','discard-extra-db-plan','discard-wrong-account','discard-other-db','discard-inventory-denied','discard-managed-cache','discard-ecr-deletion','discard-plan-changed','discard-db-still-exists')
foreach($case in $cases) {
    $script:scenario=$case
    if($case -like 'discard-*'){$script:scenario=$case.Substring(8)}
    $script:mode=if($case -in @('preview','destroy','db-failed','other-db','inventory-denied','db-still-exists','backup-failed','receipt-changed','foreign-db-plan','extra-db-plan','legacy-storage','writes-not-stopped','managed-cache','ecr-deletion')){'destroy'}else{'deploy'}
    if($case -like 's3-*' -or $case -eq 'release-bastion-eip'){$script:mode='destroy'}
    if($case -like 'checkpoint-*'){$script:mode='destroy'}
    if($case -like 'discard-*'){$script:mode=if($case -eq 'discard-deploy'){'deploy'}else{'destroy'}}
    if($case -eq 'fresh-db-empty-destroy'){$script:mode='destroy'}
    $script:calls=[Collections.Generic.List[string]]::new()
    $failed=$false
    $env:TF_VAR_db_password='test-only-password-42'
    $env:AWS_PROFILE='fixture-original-profile'
    $env:AWS_REGION='fixture-original-region'
    $extra=@{}
    if($case -in @('monitoring-only','monitoring-preview')){$extra.MonitoringOnly=$true}
    if($case -eq 'rds-only'){$extra.RdsOnly=$true}
    if($case -like 'fresh-db-*'){
        $extra.RdsOnly=$true;$extra.RequireNewDatabase=$true
        if($case -notlike 'fresh-db-empty-*'){$extra.RestoreReceipt='test-receipt.json'}
        if($case -eq 'fresh-db-empty-full-scope'){$extra.Remove('RdsOnly')}
        if($case -eq 'fresh-db-empty-monitoring-only'){$extra.MonitoringOnly=$true}
        if($case -eq 'fresh-db-empty-rebuild'){$extra.RebuildInfrastructure=$true}
    }
    if($case -like 'checkpoint-*'){
        $extra.PreservationCheckpoint=('a'*32);$extra.BackupRun=('b'*32);$extra.BackupReceipt='checkpoint-receipt.json'
        switch($case){
            'checkpoint-bad-id' {$extra.PreservationCheckpoint='../untrusted'}
            'checkpoint-missing-run' {$extra.Remove('BackupRun')}
            'checkpoint-missing-receipt' {$extra.Remove('BackupReceipt')}
            'checkpoint-unscoped-backup' {$extra.Remove('PreservationCheckpoint')}
            'checkpoint-rds-only' {$extra.RdsOnly=$true}
            'checkpoint-no-db' {$extra.Remove('BackupRun');$extra.Remove('BackupReceipt')}
            'checkpoint-no-backup' {$extra.Remove('BackupRun');$extra.Remove('BackupReceipt')}
        }
        if($case -like 'checkpoint-resume-*'){$extra.Remove('BackupRun');$extra.Remove('BackupReceipt')}
    }
    if($case -like 'discard-*'){
        $extra.PreservationCheckpoint=('a'*32);$extra.DiscardData=$true
        switch($case){
            'discard-no-checkpoint' {$extra.Remove('PreservationCheckpoint')}
            'discard-bad-id' {$extra.PreservationCheckpoint='../untrusted'}
            'discard-rds-only' {$extra.RdsOnly=$true}
            'discard-backup-run' {$extra.BackupRun=('b'*32)}
            'discard-backup-receipt' {$extra.BackupReceipt='checkpoint-receipt.json'}
            'discard-backup-pair' {$extra.BackupRun=('b'*32);$extra.BackupReceipt='checkpoint-receipt.json'}
            'discard-restore-receipt' {$extra.RestoreReceipt='restore-receipt.json'}
        }
    }
    $monitoringBackend=Join-Path $testRoot 'stacks/09-monitoring-storage/backend.hcl'
    $originalBackend=Get-Content -Raw -LiteralPath $monitoringBackend
    if($case -eq 'monitoring-bad-backend'){Set-Content -LiteralPath $monitoringBackend -Value ($originalBackend.Replace('ap-northeast-2','ap-southeast-2'))}
    try { Invoke-TeamLifecycle -SourceRoot $testRoot -Profile test -Mode $script:mode -Apply:($case -notin @('preview','monitoring-preview','discard-preview','fresh-db-empty-preview')) -WritesStopped:($case -notin @('writes-not-stopped','discard-writes-not-stopped')) -InfrastructureOnly:($case -in @('infrastructure-only','fresh-db-empty-infrastructure-only')) @extra } catch { $failed=$true; Write-Host $_.Exception.Message }
    finally {Set-Content -LiteralPath $monitoringBackend -Value $originalBackend}
    $expectedFailure=$case -notin @('preview','deploy','destroy','infrastructure-only','forget-valid','monitoring-only','monitoring-preview','rds-only','monitoring-singletons','fresh-db-create','checkpoint-valid','checkpoint-no-db','checkpoint-resume-empty-states','checkpoint-resume-managed-remains','checkpoint-resume-all-empty')
    if($case -in @('discard-valid','discard-checkpoint-no-db')){$expectedFailure=$false}
    if($case -eq 'fresh-db-empty-create'){$expectedFailure=$false}
    if($failed -ne $expectedFailure) { throw "Unexpected result for $case : $failed" }
    if($env:AWS_PROFILE -ne 'fixture-original-profile' -or $env:AWS_REGION -ne 'fixture-original-region' -or $env:TF_VAR_db_password -ne 'test-only-password-42'){throw 'Caller environment was not restored'}
    $applied=@($script:calls | Where-Object {$_ -like '*/apply'})
    if($case -like 'fresh-db-empty-*'){
        if($case -eq 'fresh-db-empty-create'){
            if(($applied -join ',') -ne '08-postgresql-rds/apply'){throw 'Fresh DB create did not stay within the DB stack'}
        }elseif($applied.Count){throw 'Fresh DB creation applied an existing DB or incompatible scope'}
    }
    if($case -like 'discard-*'){
        if($script:calls.Contains('backup/verify') -or $script:calls.Contains('backup/recheck') -or $script:calls.Contains('storage/check')){throw 'Discard mode created or verified a backup or bypassed its checkpoint with the blanket storage gate'}
        if(-not $expectedFailure){
            if(($applied -join ',') -ne '08-postgresql-rds/apply,07-management/apply,02-eks/apply,01-network/apply'){throw 'Verified discard did not preserve the ordered deletion plan'}
            if(-not $script:calls.Contains('checkpoint/verify') -or $script:calls.IndexOf('checkpoint/verify') -gt $script:calls.IndexOf($applied[0])){throw 'Data discard applied before checkpoint verification'}
        }elseif($case -eq 'discard-db-still-exists'){
            if(($applied -join ',') -ne '08-postgresql-rds/apply'){throw 'Discard continued while the database still existed'}
        }elseif($applied.Count){throw "Unverified or unsafe discard applied infrastructure: $case"}
    }
    if($case -like 'checkpoint-*'){
        if($script:calls.Contains('backup/verify') -or $script:calls.Contains('storage/check')){throw 'Checkpoint path created another backup or used the blanket storage gate'}
        if($expectedFailure -and $applied.Count){throw 'Invalid preservation checkpoint allowed infrastructure deletion'}
        if($case -like 'checkpoint-resume-*' -and -not $expectedFailure){
            $expectedApplies=switch($case){'checkpoint-resume-empty-states' {'01-network/apply'};'checkpoint-resume-managed-remains' {'07-management/apply,01-network/apply'};default {''}}
            if(($applied -join ',') -ne $expectedApplies){throw 'Resume skipped tracked managed resources or applied an empty stack'}
            if(-not $script:calls.Contains('checkpoint/verify') -or $script:calls.Contains('backup/recheck')){throw 'Resume skipped checkpoint verification or invented a DB backup'}
            if($applied.Count -and $script:calls.IndexOf('checkpoint/verify') -gt $script:calls.IndexOf($applied[0])){throw 'Resume applied before checkpoint verification'}
            if($case -eq 'checkpoint-resume-all-empty' -and $script:calls.Contains('01-network/output')){throw 'Resume required deleted network outputs'}
        }
        if($case -eq 'checkpoint-no-db' -and ($applied.Count -ne 4 -or $script:calls.Contains('backup/recheck'))){throw 'An absent DB required or invented a backup receipt'}
        if($case -eq 'checkpoint-valid'){
            if(($applied -join ',') -ne '08-postgresql-rds/apply,07-management/apply,02-eks/apply,01-network/apply'){throw 'Valid preservation checkpoint did not run ordered destruction'}
            if($script:calls.IndexOf('checkpoint/verify') -gt $script:calls.IndexOf('backup/recheck') -or @($script:calls | Where-Object {$_ -eq 'backup/recheck'}).Count -ne 2){throw 'Preserved storage or fresh backup was not reverified before deletion'}
        }
    }
    if($case -notlike 'checkpoint-*' -and $case -notlike 'discard-*' -and @($script:calls | Where-Object {$_ -like '*/state'}).Count){throw 'Legacy scope unexpectedly acquired empty-state skipping'}
    if($case -eq 'fresh-db-existing' -and $applied.Count){throw 'Recovery applied an existing DB plan'}
    if($case -eq 'preview' -and $applied.Count) {throw 'Preview mutated infrastructure'}
    if($case -eq 'preview' -and $script:calls.Contains('backup/verify')) {throw 'Preview created a backup Pod'}
    if($case -in @('deploy','infrastructure-only') -and ($applied -join ',') -ne '01-network/apply,02-eks/apply,09-monitoring-storage/apply,08-postgresql-rds/apply,07-management/apply') {throw 'S3 roles must reconnect immediately after EKS and before dependent deployments'}
    if($case -eq 'destroy' -and ($applied -join ',') -ne '08-postgresql-rds/apply,07-management/apply,02-eks/apply,01-network/apply') {throw 'Wrong destruction order'}
    if($case -eq 'release-bastion-eip' -and $applied.Count){throw 'Retained management IP deletion must fail before any apply'}
    if($case -eq 'db-failed' -and ($applied -join ',') -ne '08-postgresql-rds/apply') {throw 'Failure did not stop dependencies'}
    if($case -eq 'db-still-exists' -and $script:calls.Contains('01-network/apply')) {throw 'Network removed with a DB still present'}
    if($case -in @('plan-failed','replacement','wrong-account','other-db','inventory-denied') -and $applied.Count) {throw 'Preflight failure mutated infrastructure'}
    if($case -in @('late-plan-failed','late-replacement','addon-downgrade','addon-upgrade','password-rotation','late-plan-tampered') -and $applied.Count){throw "Late preflight failure applied earlier stacks: $case"}
    if($case -like 'forget-*' -and $case -ne 'forget-valid' -and $applied.Count){throw 'Unverified state removal applied infrastructure'}
    if($case -in @('network-handoff-change','eks-handoff-change','network-handoff-unknown') -and $applied.Count){throw 'A saved downstream plan used an obsolete handoff'}
    if($case -eq 'forget-valid' -and $applied.Count -ne 5){throw 'Verified duplicate ownership did not migrate'}
    if($case -in @('deploy','infrastructure-only') -and $script:calls.IndexOf('07-management/show') -gt $script:calls.IndexOf('01-network/apply')){throw 'Deployment started before every plan was checked'}
    if($case -in @('backup-failed','receipt-changed','s3-upload-failed','s3-removed-before-delete') -and $applied.Count){throw 'Backup or S3 failure allowed deletion'}
    if($case -in @('foreign-db-plan','extra-db-plan','legacy-storage','writes-not-stopped','managed-cache','ecr-deletion') -and ($applied.Count -or $script:calls.Contains('backup/verify'))){throw 'Wrong deletion scope passed preflight'}
    if($case -eq 'password-rotation' -and ($script:calls.Contains('08-postgresql-rds/apply') -or $script:calls.Contains('db/connect'))){throw 'Unexpected password rotation was applied'}
    if($case -eq 'destroy' -and (-not $script:calls.Contains('backup/recheck') -or $script:calls.IndexOf('backup/recheck') -gt $script:calls.IndexOf('08-postgresql-rds/apply'))){throw 'Deletion ran before backup verification'}
    if($case -eq 'deploy' -and $script:calls[-1] -ne 'db/connect'){throw 'Connect did not run after infrastructure'}
    if($case -in @('preview','infrastructure-only') -and $script:calls.Contains('db/connect')){throw 'Unexpected connection mutation'}
    if($case -in @('writes-not-stopped','managed-cache') -and $applied.Count){throw 'Unsafe deletion was allowed'}
    if($case -eq 'monitoring-only' -and ($applied -join ',') -ne '09-monitoring-storage/apply'){throw 'Monitoring retry touched unrelated infrastructure'}
    if($case -eq 'monitoring-preview' -and ($applied.Count -or $script:calls.Contains('iam/get-role'))){throw 'Monitoring preview applied or claimed verified live roles'}
    if($case -in @('monitoring-only','monitoring-preview') -and $script:calls.Contains('db/connect')){throw 'Monitoring retry touched DB credentials'}
    if($case -eq 'rds-only' -and (($applied -join ',') -ne '08-postgresql-rds/apply' -or $script:calls.Contains('09-monitoring-storage/plan'))){throw 'RDS-only unexpectedly handled S3'}
    if($case -eq 'deploy' -and $script:calls.IndexOf('09-monitoring-storage/plan') -lt $script:calls.IndexOf('02-eks/apply')){throw 'S3 plan used the previous EKS identity'}
    if($case -in @('monitoring-plan-failed','monitoring-apply-failed','monitoring-replacement','monitoring-stale-trust','monitoring-wrong-sa','monitoring-extra-trust','monitoring-iam-denied','monitoring-cluster-changed','monitoring-sub-case','monitoring-aud-case','monitoring-arn-case','monitoring-empty-sub','monitoring-multiple-sub') -and ($script:calls.Contains('08-postgresql-rds/apply') -or $script:calls.Contains('07-management/apply') -or $script:calls.Contains('db/connect'))){throw 'Monitoring failure did not stop later deployment'}
    if($case -eq 'monitoring-bad-backend' -and $applied.Count){throw 'Wrong monitoring backend was discovered after applying infrastructure'}
    Write-Host "PASS $case"
}
Write-Host "$($cases.Count) lifecycle scenarios passed. Test fixtures: $testRoot"
