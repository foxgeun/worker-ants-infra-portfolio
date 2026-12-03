# RDS and its DB-only Terraform resources. PVC/EBS lifecycle belongs to destroy-all.ps1.
function Get-DbDestroyResources($State) {
    $null = @(Get-DestroyResources $State)
    foreach ($resource in $State.resources) {
        if ($resource.mode -eq 'data') { continue }
        if ($resource.mode -ne 'managed' -or $resource.module -or @($resource.instances).Count -ne 1) { throw 'Unrecognized DB resource container; review state manually.' }
        $instance = $resource.instances[0]
        if ($instance.deposed -or $null -ne $instance.index_key) { throw 'Unrecognized DB resource instance; deposed/indexed instances require review.' }
        [pscustomobject]@{Type=$resource.type;Name=$resource.name;Provider=$resource.provider;Attributes=$instance.attributes}
    }
}

function Assert-DbDestroyState($State) {
    $resources = @(Get-DbDestroyResources $State)
    $seen = @{}
    $vpc = $null
    foreach ($resource in $resources) {
        $a = $resource.Attributes
        $identity = "$($resource.Type).$($resource.Name)"
        $valid = -not $seen.ContainsKey($identity) -and [bool]$a.id
        $seen[$identity] = $true
        $provider = if ($resource.Type -eq 'terraform_data') { 'provider["terraform.io/builtin/terraform"]' } else { 'provider["registry.terraform.io/hashicorp/aws"]' }
        $valid = $valid -and $resource.Provider -ceq $provider
        if ($resource.Type -ne 'terraform_data') {
            $tags = if ($a.tags_all) { $a.tags_all } else { $a.tags }
            $valid = $valid -and $tags.Project -ceq 'worker-ants' -and $tags.Environment -ceq 'dev'
            if ($a.arn -and $a.arn -notmatch '^arn:aws:[^:]+:ap-northeast-2:123456789012:') { $valid = $false }
        }
        switch ($identity) {
            'aws_db_instance.this' {
                $valid = $valid -and $a.identifier -ceq 'worker-ants-dev-postgresql' -and $a.engine -ceq 'postgres' -and $a.arn -ceq 'arn:aws:rds:ap-northeast-2:123456789012:db:worker-ants-dev-postgresql'
                $valid = $valid -and $a.skip_final_snapshot -eq $true -and $a.delete_automated_backups -eq $true -and $a.deletion_protection -eq $false
            }
            'aws_security_group.this' {
                $valid = $valid -and $a.name -ceq 'worker-ants-dev-postgresql' -and $a.owner_id -ceq '123456789012' -and $a.id -like 'sg-*' -and $a.vpc_id -like 'vpc-*'
            }
            'aws_vpc_security_group_ingress_rule.application' {
                $sg = @($resources | Where-Object Type -eq 'aws_security_group')
                $valid = $valid -and $sg.Count -eq 1 -and $a.security_group_id -ceq $sg[0].Attributes.id -and $a.id -like 'sgr-*' -and $a.referenced_security_group_id -like 'sg-*' -and $a.ip_protocol -ceq 'tcp' -and $a.from_port -eq 5432 -and $a.to_port -eq 5432
            }
            'aws_db_subnet_group.this' { $valid = $valid -and $a.id -ceq 'worker-ants-dev-postgresql' -and $a.name -ceq $a.id -and $a.vpc_id -like 'vpc-*' }
            'aws_db_parameter_group.this' { $valid = $valid -and $a.id -ceq 'worker-ants-dev-postgresql17' -and $a.name -ceq $a.id -and $a.family -ceq 'postgres17' }
            'aws_cloudwatch_log_group.postgresql' { $valid = $valid -and $a.id -ceq '/aws/rds/instance/worker-ants-dev-postgresql/postgresql' -and $a.name -ceq $a.id }
            'terraform_data.network_contract' {
                $inputValue = if ($a.input.PSObject.Properties['value']) { $a.input.value } else { $a.input }
                $valid = $valid -and $inputValue.name -ceq 'worker-ants-dev' -and $inputValue.region -ceq 'ap-northeast-2' -and $inputValue.vpc_id -like 'vpc-*'
                if ($vpc -and $vpc -cne $inputValue.vpc_id) { $valid = $false }
                $vpc = $inputValue.vpc_id
            }
            default { $valid = $false }
        }
        if ($a.vpc_id) {
            if ($vpc -and $vpc -cne $a.vpc_id) { $valid = $false }
            $vpc = $a.vpc_id
        }
        if (-not $valid) { throw "Unrecognized DB resource, owner, deletion policy or VPC: $identity. No further deletion." }
    }
}

