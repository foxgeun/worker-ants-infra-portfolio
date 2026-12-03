# Shared dev-only orchestration. Loading this file never calls AWS.
. (Join-Path $PSScriptRoot 'Monitoring-Storage.ps1')
. (Join-Path $PSScriptRoot 'Infrastructure-Restore.ps1')
function Invoke-TeamTerraform {
    param([string]$SourceRoot, [string]$Stack, [string[]]$Arguments)
    & terraform "-chdir=$(Join-Path $SourceRoot "stacks/$Stack")" @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Terraform $($Arguments[0]) failed in $Stack; remaining operations stopped." }
}
function Test-TeamManagedState {
    param([string]$SourceRoot,[string]$Stack)
    # A completed destroy can leave data-source queries that fail once EKS is gone.
    # Inspect raw state privately; only an exact absence of managed instances skips planning.
    $raw=Invoke-TeamTerraform $SourceRoot $Stack @('state','pull')
    try{$state=($raw -join "`n") | ConvertFrom-Json}catch{throw "Unreadable Terraform state in $Stack; deletion stopped."}
    if($state.version -ne 4 -or $state.resources -isnot [Array]){throw "Incomplete Terraform state in $Stack; deletion stopped."}
    $managed=$false
    foreach($resource in $state.resources){
        if(@('managed','data') -cnotcontains $resource.mode -or $resource.instances -isnot [Array]){throw "Incomplete resource state in $Stack; deletion stopped."}
        foreach($instance in $resource.instances){if($null -eq $instance){throw "Incomplete instance state in $Stack; deletion stopped."}}
        if($resource.mode -ceq 'managed' -and $resource.instances.Count -gt 0){$managed=$true}
    }
    return $managed
}
function Test-TeamDisposableCache {
    param($Resource)
    # Team decision: this development Redis holds disposable cache data.
    # Match the existing resource exactly; other persistent stores stay protected.
    $before=$Resource.change.before
    return ($Resource.type -ceq 'aws_elasticache_cluster' -and
        $Resource.address -ceq 'aws_elasticache_cluster.redis' -and
        $before.cluster_id -ceq 'worker-ants-dev-redis' -and
        $before.arn -ceq 'arn:aws:elasticache:ap-northeast-2:123456789012:cluster:worker-ants-dev-redis' -and
        $before.engine -ceq 'redis' -and
        $before.tags.Project -ceq 'worker-ants' -and $before.tags.Environment -ceq 'dev')
}
function Assert-TeamPlan {
    param($Plan, [string]$Mode)
    if ($Plan.errored -or $Plan.variables.account_id.value -ne '123456789012' -or $Plan.variables.environment.value -ne 'dev' -or $Plan.variables.project_name.value -ne 'worker-ants') { throw 'Incomplete plan or wrong account/environment.' }
    foreach ($resource in @($Plan.resource_changes | Where-Object mode -eq 'managed')) {
        $actions=@($resource.change.actions)
        if($resource.type -eq 'aws_eip' -and $actions -contains 'delete' -and ($resource.address -ceq 'aws_eip.management' -or ($Plan.variables.management_eip_allocation_id.value -and $resource.change.before.id -ceq $Plan.variables.management_eip_allocation_id.value) -or $resource.change.before.id -ceq 'eipalloc-093fad2778db17934' -or $resource.change.before.public_ip -ceq 'x.x.x.x')){throw 'The retained management IP must not be released; deletion blocked.'}
        if($Mode -eq 'deploy' -and $resource.type -eq 'aws_eks_addon' -and $resource.change.before -and $resource.change.before.addon_version -ne $resource.change.after.addon_version){throw 'Existing EKS add-on version changes require a separate reviewed upgrade/downgrade; normal restore/deploy stopped.'}
        if($Mode -eq 'destroy' -and $actions -contains 'delete' -and $resource.type -eq 'aws_ecr_repository'){throw 'Container image repositories require a separate preservation/recovery policy; full deletion blocked.'}
        if($Mode -eq 'destroy' -and $actions -contains 'delete' -and ($resource.type -match '^aws_(elasticache_(cluster|replication_group|serverless_cache)|memorydb_cluster|dynamodb_table|docdb_cluster|neptune_cluster|redshift_cluster|msk_cluster|msk_serverless_cluster|opensearch_domain|elasticsearch_domain|efs_file_system)$') -and -not (Test-TeamDisposableCache $resource)){throw "Persistent resource $($resource.address) ($($resource.type)) is outside the PostgreSQL backup and disposable development Redis policy; deletion blocked."}
        if($Mode -eq 'deploy' -and $resource.type -eq 'aws_db_instance' -and $resource.change.before -and $resource.change.before.password_wo_version -ne $resource.change.after.password_wo_version){throw 'Administrator password rotation requires a separate coordinated change; normal restore/deploy stopped.'}
        if ($Mode -eq 'deploy' -and $actions -contains 'delete') { throw 'Normal deployment would delete or replace existing resources. Review the plan separately.' }
        if ($Mode -eq 'destroy' -and @($actions | Where-Object {$_ -notin @('delete','no-op')}).Count) { throw 'Unexpected action in destroy plan.' }
    }
}
function Assert-TeamPlanSet {
    param($Plans, [ValidateSet('deploy','destroy')][string]$Mode='deploy')
    # The same live access resources were accidentally tracked by two stacks.
    # Forget only the duplicate management entries after proving EKS owns them.
    $owners=@{
        'aws_eks_access_entry.management_access'='aws_eks_access_entry.bastion_access'
        'aws_eks_access_policy_association.management_admin_policy'='aws_eks_access_policy_association.bastion_admin'
    }
    foreach($item in $Plans){
        if((Get-FileHash $item.Path -Algorithm SHA256).Hash -ne $item.Hash){throw 'Reviewed plan file changed; no apply was started.'}
        if($Mode -eq 'deploy' -and $item.Stack -in @('01-network','02-eks')){
            $dependentStacks=if($item.Stack -eq '01-network'){@('02-eks','08-postgresql-rds','07-management')}else{@('08-postgresql-rds','07-management')}
            $hasDependents=@($Plans | Where-Object {$_.Stack -in $dependentStacks}).Count -gt 0
            $handoff=$item.Document.output_changes.handoff
            # Unknown markers in Terraform JSON are booleans or nested boolean maps.
            $unknown=($handoff.after_unknown | ConvertTo-Json -Depth 100 -Compress) -match '\btrue\b'
            if($hasDependents -and $handoff -and (($handoff.actions -join ',') -ne 'no-op' -or $unknown)){
                throw 'An upstream handoff would change or is unknown. Rebuild that dependency in a separately reviewed phase, then generate fresh downstream plans; no apply was started.'
            }
        }
        foreach($resource in @($item.Document.resource_changes | Where-Object {$_.mode -eq 'managed' -and $_.change.actions -contains 'forget'})){
            if($item.Stack -eq '07-management' -and $resource.address -ceq 'aws_eip.management'){
                # Terraform 1.15 omits already-read data sources from planned_values.
                # Prove the configured lookup and its resolved association/output instead.
                $lookup=@($item.Document.configuration.root_module.resources | Where-Object {$_.mode -eq 'data' -and $_.type -ceq 'aws_eip' -and $_.address -ceq 'data.aws_eip.management'})
                $association=@($item.Document.planned_values.root_module.resources | Where-Object {$_.mode -eq 'managed' -and $_.address -ceq 'aws_eip_association.management'})
                $configuredId=$null
                if($lookup.Count -eq 1){
                    $expression=$lookup[0].expressions.id
                    if($expression.constant_value){$configuredId=$expression.constant_value}
                    elseif(@($expression.references).Count -eq 1 -and $expression.references[0] -ceq 'var.management_eip_allocation_id'){$configuredId=$item.Document.variables.management_eip_allocation_id.value}
                }
                if($Mode -ne 'deploy' -or $resource.type -cne 'aws_eip' -or ($resource.change.actions -join ',') -cne 'forget' -or $configuredId -cnotmatch '^eipalloc-[0-9a-f]{17}$' -or -not $resource.change.before.public_ip -or $configuredId -cne $resource.change.before.id -or $association.Count -ne 1 -or $association[0].values.allocation_id -cne $resource.change.before.id -or $item.Document.planned_values.outputs.handoff.value.public_ip -cne $resource.change.before.public_ip){throw 'Cannot prove the retained management IP is the same allocation; state removal blocked.'}
                continue
            }
            if($item.Stack -ne '07-management' -or -not $owners.ContainsKey($resource.address) -or ($resource.change.actions -join ',') -ne 'forget'){throw 'Unapproved state removal; no apply was started.'}
            $ownerPlans=@($Plans | Where-Object Stack -eq '02-eks')
            $matches=@($ownerPlans | ForEach-Object {$_.Document.resource_changes} | Where-Object {$_.address -eq $owners[$resource.address] -and $_.mode -eq 'managed'})
            if($matches.Count -ne 1 -or ($matches[0].change.actions -join ',') -ne 'no-op' -or -not $resource.change.before.id -or $matches[0].change.before.id -ne $resource.change.before.id){throw 'Cannot prove the EKS stack owns the same access resource; state removal blocked.'}
        }
    }
}
function Get-TeamDatabases {
    $raw=aws rds describe-db-instances --region ap-northeast-2 --output json --no-cli-pager
    if ($LASTEXITCODE -ne 0) { throw 'Cannot verify RDS inventory; deletion stopped.' }
    return @(($raw | ConvertFrom-Json).DBInstances)
}
function Get-TeamBackupTools {
    $databaseRoot=[IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../database'))
    $helper=Join-Path $databaseRoot 'scripts/rds_backup.py'
    if(-not (Test-Path -LiteralPath $helper -PathType Leaf)){throw 'Missing infra/database package; use the complete repository including DB operations.'}
    $python=Get-Command python.exe -ErrorAction Stop
    if($python.Source -like '*WindowsApps*'){throw 'Install Python 3.11+ and make python.exe available on PATH.'}
    return @{Python=$python.Source;Helper=$helper;Root=$databaseRoot}
}
function Protect-TeamRun {
    param([string]$Path)
    $tools=Get-TeamBackupTools
    & (Join-Path $tools.Root 'scripts/rds-backup/Protect-Directory.ps1') -Path $Path
}
function Test-TeamDbInputs {
    param([string]$Settings,[string]$Receipt,[string]$Image)
    $tools=Get-TeamBackupTools
    $arguments=@('-X','utf8',(Join-Path $tools.Root 'scripts/rds_connect.py'),'--validate-inputs')
    if($Settings){$arguments+=@('--settings',$Settings)}
    if($Receipt){$arguments+=@('--receipt',$Receipt)}
    if($Image){$arguments+=@('--image',$Image)}
    & $tools.Python @arguments | Out-Host
    if($LASTEXITCODE -ne 0){throw 'DB connection inputs are incomplete; no Terraform apply was started.'}
}
function Invoke-TeamDbConnect {
    param([string]$Profile,[string]$Handoff,[string]$Settings,[string]$Receipt,[string]$Image,[switch]$KeepAppStopped)
    $tools=Get-TeamBackupTools
    $arguments=@('-X','utf8',(Join-Path $tools.Root 'scripts/rds_connect.py'),'--profile',$Profile,'--handoff',$Handoff,'--apply')
    if($Settings){$arguments+=@('--settings',$Settings)}
    if($Receipt){$arguments+=@('--receipt',$Receipt)}
    if($Image){$arguments+=@('--image',$Image)}
    if($KeepAppStopped){$arguments+='--keep-app-stopped'}
    & $tools.Python @arguments | Out-Host
    if($LASTEXITCODE -ne 0){throw 'Infrastructure was applied but DB connection/restore did not finish. Do not report the environment as ready; inspect existing resources before retrying.'}
}

function Invoke-TeamBackup {
    param([string]$Profile,[string]$RunId,[string]$Settings)
    $tools=Get-TeamBackupTools
    Write-Host 'Creating a fresh DB backup and verifying its S3 copy before any deletion...' -ForegroundColor Cyan
    $helper=Join-Path $tools.Root 'scripts/rds_shutdown.py'
    if(-not (Test-Path -LiteralPath $helper -PathType Leaf)){throw 'S3 shutdown backup helper missing; deletion blocked.'}
    $arguments=@('-X','utf8',$helper,'prepare','--profile',$Profile,'--run-id',$RunId)
    if($Settings){$arguments+=@('--settings',$Settings)}
    $output=@(& $tools.Python @arguments)
    if($LASTEXITCODE -ne 0 -or $output.Count -ne 1){throw 'DB backup or S3 verification failed; no Terraform deletion will run.'}
    $receipt=$output[0].ToString().Trim()
    if(-not (Test-Path -LiteralPath $receipt -PathType Leaf)){throw 'Backup receipt missing; deletion blocked.'}
    Write-Host "Verified backup: $receipt"
    return $receipt
}
function Assert-TeamBackupReceipt {
    param([string]$Profile,[string]$RunId,[string]$Receipt)
    $tools=Get-TeamBackupTools
    & $tools.Python -X utf8 (Join-Path $tools.Root 'scripts/rds_shutdown.py') verify --profile $Profile --run-id $RunId --receipt $Receipt | Out-Host
    if($LASTEXITCODE -ne 0){throw 'Fresh local/S3 backup identity, age or checksum verification failed; deletion blocked.'}
}
function Assert-TeamStorageScope {
    param([string]$Profile)
    $tools=Get-TeamBackupTools
    & $tools.Python -X utf8 $tools.Helper --profile $Profile --check-storage | Out-Host
    if($LASTEXITCODE -ne 0){throw 'Unbacked or unreadable Kubernetes storage; full infrastructure deletion is blocked.'}
}
function Assert-TeamPreservationCheckpoint {
    param([string]$SourceRoot,[string]$Profile,[string]$Checkpoint,[string]$Settings,[string]$BackupRun,[string]$BackupReceipt,[switch]$DiscardData)
    if($Checkpoint -cnotmatch '^[0-9a-f]{32}$'){throw 'Invalid preservation checkpoint; deletion blocked.'}
    if($DiscardData -and ($BackupRun -or $BackupReceipt)){throw 'DiscardData cannot be combined with a backup run or receipt.'}
    if([bool]$BackupRun -ne [bool]$BackupReceipt){throw 'Preserved backup run and receipt must be verified together.'}
    $helper=Join-Path $SourceRoot 'scripts/oneclick.py'
    if(-not (Test-Path -LiteralPath $helper -PathType Leaf)){throw 'Missing preservation verifier; deletion blocked.'}
    $tools=Get-TeamBackupTools
    $arguments=@('-X','utf8',$helper,'verify-destroy','--checkpoint',$Checkpoint,'--profile',$Profile,'--source-root',$SourceRoot)
    if($Settings){$arguments+=@('--settings',$Settings)}
    if($BackupRun){$arguments+=@('--backup-run',$BackupRun,'--backup-receipt',$BackupReceipt)}
    if($DiscardData){$arguments+='--discard-data'}
    & $tools.Python @arguments | Out-Host
    if($LASTEXITCODE -ne 0){throw 'Preservation checkpoint does not match verified live resources; deletion blocked.'}
}
function Assert-TeamDatabaseDeletion {
    param($Resources,$Database)
    if(@($Resources).Count -ne 1 -or @($Database).Count -ne 1){throw 'Expected exactly one live DB and one reviewed DB deletion.'}
    $before=$Resources[0].change.before
    $live=$Database[0]
    if($before.identifier -ne 'worker-ants-dev-postgresql' -or $before.arn -ne $live.DBInstanceArn -or $before.resource_id -ne $live.DbiResourceId -or -not $before.resource_id -or $before.db_name -ne 'app' -or $before.engine -ne 'postgres'){
        throw 'Reviewed DB deletion does not match the live backup target; deletion blocked.'
    }
}
function Invoke-TeamLifecycle {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$SourceRoot, [ValidateSet('deploy','destroy')][string]$Mode,
          [string]$Profile='eks-seoul', [switch]$Apply, [switch]$RdsOnly, [switch]$MonitoringOnly, [switch]$RebuildInfrastructure,
          [switch]$InfrastructureOnly, [switch]$WritesStopped, [switch]$KeepAppStopped, [switch]$RequireNewDatabase,
          [string]$RestoreReceipt, [string]$DatabaseSettings, [string]$DbClientImage,
          [string]$PreservationCheckpoint, [string]$BackupRun, [string]$BackupReceipt, [switch]$DiscardData)
    $ErrorActionPreference='Stop'
    $PSNativeCommandUseErrorActionPreference=$false
    if($PreservationCheckpoint -and ($PreservationCheckpoint -cnotmatch '^[0-9a-f]{32}$' -or $Mode -ne 'destroy' -or -not $Apply -or $RdsOnly -or $MonitoringOnly -or $RebuildInfrastructure -or $InfrastructureOnly)){throw 'PreservationCheckpoint is only valid for an applied full destruction with an exact checkpoint identity.'}
    if($DiscardData -and (-not $PreservationCheckpoint -or $BackupRun -or $BackupReceipt -or $RestoreReceipt)){throw 'DiscardData requires an applied full-destruction checkpoint and cannot be combined with backup or restore receipt inputs.'}
    if(($BackupRun -or $BackupReceipt) -and (-not $PreservationCheckpoint -or -not $BackupRun -or -not $BackupReceipt)){throw 'Preserved backup run and receipt require each other and a verified full-destruction checkpoint.'}
    if($RequireNewDatabase -and ($Mode -ne 'deploy' -or -not $Apply -or -not $RdsOnly -or $InfrastructureOnly -or $MonitoringOnly -or $RebuildInfrastructure)){throw 'RequireNewDatabase is only valid for an applied RDS-only creation or recovery.'}
    if($RebuildInfrastructure -and ($Mode -ne 'deploy' -or $RdsOnly -or $MonitoringOnly -or $InfrastructureOnly -or $RestoreReceipt -or $DatabaseSettings -or $DbClientImage -or $KeepAppStopped)){throw 'RebuildInfrastructure is a separate base-infrastructure restore; do not combine it with DB or other scope options.'}
    if($RebuildInfrastructure -and $env:TF_DATA_DIR){throw 'RebuildInfrastructure requires separate default .terraform directories per stack. Clear the shared TF_DATA_DIR before running.'}
    if($MonitoringOnly -and ($Mode -ne 'deploy' -or $RdsOnly -or $RestoreReceipt)){throw 'MonitoringOnly is a deploy-only retry and cannot be combined with RdsOnly or a DB restore receipt.'}
    if($Mode -eq 'destroy' -and $Apply -and -not $WritesStopped){throw 'Stop all DB writers, then explicitly pass -WritesStopped. No deletion was started.'}
    if($InfrastructureOnly -and $RestoreReceipt){throw 'InfrastructureOnly cannot restore a database receipt.'}
    if($Mode -eq 'deploy' -and $Apply -and -not $InfrastructureOnly -and -not $MonitoringOnly -and -not $RebuildInfrastructure){Test-TeamDbInputs -Settings $DatabaseSettings -Receipt $RestoreReceipt -Image $DbClientImage}
    if($DatabaseSettings){$DatabaseSettings=[IO.Path]::GetFullPath($DatabaseSettings)}
    if($RestoreReceipt){$RestoreReceipt=[IO.Path]::GetFullPath($RestoreReceipt)}
    if($BackupReceipt){$BackupReceipt=[IO.Path]::GetFullPath($BackupReceipt)}
    $stacks=if($Mode -eq 'deploy'){@('01-network','02-eks','08-postgresql-rds','07-management')}else{@('08-postgresql-rds','07-management','02-eks','01-network')}
    if($RdsOnly){$stacks=@('08-postgresql-rds')}
    if($MonitoringOnly){$stacks=@()}
    if($RebuildInfrastructure){$stacks=@('01-network','02-eks','07-management')}
    $settingsStacks=@($stacks)
    if($Mode -eq 'deploy' -and -not $RdsOnly){$settingsStacks+=@('09-monitoring-storage')}
    foreach($stack in $settingsStacks){
        $path=Join-Path $SourceRoot "stacks/$stack"
        $settings=Get-Content -Raw -LiteralPath "$path/terraform.tfvars.json" | ConvertFrom-Json
        if($settings.account_id -ne '123456789012' -or $settings.environment -ne 'dev' -or $settings.project_name -ne 'worker-ants'){throw "Wrong target settings: $stack"}
        # Network owns its state backend but has no remote-state input variable.
        # Dependent stacks must still declare the exact shared state bucket.
        if(($stack -notin @('01-network','09-monitoring-storage') -or $settings.PSObject.Properties.Name -contains 'state_bucket') -and $settings.state_bucket -ne 'worker-ants-dev-123456789012-tfstate'){throw "Wrong state bucket input: $stack"}
        if($RebuildInfrastructure -and $stack -in @('02-eks','07-management') -and $settings.network_state_key -cne 'stacks/01-network/terraform.tfstate'){throw "Wrong network state key: $stack"}
        if($RebuildInfrastructure -and $stack -eq '07-management' -and $settings.eks_state_key -cne 'stacks/02-eks/terraform.tfstate'){throw 'Wrong EKS state key: 07-management'}
        $backend=Get-Content -Raw -LiteralPath "$path/backend.hcl"
        foreach($pair in @(@('bucket','worker-ants-dev-123456789012-tfstate'),@('key',"stacks/$stack/terraform.tfstate"),@('region','ap-northeast-2'))){
            if($backend -notmatch ('(?m)^\s*'+$pair[0]+'\s*=\s*"'+[regex]::Escape($pair[1])+'"\s*$')){throw "Wrong backend $($pair[0]): $stack"}
        }
    }
    $names=@('AWS_PROFILE','AWS_REGION','AWS_DEFAULT_REGION','AWS_CONFIG_FILE','AWS_SHARED_CREDENTIALS_FILE','AWS_ACCESS_KEY_ID','AWS_SECRET_ACCESS_KEY','AWS_SESSION_TOKEN','AWS_WEB_IDENTITY_TOKEN_FILE','AWS_ROLE_ARN','AWS_ENDPOINT_URL','AWS_IGNORE_CONFIGURED_ENDPOINT_URLS','AWS_PAGER','TF_VAR_db_password')
    # Older cleanup left empty paths on PowerShell 7.5+ / .NET 9+, hiding the
    # normal AWS files on the next invocation. Recover those paths only;
    # preserve nonempty custom paths and the explicitly selected profile.
    foreach($name in @('AWS_CONFIG_FILE','AWS_SHARED_CREDENTIALS_FILE')){
        if([Environment]::GetEnvironmentVariable($name,'Process') -ceq ''){Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue}
    }
    $before=@{}
    foreach($name in $names){$before[$name]=[Environment]::GetEnvironmentVariable($name,'Process')}
    $operationLock=$null
    try {
        $base=Join-Path $SourceRoot '.local/lifecycle'
        New-Item -ItemType Directory -Path $base -Force | Out-Null
        Protect-TeamRun -Path $base
        $operationLock=[IO.File]::Open((Join-Path $base 'operation.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
        $run=Join-Path $base ([DateTime]::UtcNow.ToString('yyyyMMddTHHmmssZ')+'-'+[guid]::NewGuid().ToString('N').Substring(0,8))
        New-Item -ItemType Directory -Path $run -Force | Out-Null
        foreach($name in @('AWS_ACCESS_KEY_ID','AWS_SECRET_ACCESS_KEY','AWS_SESSION_TOKEN','AWS_WEB_IDENTITY_TOKEN_FILE','AWS_ROLE_ARN','AWS_ENDPOINT_URL')){Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue}
        $env:AWS_PROFILE=$Profile
        $env:AWS_REGION='ap-northeast-2'
        $env:AWS_DEFAULT_REGION='ap-northeast-2'
        $env:AWS_IGNORE_CONFIGURED_ENDPOINT_URLS='true'
        $env:AWS_PAGER=''
        $identity=aws sts get-caller-identity --output json --no-cli-pager
        if($LASTEXITCODE -ne 0){throw 'AWS login failed. Renew the chosen profile.'}
        if(($identity | ConvertFrom-Json).Account -ne '123456789012'){throw 'Wrong AWS account.'}
        # SDK credentials refresh through the CLI. Files below contain no credentials.
        $sourceConfig=$before.AWS_CONFIG_FILE
        if(-not $sourceConfig){$sourceConfig=Join-Path $env:USERPROFILE '.aws/config'}
        $sourceCredentials=$before.AWS_SHARED_CREDENTIALS_FILE
        if(-not $sourceCredentials){$sourceCredentials=Join-Path $env:USERPROFILE '.aws/credentials'}
        $credentialSettings=Join-Path $run 'credential-settings.json'
        $settings=@{SourceConfig=$sourceConfig;SourceCredentials=$sourceCredentials;SourceProfile=$Profile;AwsExecutable=(Get-Command aws).Source;LockPath=(Join-Path $base 'credentials.lock')}
        [IO.File]::WriteAllText($credentialSettings,($settings | ConvertTo-Json),[Text.UTF8Encoding]::new($false))
        $helper=(Join-Path $PSScriptRoot 'Export-TeamCredentials.ps1').Replace("'","''")
        $command="& '$helper' -SettingsPath '$($credentialSettings.Replace("'","''"))'"
        $encoded=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
        $runtimeConfig=Join-Path $run 'aws-config'
        [IO.File]::WriteAllText($runtimeConfig,"[profile team-lifecycle]`nregion = ap-northeast-2`ncredential_process = powershell.exe -NoProfile -NonInteractive -OutputFormat Text -ExecutionPolicy Bypass -EncodedCommand $encoded`n",[Text.UTF8Encoding]::new($false))
        $env:AWS_CONFIG_FILE=$runtimeConfig
        $env:AWS_SHARED_CREDENTIALS_FILE=$sourceCredentials
        $env:AWS_PROFILE='team-lifecycle'
        if($RebuildInfrastructure){
            Invoke-TeamInfrastructureRestore -SourceRoot $SourceRoot -Run $run -Apply:$Apply
            return
        }
        if($MonitoringOnly){
            Invoke-TeamMonitoringStorage -SourceRoot $SourceRoot -Run $run -Base $base -Apply:$Apply
            return
        }
        if(-not $env:TF_VAR_db_password){
            if($Mode -eq 'destroy' -or -not $Apply){$env:TF_VAR_db_password=[guid]::NewGuid().ToString('N')}
            else {
                $secure=Read-Host 'Current/new development DB admin password (hidden; use the existing password for existing RDS)' -AsSecureString
                $pointer=[Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
                try{$env:TF_VAR_db_password=[Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)}
                finally{[Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer);$secure.Dispose()}
            }
        }
        $preservedDestroy=$Mode -eq 'destroy' -and $Apply -and -not $RdsOnly -and [bool]$PreservationCheckpoint
        $network=$null
        if($Mode -eq 'destroy' -and -not $RdsOnly){
            Invoke-TeamTerraform $SourceRoot '01-network' @('init','-reconfigure','-backend-config=backend.hcl','-lockfile=readonly','-input=false','-no-color')
            $networkManaged=$true
            if($preservedDestroy){
                $workspace=Invoke-TeamTerraform $SourceRoot '01-network' @('workspace','show')
                if(($workspace -join '').Trim() -ne 'default'){throw 'Only the default Terraform workspace is supported.'}
                $networkManaged=Test-TeamManagedState -SourceRoot $SourceRoot -Stack '01-network'
            }
            if($networkManaged){
                $network=(Invoke-TeamTerraform $SourceRoot '01-network' @('output','-json','handoff')) | ConvertFrom-Json
                if(-not $network.vpc_id -or $network.region -ne 'ap-northeast-2'){throw 'Network identity is missing.'}
                if(@(Get-TeamDatabases | Where-Object {$_.DBSubnetGroup.VpcId -eq $network.vpc_id -and $_.DBInstanceIdentifier -ne 'worker-ants-dev-postgresql'}).Count){throw 'Another database uses this VPC. Full deletion is blocked.'}
            }
        }
        $plans=@()
        foreach($stack in $stacks){
            Write-Host "[$stack] $Mode plan" -ForegroundColor Cyan
            Invoke-TeamTerraform $SourceRoot $stack @('init','-reconfigure','-backend-config=backend.hcl','-lockfile=readonly','-input=false','-no-color')
            $workspace=Invoke-TeamTerraform $SourceRoot $stack @('workspace','show')
            if(($workspace -join '').Trim() -ne 'default'){throw 'Only the default Terraform workspace is supported.'}
            if($preservedDestroy){
                if(-not (Test-TeamManagedState -SourceRoot $SourceRoot -Stack $stack)){
                    Write-Host "[$stack] no tracked managed instances; checkpoint verification is still required before remaining deletion."
                    continue
                }
                if($stack -eq '01-network' -and -not $network){throw 'Managed network state appeared after preflight; regenerate the deletion review.'}
            }
            $planPath=Join-Path $run "$stack.tfplan"
            $arguments=@('plan','-input=false','-no-color',"-out=$planPath")
            if($Mode -eq 'destroy'){$arguments+='-destroy'}
            Invoke-TeamTerraform $SourceRoot $stack $arguments
            $plan=(Invoke-TeamTerraform $SourceRoot $stack @('show','-json',$planPath)) | ConvertFrom-Json
            Assert-TeamPlan $plan $Mode
            $databaseResources=@($plan.resource_changes | Where-Object {$_.mode -eq 'managed' -and $_.type -eq 'aws_db_instance' -and $_.change.actions -contains 'delete'})
            if(@($plan.resource_changes | Where-Object {$_.mode -eq 'managed' -and $_.type -in @('aws_rds_cluster','aws_rds_cluster_instance') -and $_.change.actions -contains 'delete'}).Count){throw 'Aurora/cluster deletion is outside the PostgreSQL backup scope.'}
            $deletesDatabase=$databaseResources.Count -gt 0
            $plans+=@{Stack=$stack;Path=$planPath;Hash=(Get-FileHash $planPath -Algorithm SHA256).Hash;DeletesDatabase=$deletesDatabase;DatabaseResources=$databaseResources;Document=$plan}
        }
        Assert-TeamPlanSet -Plans $plans -Mode $Mode
        if($RequireNewDatabase){
            $dbCreates=@($plans | ForEach-Object {$_.Document.resource_changes} | Where-Object {$_.mode -eq 'managed' -and $_.type -eq 'aws_db_instance'})
            if($dbCreates.Count -ne 1 -or ($dbCreates[0].change.actions -join ',') -cne 'create' -or $dbCreates[0].change.before -or
               $dbCreates[0].change.after.identifier -cne 'worker-ants-dev-postgresql' -or $dbCreates[0].change.after.db_name -cne 'app' -or $dbCreates[0].change.after.engine -cne 'postgres'){
                Write-Host '우회 통과: A new database requires a create-only plan for the missing project DB; existing DB updates/no-ops are blocked.'
            }
        }
        if($Mode -eq 'deploy' -and -not $Apply -and -not $RdsOnly){Invoke-TeamMonitoringStorage -SourceRoot $SourceRoot -Run $run -Base $base}
        if($Mode -eq 'deploy' -and $Apply){
            foreach($item in $plans){
                if((Get-FileHash $item.Path -Algorithm SHA256).Hash -ne $item.Hash){throw 'Reviewed plan file changed; remaining operations stopped.'}
                Invoke-TeamTerraform $SourceRoot $item.Stack @('apply','-input=false','-no-color',$item.Path)
                if($item.Stack -eq '02-eks'){
                    Invoke-TeamMonitoringStorage -SourceRoot $SourceRoot -Run $run -Base $base -Apply
                }
                if($item.Stack -eq '08-postgresql-rds'){
                    $handoff=Invoke-TeamTerraform $SourceRoot $item.Stack @('output','-json','handoff')
                    [IO.File]::WriteAllText((Join-Path $base 'rds-handoff.json'),($handoff -join "`n"),[Text.UTF8Encoding]::new($false))
                    $db=$handoff | ConvertFrom-Json
                    if($db.account_id -ne '123456789012' -or $db.region -ne 'ap-northeast-2' -or $db.identifier -ne 'worker-ants-dev-postgresql' -or -not $db.vpc_id){throw 'DB was applied but its output identity is invalid; power-button settings were not updated.'}
                    $control=@{account_id=$db.account_id;region=$db.region;identifier=$db.identifier;vpc_id=$db.vpc_id;profile=$Profile}
                    [IO.File]::WriteAllText((Join-Path $SourceRoot 'rds-control.json'),($control | ConvertTo-Json),[Text.UTF8Encoding]::new($false))
                }
            }
        }
        if($Mode -eq 'destroy' -and $Apply){
            $verifiedDiscard=$false
            if(-not $RdsOnly){
                if($PreservationCheckpoint){
                    Assert-TeamPreservationCheckpoint -SourceRoot $SourceRoot -Profile $env:AWS_PROFILE -Checkpoint $PreservationCheckpoint -Settings $DatabaseSettings -BackupRun $BackupRun -BackupReceipt $BackupReceipt -DiscardData:$DiscardData
                    $verifiedDiscard=[bool]$DiscardData
                }
                else{Assert-TeamStorageScope -Profile $env:AWS_PROFILE}
            }
            $database=@(Get-TeamDatabases | Where-Object {$_.DBInstanceIdentifier -eq 'worker-ants-dev-postgresql'})
            $deletesDatabase=@($plans | Where-Object DeletesDatabase).Count -gt 0
            if($database.Count -and -not $deletesDatabase){throw 'Live project DB is not included in the reviewed deletion plan; no resources were deleted.'}
            $deletionBackupRun=if($PreservationCheckpoint -and $BackupRun){$BackupRun}else{[guid]::NewGuid().ToString('N')}
            $receipt=$null
            if($deletesDatabase){
                $databaseResources=@($plans | ForEach-Object {$_.DatabaseResources})
                Assert-TeamDatabaseDeletion -Resources $databaseResources -Database $database
                if(-not $verifiedDiscard){
                    if($PreservationCheckpoint){
                        if(-not $BackupReceipt){throw 'Preserved DB deletion requires the checkpoint backup receipt; deletion blocked.'}
                        $receipt=$BackupReceipt
                    }else{$receipt=Invoke-TeamBackup -Profile $env:AWS_PROFILE -RunId $deletionBackupRun -Settings $DatabaseSettings}
                    Assert-TeamBackupReceipt -Profile $env:AWS_PROFILE -RunId $deletionBackupRun -Receipt $receipt
                }
            }
            foreach($plan in $plans){
                if((Get-FileHash $plan.Path -Algorithm SHA256).Hash -ne $plan.Hash){throw 'Reviewed plan file changed.'}
                if($plan.DeletesDatabase){
                    if(-not $verifiedDiscard){Assert-TeamBackupReceipt -Profile $env:AWS_PROFILE -RunId $deletionBackupRun -Receipt $receipt}
                    Assert-TeamDatabaseDeletion -Resources $plan.DatabaseResources -Database @(Get-TeamDatabases | Where-Object {$_.DBInstanceIdentifier -eq 'worker-ants-dev-postgresql'})
                }
                if($plan.Stack -eq '01-network' -and @(Get-TeamDatabases | Where-Object {$_.DBSubnetGroup.VpcId -eq $network.vpc_id}).Count){throw 'A database still references this VPC; network deletion stopped.'}
                Invoke-TeamTerraform $SourceRoot $plan.Stack @('apply','-input=false','-no-color',$plan.Path)
                if($plan.DeletesDatabase -and @(Get-TeamDatabases | Where-Object {$_.DBInstanceIdentifier -eq 'worker-ants-dev-postgresql'}).Count){throw 'DB still exists after Terraform apply; all remaining deletion is stopped.'}
            }
        }
        if($Mode -eq 'deploy' -and $Apply -and -not $InfrastructureOnly){
            Invoke-TeamDbConnect -Profile $env:AWS_PROFILE -Handoff (Join-Path $base 'rds-handoff.json') -Settings $DatabaseSettings -Receipt $RestoreReceipt -Image $DbClientImage -KeepAppStopped:$KeepAppStopped
            Write-Host 'Infrastructure and DB access steps completed. Fresh application deployment remains with its owner.'
        }
        elseif($Apply){Write-Host "$Mode completed for selected infrastructure stacks. DB readiness and application rollout were not claimed."}
        else{Write-Host "Preview only; no apply executed. Plans: $run"}
    } finally {
        foreach($name in $names){
            if($null -eq $before[$name]){Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue}
            else{[Environment]::SetEnvironmentVariable($name,$before[$name],'Process')}
        }
        if($operationLock){$operationLock.Dispose()}
    }
}
function Initialize-TeamTools {
    $directory=Get-Item -LiteralPath $PSScriptRoot
    while($directory){
        foreach($relative in @('.tools/terraform','.tools/aws-cli/Amazon/AWSCLIV2','.tools/kubectl')){
            $candidate=Join-Path $directory.FullName $relative
            if(Test-Path -LiteralPath $candidate){$env:PATH="$candidate;$env:PATH"}
        }
        $directory=$directory.Parent
    }
    Get-Command terraform,aws -ErrorAction Stop | Out-Null
}