function Get-DbDestroyInventory($State) {
    $resources = @(Get-DbDestroyResources $State)
    $databases = @(Get-DestroyList (Invoke-DestroyAws @('rds','describe-db-instances')) 'DBInstances')
    $target = @($databases | Where-Object DBInstanceIdentifier -eq 'worker-ants-dev-postgresql')
    $dbState = @($resources | Where-Object Type -eq 'aws_db_instance')
    if ($target.Count -gt 1) { throw 'Ambiguous DB inventory.' }
    if ($target.Count) {
        $db = $target[0]
        if ($dbState.Count -ne 1) { throw 'Live DB is not represented in the reviewed DB state. Import/reconcile it separately first.' }
        $a = $dbState[0].Attributes
        $incarnation = if ($a.resource_id) { $a.resource_id } elseif ($a.id -like 'db-*') { $a.id } else { $null }
        if (-not $incarnation -or $db.DbiResourceId -cne $incarnation -or $db.DBInstanceArn -cne $a.arn) { throw 'DB incarnation differs from the reviewed DB state; stop for reconciliation.' }
        if ($null -eq $db.DeletionProtection -or $db.DeletionProtection) { throw 'Live DB deletion protection must already be disabled; it is not changed automatically.' }
    }
    foreach ($db in $databases) {
        if (-not $db.DBInstanceIdentifier) { throw 'Incomplete DB identity in inventory.' }
        if ($db.DBInstanceIdentifier -eq 'worker-ants-dev-postgresql') { continue }
        $shares = $db.DBSubnetGroup.DBSubnetGroupName -eq 'worker-ants-dev-postgresql' -or @($db.DBParameterGroups | Where-Object DBParameterGroupName -eq 'worker-ants-dev-postgresql17').Count -gt 0
        $sgIds = @($resources | Where-Object Type -eq 'aws_security_group' | ForEach-Object { $_.Attributes.id })
        $shares = $shares -or @($db.VpcSecurityGroups | Where-Object { $_.VpcSecurityGroupId -in $sgIds }).Count -gt 0
        if ($shares) { throw "Shared DB dependency used by $($db.DBInstanceIdentifier); no deletion started." }
    }
    $subnets = @(Get-DestroyList (Invoke-DestroyAws @('rds','describe-db-subnet-groups')) 'DBSubnetGroups' | Where-Object DBSubnetGroupName -eq 'worker-ants-dev-postgresql')
    $parameters = @(Get-DestroyList (Invoke-DestroyAws @('rds','describe-db-parameter-groups')) 'DBParameterGroups' | Where-Object DBParameterGroupName -eq 'worker-ants-dev-postgresql17')
    $ownedVpc = @($resources | Where-Object { $_.Type -in @('aws_security_group','aws_db_subnet_group') } | ForEach-Object { $_.Attributes.vpc_id } | Select-Object -Unique)
    $groupArgs = @('ec2','describe-security-groups','--filters','Name=group-name,Values=worker-ants-dev-postgresql')
    if ($ownedVpc.Count -eq 1) { $groupArgs += "Name=vpc-id,Values=$($ownedVpc[0])" }
    $groups = @(Get-DestroyList (Invoke-DestroyAws $groupArgs) 'SecurityGroups' | Where-Object { $ownedVpc.Count -ne 1 -or $_.VpcId -ceq $ownedVpc[0] })
    $logs = @(Get-DestroyList (Invoke-DestroyAws @('logs','describe-log-groups','--log-group-name-prefix','/aws/rds/instance/worker-ants-dev-postgresql/postgresql')) 'logGroups' | Where-Object logGroupName -eq '/aws/rds/instance/worker-ants-dev-postgresql/postgresql')
    foreach ($pair in @(@('aws_db_subnet_group',$subnets),@('aws_db_parameter_group',$parameters),@('aws_security_group',$groups),@('aws_cloudwatch_log_group',$logs))) {
        if (@($pair[1]).Count -and -not @($resources | Where-Object Type -eq $pair[0]).Count) { throw "$($pair[0]) is not represented in the reviewed DB state. Reconcile separately first." }
    }
    $sgState = @($resources | Where-Object Type -eq 'aws_security_group')
    foreach ($group in $groups) {
        if ($sgState.Count -ne 1 -or $group.GroupId -cne $sgState[0].Attributes.id -or $group.VpcId -cne $sgState[0].Attributes.vpc_id -or $group.OwnerId -cne '123456789012') { throw 'Live DB security group identity differs from reviewed state.' }
    }
    return [pscustomobject]@{Count=($target.Count+$subnets.Count+$parameters.Count+$groups.Count+$logs.Count)}
}

function Initialize-DbDestroyConfiguration {
    $configurationDirectory = Join-Path $runDirectory 'db-only'
    New-Item -ItemType Directory -Path $configurationDirectory | Out-Null
    # Destroy only orphaned objects already in this shared state. No create-time data sources or password input.
    $config = @{
        terraform=@{required_version='>= 1.15.0, < 2.0.0';required_providers=@{aws=@{source='hashicorp/aws';version='~> 6.0'}};backend=@{s3=@{}}}
        provider=@{aws=@{region='ap-northeast-2';allowed_account_ids=@('123456789012')}}
        variable=@{account_id=@{type='string';default='123456789012'};project_name=@{type='string';default='worker-ants'};environment=@{type='string';default='dev'}}
    }
    [IO.File]::WriteAllText((Join-Path $configurationDirectory 'main.tf.json'),($config | ConvertTo-Json -Depth 12),[Text.UTF8Encoding]::new($false))
    Copy-Item -LiteralPath (Join-Path $Root 'stacks/08-postgresql-rds/backend.hcl') -Destination $configurationDirectory
    Copy-Item -LiteralPath (Join-Path $Root 'stacks/08-postgresql-rds/.terraform.lock.hcl') -Destination $configurationDirectory
    return $configurationDirectory
}

function Invoke-DbDestroyTerraform([string[]]$Arguments, [switch]$Capture) {
    $result = @(& terraform "-chdir=$configurationDirectory" @Arguments)
    if ($LASTEXITCODE -ne 0) { throw "Terraform $($Arguments[0]) failed for DB-only deletion. Remaining operations stopped; rerun for a fresh plan." }
    if ($Capture) { return ($result -join "`n") }
    $result | ForEach-Object { Write-Host $_ }
}

function Assert-DbDestroyPlan($Plan, $State) {
    if (-not $Plan.format_version -or $Plan.errored -or ($Plan.PSObject.Properties['resource_changes'] -and $Plan.resource_changes -isnot [array])) { throw 'Invalid DB deletion plan.' }
    foreach ($pair in @(@('account_id','123456789012'),@('project_name','worker-ants'),@('environment','dev'))) {
        if ($Plan.variables.($pair[0]).value -cne $pair[1]) { throw "Unexpected $($pair[0]) in DB plan." }
    }
    $known = @(Get-DbDestroyResources $State)
    $refreshed = @()
    $addresses = @{}
    foreach ($change in $Plan.resource_changes) {
        if ($change.mode -eq 'data') { continue }
        $action = $change.change.actions -join ','
        if ($action -notin @('delete','no-op')) { throw "Unexpected plan action: $action." }
        $address = "$($change.type).$($change.name)"
        if ($change.address -cne $address -or $addresses.ContainsKey($address)) { throw "Unexpected DB plan address: $($change.address)." }
        $addresses[$address] = $true
        $match = @($known | Where-Object { $_.Type -ceq $change.type -and $_.Name -ceq $change.name -and $_.Attributes.id -ceq $change.change.before.id })
        if ($match.Count -ne 1) { throw "Unrecognized DB resource in deletion plan: $address." }
        if ($match[0].Attributes.vpc_id -and $match[0].Attributes.vpc_id -cne $change.change.before.vpc_id) { throw "Unrecognized DB resource VPC in refreshed plan: $address." }
        $refreshed += [pscustomobject]@{mode='managed';type=$change.type;name=$change.name;provider=$match[0].Provider;instances=@([pscustomobject]@{attributes=$change.change.before})}
    }
    # Any refreshed-away objects must be explicitly reported as deleted by refresh, not silently omitted.
    foreach ($resource in $known) {
        $address = "$($resource.Type).$($resource.Name)"
        if ($addresses.ContainsKey($address)) { continue }
        $drift = @($Plan.resource_drift | Where-Object { $_.address -ceq $address -and ($_.change.actions -join ',') -eq 'delete' -and $_.change.before.id -ceq $resource.Attributes.id })
        if ($drift.Count -ne 1) { throw "DB plan omitted a reviewed DB resource without refresh evidence: $address." }
    }
    Assert-DbDestroyState ([pscustomobject]@{version=4;resources=$refreshed})
}

function Invoke-DbOnlyDestroy([string]$Root, [string]$Profile, [switch]$Preview) {
    $ErrorActionPreference = 'Stop'
    $PSNativeCommandUseErrorActionPreference = $false
    $bucket = 'worker-ants-dev-123456789012-tfstate'
    $stacks = @('08-postgresql-rds')
    $savedEnvironment = @{}
    $names = @('PATH','AWS_PROFILE','AWS_DEFAULT_PROFILE','AWS_REGION','AWS_DEFAULT_REGION','AWS_PAGER','AWS_IGNORE_CONFIGURED_ENDPOINT_URLS','AWS_CLI_AUTO_PROMPT','AWS_CONFIG_FILE','AWS_SHARED_CREDENTIALS_FILE','TF_DATA_DIR','TF_WORKSPACE','TF_INPUT','AWS_ACCESS_KEY_ID','AWS_SECRET_ACCESS_KEY','AWS_SESSION_TOKEN','AWS_SECURITY_TOKEN','AWS_ROLE_ARN','AWS_WEB_IDENTITY_TOKEN_FILE')
    $names += @(Get-ChildItem Env: | Where-Object { $_.Name -like 'TF_CLI_ARGS*' -or $_.Name -like 'AWS_ENDPOINT_URL*' } | ForEach-Object Name)
    foreach ($name in $names | Select-Object -Unique) { $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name,'Process') }
    $runDirectory = Join-Path ([IO.Path]::GetTempPath()) ('wa-db-destroy-' + [guid]::NewGuid().ToString('N'))
    try {
        foreach ($name in $savedEnvironment.Keys) {
            if ($name -match '^(TF_CLI_ARGS|AWS_ENDPOINT_URL)' -or $name -in @('AWS_DEFAULT_PROFILE','AWS_ACCESS_KEY_ID','AWS_SECRET_ACCESS_KEY','AWS_SESSION_TOKEN','AWS_SECURITY_TOKEN','AWS_ROLE_ARN','AWS_WEB_IDENTITY_TOKEN_FILE')) { Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue }
        }
        foreach ($name in @('AWS_CONFIG_FILE','AWS_SHARED_CREDENTIALS_FILE')) { if (-not [Environment]::GetEnvironmentVariable($name,'Process')) { Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue } }
        $env:AWS_REGION='ap-northeast-2';$env:AWS_DEFAULT_REGION='ap-northeast-2';$env:AWS_PAGER='';$env:AWS_IGNORE_CONFIGURED_ENDPOINT_URLS='true';$env:AWS_CLI_AUTO_PROMPT='off';$env:TF_WORKSPACE='default';$env:TF_INPUT='0'
        $env:TF_DATA_DIR = Join-Path $runDirectory 'terraform-data'
        $ancestor = [IO.DirectoryInfo]::new($Root)
        while ($null -ne $ancestor) {
            foreach ($relative in @('.tools/terraform','.tools/aws-cli/Amazon/AWSCLIV2')) { $candidate=Join-Path $ancestor.FullName $relative;if(Test-Path -LiteralPath $candidate -PathType Container){$env:PATH="$candidate$([IO.Path]::PathSeparator)$env:PATH"} }
            $ancestor=$ancestor.Parent
        }
        foreach ($tool in @('aws','terraform')) { if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { throw "Missing $tool; install the project tools first." } }
        $Profile=Resolve-DestroyProfile -Profile $Profile
        $env:AWS_PROFILE=$Profile
        Write-Host "Selected AWS profile: $Profile. Scope: RDS and DB-only resources; PVC/EBS excluded; account 123456789012, Seoul."
        if ((Invoke-DestroyAws @('sts','get-caller-identity')).Account -cne '123456789012') { throw 'Wrong AWS account; DB deletion stopped.' }
        $text=Get-Content -LiteralPath (Join-Path $Root 'stacks/08-postgresql-rds/backend.hcl') -Raw
        foreach ($pair in @(@('bucket',$bucket),@('key','stacks/08-postgresql-rds/terraform.tfstate'),@('region','ap-northeast-2'))) {
            $hits=[regex]::Matches($text,"(?m)^\s*$($pair[0])\s*=\s*`"([^`"]+)`"\s*$")
            if($hits.Count -ne 1 -or $hits[0].Groups[1].Value -cne $pair[1]){throw "Unexpected backend $($pair[0]) for DB-only deletion."}
        }
        # Accept only the reviewed backend fields, with encryption and state locking mandatory.
        foreach ($field in @('encrypt','use_lockfile')) {
            if ([regex]::Matches($text,"(?m)^\s*$field\s*=\s*true\s*$").Count -ne 1) { throw "Unexpected backend $field; encryption and locking must be enabled." }
        }
        $remaining = [regex]::Replace($text,'(?m)^\s*(bucket|key|region)\s*=\s*"[^"\r\n]+"\s*$','')
        $remaining = [regex]::Replace($remaining,'(?m)^\s*(encrypt|use_lockfile)\s*=\s*true\s*$','')
        $remaining = [regex]::Replace($remaining,'(?m)^\s*#.*$','')
        if ($remaining.Trim()) { throw 'Unexpected backend fields or identity override.' }
        if ($env:OS -ne 'Windows_NT') { throw 'This entry point supports Windows PowerShell 5.1/7.' }
        New-Item -ItemType Directory -Path $runDirectory | Out-Null
        $acl=[Security.AccessControl.DirectorySecurity]::new();$acl.SetAccessRuleProtection($true,$false)
        $sid=[Security.Principal.WindowsIdentity]::GetCurrent().User;$acl.SetOwner($sid)
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid,'FullControl','ContainerInherit,ObjectInherit','None','Allow'))
        Set-Acl -LiteralPath $runDirectory -AclObject $acl
        Initialize-DestroyCredentials
        $state=(Get-DestroyStates)['08-postgresql-rds']
        Assert-DbDestroyState $state
        $null=Get-DbDestroyInventory $state
        $hasDbState=@(Get-DbDestroyResources $state).Count -gt 0
        if (-not $hasDbState) { Write-Host 'DB state is empty; no named DB resources remain. PVC/EBS, S3 backups and ECR images are untouched.';return }
        $current=$state
        if ($hasDbState) {
            $configurationDirectory=Initialize-DbDestroyConfiguration
            Invoke-DbDestroyTerraform @('init','-reconfigure','-input=false','-backend-config=backend.hcl','-lockfile=readonly')
            if ((Invoke-DbDestroyTerraform @('workspace','show') -Capture).Trim() -cne 'default') { throw 'Only the shared default workspace is supported.' }
            $current=ConvertFrom-DestroyJson (Invoke-DbDestroyTerraform @('state','pull') -Capture) 'DB state'
            Assert-DestroyStateUnchanged $state $current '08-postgresql-rds'
            Assert-DbDestroyState $current
            $planPath=Join-Path $runDirectory 'db-delete.tfplan'
            Invoke-DbDestroyTerraform @('plan','-destroy','-input=false','-lock-timeout=60s',"-out=$planPath")
            $plan=ConvertFrom-DestroyJson (Invoke-DbDestroyTerraform @('show','-json',$planPath) -Capture) 'DB plan'
            Assert-DbDestroyPlan $plan $current
            Write-Host 'REVIEWED DB-only Terraform plan. RDS data, automated RDS backups and DB logs will be deleted without a final snapshot.'
        }
        Write-Host 'No backup is created. Preserve current app/auth data separately before deletion. All PVC/EBS, S3 backups, ECR and base infrastructure are excluded.'
        if ($Preview) { Write-Host 'Preview complete. No Terraform apply or resource deletion.';return }
        if ((Read-Host 'Type DELETE DB to delete the reviewed RDS resources (no new backup; PVC/EBS excluded)') -cne 'DELETE DB') { throw 'Cancelled. No DB deletion started.' }
        $latest=(Get-DestroyStates)['08-postgresql-rds']
        Assert-DestroyStateUnchanged $current $latest '08-postgresql-rds'
        Assert-DbDestroyState $latest
        $null=Get-DbDestroyInventory $latest
        if ($hasDbState) {
            Invoke-DbDestroyTerraform @('apply','-input=false','-lock-timeout=60s',$planPath)
            $after=ConvertFrom-DestroyJson (Invoke-DbDestroyTerraform @('state','pull') -Capture) 'DB state after deletion'
            if (@(Get-DbDestroyResources $after).Count) { throw 'DB managed resources remain after apply; deletion is not confirmed complete.' }
        }
        # Use the reviewed ownership records to locate any leftover AWS resources.
        $remaining=Get-DbDestroyInventory $current
        if ($remaining.Count) { throw 'DB resources remain in AWS after apply; inspect the reported DB resource scope.' }
        Write-Host 'DB deletion verified. DB managed state is empty; all PVC/EBS, S3 state/backups, ECR images and base infrastructure are retained.'
    } finally {
        foreach ($name in $savedEnvironment.Keys) { if ($null -eq $savedEnvironment[$name]) { Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue } else { [Environment]::SetEnvironmentVariable($name,$savedEnvironment[$name],'Process') } }
        if (Test-Path -LiteralPath $runDirectory) {
            $resolved=[IO.Path]::GetFullPath($runDirectory);$temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')+'\'
            if (-not $resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -or (Split-Path -Leaf $resolved) -notlike 'wa-db-destroy-*') { throw 'Unsafe DB temporary directory cleanup path.' }
            Remove-Item -LiteralPath $resolved -Recurse -Force
        }
    }
}
