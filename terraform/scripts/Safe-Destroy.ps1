# Base stacks only. DB resources and their separate state are manually owned and never applied here.
function Resolve-DestroyProfile([string]$Profile) {
    $selected = if ($Profile) { $Profile } else { $env:AWS_PROFILE }
    # Enumerate local names even if the caller selected a profile absent on this PC.
    # Keep custom config/credentials paths; never rewrite either file or log in here.
    $profileEnvironment = @{}
    foreach ($name in @('AWS_PROFILE','AWS_DEFAULT_PROFILE')) {
        $profileEnvironment[$name] = [Environment]::GetEnvironmentVariable($name,'Process')
    }
    try {
        foreach ($name in $profileEnvironment.Keys) { Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue }
        $output = @(& aws configure list-profiles --no-cli-pager)
        if ($LASTEXITCODE -ne 0) { throw 'AWS profile discovery failed. Check AWS CLI configuration; no deletion was started.' }
    } finally {
        foreach ($name in $profileEnvironment.Keys) {
            if ($null -eq $profileEnvironment[$name]) { Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue }
            else { [Environment]::SetEnvironmentVariable($name,$profileEnvironment[$name],'Process') }
        }
    }
    $profiles = @($output | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ } | Select-Object -Unique)
    $available = if ($profiles.Count) { $profiles -join ', ' } else { '(none)' }
    $guidance = "Available profiles: $available. Use .\destroy-all.ps1 -Profile <name> -PlanOnly."
    if ($selected) {
        if ($profiles -cnotcontains $selected) { throw "Selected AWS profile '$selected' was not found on this PC. $guidance" }
        return $selected
    }
    if ($profiles -ccontains 'default') { return 'default' }
    if ($profiles.Count -eq 1) { return $profiles[0] }
    if (-not $profiles.Count) { throw 'No AWS CLI profiles were found. Set up the approved team login on this PC first; no deletion was started.' }
    throw "Multiple AWS CLI profiles were found; no profile was selected automatically. $guidance"
}

function ConvertFrom-DestroyJson([string]$Text, [string]$Label) {
    try { $value = ConvertFrom-Json -InputObject $Text -ErrorAction Stop } catch { throw "$Label returned invalid JSON." }
    if ($null -eq $value) { throw "$Label returned no JSON." }
    return $value
}
function Invoke-DestroyAws([string[]]$Arguments) {
    $result = @(& aws @Arguments --profile $env:AWS_PROFILE --region ap-northeast-2 --no-cli-pager --output json)
    if ($LASTEXITCODE -ne 0) { throw "AWS $($Arguments[0]) $($Arguments[1]) failed. Remaining operations stopped. Selected profile: '$env:AWS_PROFILE'. Check read permissions or renew its session using your existing login method; no alternate profile was selected." }
    return ConvertFrom-DestroyJson ($result -join "`n") "AWS $($Arguments[0]) $($Arguments[1])"
}
function Get-DestroyList($Object, [string]$Property) {
    if (-not $Object.PSObject.Properties[$Property] -or $null -eq $Object.$Property -or $Object.$Property -isnot [array]) {
        throw "Inventory is incomplete: expected array '$Property'. Deletion is blocked."
    }
    return $Object.$Property
}
function Get-DestroyResources($State) {
    if ($State.version -ne 4 -or -not $State.PSObject.Properties['resources']) { throw 'Invalid Terraform state; deletion is blocked.' }
    foreach ($resource in $State.resources) {
        if ($resource.mode -ne 'managed') { continue }
        foreach ($instance in $resource.instances) {
            if ($null -eq $instance.attributes) { throw 'Unreadable managed state instance.' }
            [pscustomobject]@{ Type = $resource.type; Attributes = $instance.attributes }
        }
    }
}
function Get-DestroyStates {
    $listing = Invoke-DestroyAws @('s3api','list-objects-v2','--bucket',$bucket,'--prefix','stacks/')
    if ($listing.IsTruncated) { throw 'Incomplete state listing; deletion is blocked.' }
    $keys = @($listing.Contents | ForEach-Object { $_.Key })
    $states = @{}
    foreach ($stack in $stacks) {
        $key = "stacks/$stack/terraform.tfstate"
        if ($keys -notcontains $key) {
            throw "Missing shared state: $key. Do not create empty state for deletion."
        }
        $states[$stack] = Invoke-DestroyAws @('s3','cp',"s3://$bucket/$key",'-')
        $null = @(Get-DestroyResources $states[$stack])
    }
    return $states
}
function Get-DestroyTags($Item) {
    $map = @{}
    foreach ($tag in $Item.Tags) { $map[$tag.Key] = $tag.Value }
    return $map
}
function Assert-DestroyInventory($States, [switch]$CheckKubernetes, $PendingCleanup, $PendingCni, [switch]$Preview) {
    $issues = [Collections.Generic.List[string]]::new()
    $all = @($stacks | ForEach-Object { Get-DestroyResources $States[$_] })
    $vpcs = @($all | Where-Object Type -eq 'aws_vpc')
    if ($vpcs.Count -gt 1) { throw 'Multiple VPCs in state; review manually.' }
    $vpc = if ($vpcs.Count) { $vpcs[0].Attributes.id } else { $null }
    if ($vpcs.Count) {
        $ownerTags = $vpcs[0].Attributes.tags_all
        if (-not $ownerTags) { $ownerTags = $vpcs[0].Attributes.tags }
        if ($ownerTags.Project -ne 'worker-ants' -or $ownerTags.Environment -ne 'dev') { throw 'Unexpected VPC owner in shared state.' }
    }
    if ($all.Count -and -not $vpc) { throw 'Base resources remain without network VPC state. Repair shared state first.' }
    if ($vpc) {
        # Observe only live VPC dependencies. DB resources and DB state are never managed here.
        foreach ($db in @(Get-DestroyList (Invoke-DestroyAws @('rds','describe-db-instances')) 'DBInstances')) {
            if (-not $db.DBInstanceIdentifier -or $db.DBSubnetGroup.VpcId -notlike 'vpc-*') { throw 'RDS VPC identity is incomplete; cannot exclude a network dependency.' }
            if ($db.DBSubnetGroup.VpcId -eq $vpc) {
                $issues.Add("DB: $($db.DBInstanceIdentifier). It still uses the selected VPC. DB cleanup is manual.")
            }
        }
    }
    $volumes = if ($vpc) { @(Get-DestroyList (Invoke-DestroyAws @('ec2','describe-volumes')) 'Volumes') } else { @() }
    $instances = @()
    if ($vpc) {
        $reservations = @(Get-DestroyList (Invoke-DestroyAws @('ec2','describe-instances','--filters',"Name=vpc-id,Values=$vpc")) 'Reservations')
        $instances = @($reservations | ForEach-Object { Get-DestroyList $_ 'Instances' } | Where-Object { $_.State.Name -ne 'terminated' })
    }
    $bastions = @($all | Where-Object Type -eq 'aws_instance' | ForEach-Object { $_.Attributes.id })
    $nodegroups = @($all | Where-Object Type -eq 'aws_eks_node_group' | ForEach-Object { $_.Attributes.node_group_name })
    $roots = @{}
    foreach ($instance in $instances) {
        $tags = Get-DestroyTags $instance
        $owned = $bastions -contains $instance.InstanceId -or ($nodegroups -contains $tags['eks:nodegroup-name'] -and $tags['eks:cluster-name'] -eq 'worker-ants-dev') -or ($PendingCleanup -and $PendingCleanup.instances -contains $instance.InstanceId)
        if (-not $owned) { $issues.Add("External EC2 / Karpenter node: $($instance.InstanceId). Remove manually while EKS is available and wait for termination.") }
        foreach ($disk in $instance.BlockDeviceMappings) {
            if ($instance.RootDeviceName -and $disk.DeviceName -eq $instance.RootDeviceName -and $disk.Ebs.VolumeId) {
                $roots[$disk.Ebs.VolumeId] = @{InstanceId=$instance.InstanceId;Owned=$owned;DeleteOnTermination=$disk.Ebs.DeleteOnTermination}
            }
        }
    }
    foreach ($volume in $volumes) {
        $tags = Get-DestroyTags $volume
        $project = $tags['KubernetesCluster'] -eq 'worker-ants-dev' -or $tags['ebs.csi.aws.com/cluster-name'] -eq 'worker-ants-dev' -or $tags.ContainsKey('kubernetes.io/cluster/worker-ants-dev') -or ($tags['Project'] -eq 'worker-ants' -and $tags['Environment'] -eq 'dev')
        $attachments = @(Get-DestroyList $volume 'Attachments')
        if ($volume.State -eq 'in-use' -and -not $attachments.Count) { throw "In-use EBS has no attachment identity: $($volume.VolumeId). Review its owner before deletion." }
        foreach ($attachment in $attachments) {
            if ($attachment.InstanceId -notlike 'i-*') { throw "EBS attachment identity is incomplete: $($volume.VolumeId). Cannot exclude a selected VPC dependency." }
        }
        $attached = @($attachments | Where-Object { $_.InstanceId -in @($instances.InstanceId) }).Count -gt 0
        if (-not $attached) {
            if ($project) { Write-Host "Retained EBS outside selected instances: $($volume.VolumeId) [$($volume.State)]. Not a selected VPC dependency; review storage/cost separately." }
            continue
        }
        if ($attached) {
            if ($PendingCleanup -and @($PendingCleanup.volumes | Where-Object { $_.id -ceq $volume.VolumeId }).Count) { continue }
            if ($roots.ContainsKey($volume.VolumeId)) {
                $root = $roots[$volume.VolumeId]
                if ($root.Owned -and $root.DeleteOnTermination -eq $true) { continue }
                $retention = if ($null -eq $root.DeleteOnTermination) { 'Unknown' } else { [string]$root.DeleteOnTermination }
                $guidance = if ($root.DeleteOnTermination -eq $true) { 'Handle through the owning node/instance and wait for termination cleanup' } else { 'Review the owning instance and retained root disk before cleanup' }
                $issues.Add("Instance root EBS: $($volume.VolumeId) [$($volume.State)] owner=$($root.InstanceId), DeleteOnTermination=$retention. $guidance; do not detach it as a PVC.")
                continue
            }
            $issues.Add("PVC/data EBS: $($volume.VolumeId) [$($volume.State)] $($tags['kubernetes.io/created-for/pvc/namespace'])/$($tags['kubernetes.io/created-for/pvc/name']). Attached to a selected VPC instance; clean through its owner manually.")
        }
    }
    if ($vpc) {
        foreach ($lb in @(Get-DestroyList (Invoke-DestroyAws @('elbv2','describe-load-balancers')) 'LoadBalancers')) {
            if ($lb.VpcId -eq $vpc -and -not ($PendingCleanup -and $PendingCleanup.load_balancers -contains $lb.LoadBalancerArn)) { $issues.Add("Load balancer: $($lb.LoadBalancerName). Remove through its Ingress/Service owner; wait for AWS cleanup.") }
        }
        $ownedSg = @($all | Where-Object Type -eq 'aws_security_group' | ForEach-Object { $_.Attributes.id })
        $ownedSg += @($all | Where-Object Type -eq 'aws_eks_cluster' | ForEach-Object { $_.Attributes.vpc_config.cluster_security_group_id })
        foreach ($sg in @(Get-DestroyList (Invoke-DestroyAws @('ec2','describe-security-groups')) 'SecurityGroups')) {
            if ($ownedSg -contains $sg.GroupId) { continue }
            if ($PendingCleanup -and @($PendingCleanup.groups | Where-Object { $_.id -ceq $sg.GroupId }).Count) { continue }
            $references = @(@($sg.IpPermissions) + @($sg.IpPermissionsEgress) | ForEach-Object { $_.UserIdGroupPairs } | Where-Object { $_.GroupId -in $ownedSg })
            if (($sg.VpcId -eq $vpc -and $sg.GroupName -ne 'default') -or $references.Count) { $issues.Add("External security group: $($sg.GroupId) [$($sg.GroupName)]. Clean its owning stack/dependencies.") }
        }
        $natIds = @($all | Where-Object Type -eq 'aws_nat_gateway' | ForEach-Object { $_.Attributes.id })
        $redis = @($all | Where-Object Type -eq 'aws_elasticache_cluster' | ForEach-Object { $_.Attributes.cluster_id })
        foreach ($eni in @(Get-DestroyList (Invoke-DestroyAws @('ec2','describe-network-interfaces','--filters',"Name=vpc-id,Values=$vpc")) 'NetworkInterfaces')) {
            $description = [string]$eni.Description
            $known = $eni.Attachment.InstanceId -and $eni.Attachment.InstanceId -in @($instances.InstanceId)
            $known = $known -or ($description -eq 'Amazon EKS worker-ants-dev' -and @($all | Where-Object Type -eq 'aws_eks_cluster').Count -gt 0)
            $known = $known -or ($description.StartsWith('Interface for NAT Gateway ') -and $natIds -contains $description.Substring(26))
            $known = $known -or ($description.StartsWith('ElastiCache ') -and $redis -contains $description.Substring(12))
            $known = $known -or ($description.StartsWith('aws-K8S-') -and @($instances.InstanceId) -contains $description.Substring(8))
            if ($PendingCleanup) {
                $lbDescriptions = @($PendingCleanup.load_balancers | ForEach-Object { 'ELB ' + ($_ -split ':loadbalancer/',2)[1] })
                $known = $known -or $lbDescriptions -contains $description
            }
            if ($PendingCni -and @($PendingCni | Where-Object {$_.id -ceq $eni.NetworkInterfaceId}).Count) { $known=$true }
            if (-not $known) { $issues.Add("External network interface: $($eni.NetworkInterfaceId) [$description]. Wait for owning service cleanup.") }
        }
        $endpointIds = @($all | Where-Object Type -eq 'aws_vpc_endpoint' | ForEach-Object { $_.Attributes.id })
        foreach ($endpoint in @(Get-DestroyList (Invoke-DestroyAws @('ec2','describe-vpc-endpoints','--filters',"Name=vpc-id,Values=$vpc")) 'VpcEndpoints')) {
            if ($endpointIds -notcontains $endpoint.VpcEndpointId) { $issues.Add("External VPC endpoint: $($endpoint.VpcEndpointId). Clean its owning stack.") }
        }
    } else {
        $remaining = @(Get-DestroyList (Invoke-DestroyAws @('ec2','describe-vpcs','--filters','Name=tag:Project,Values=worker-ants','Name=tag:Environment,Values=dev')) 'Vpcs')
        if ($remaining.Count) { $issues.Add('Project VPC exists outside the selected state. Review state ownership manually.') }
    }
    if ($issues.Count) {
        if (-not $Preview) { throw ("Preflight blocked. Manual cleanup required:`n - " + ($issues -join "`n - ")) }
        Write-Host ("PREVIEW BLOCKERS: actual deletion is blocked until these dependencies are cleared:`n - " + ($issues -join "`n - ")) -ForegroundColor Yellow
    }
    if ($CheckKubernetes -and @($all | Where-Object Type -eq 'aws_eks_cluster').Count) { Assert-DestroyKubernetes -BastionIds $bastions -PendingCleanup $PendingCleanup }
    if ($Preview) { foreach ($issue in $issues) { Write-Output $issue } }
}

function Assert-DestroyKubernetes([string[]]$BastionIds, $PendingCleanup) {
    $cluster = (Invoke-DestroyAws @('eks','describe-cluster','--name','worker-ants-dev')).cluster
    if ($cluster.arn -ne 'arn:aws:eks:ap-northeast-2:123456789012:cluster/worker-ants-dev' -or -not $cluster.endpoint -or -not $cluster.certificateAuthority.data) { throw 'EKS identity/configuration incomplete; cannot verify PVCs.' }
    $config = @{apiVersion='v1';kind='Config';'current-context'='cleanup-check';clusters=@(@{name='target';cluster=@{server=$cluster.endpoint;'certificate-authority-data'=$cluster.certificateAuthority.data}});contexts=@(@{name='cleanup-check';context=@{cluster='target';user='reader'}});users=@(@{name='reader';user=@{exec=@{apiVersion='client.authentication.k8s.io/v1beta1';command='aws';args=@('eks','get-token','--cluster-name','worker-ants-dev','--region','ap-northeast-2');interactiveMode='Never'}}})}
    $configText = ConvertTo-Json $config -Depth 12 -Compress
    if ($BastionIds.Count -eq 1) {
        # GET only. The temporary config does not change the bastion's normal kubeconfig.
        $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($configText))
        $command = @'
python3 - <<'PY'
import base64,json,os,subprocess,tempfile
with tempfile.TemporaryDirectory(prefix='destroy-preflight-') as d:
 p=os.path.join(d,'config')
 with open(p,'wb') as f: f.write(base64.b64decode('CONFIG_BASE64'))
 os.chmod(p,0o600)
 r=subprocess.run(['kubectl','--kubeconfig',p,'get','pvc,pv,ingress,services','-A','-o','json','--request-timeout=25s'],capture_output=True,text=True,timeout=35)
 if r.returncode: raise SystemExit('Kubernetes inventory failed; check bastion EKS access.')
 data=json.loads(r.stdout)
 if not isinstance(data.get('items'),list): raise SystemExit('Incomplete Kubernetes inventory')
 print(json.dumps({'items':[{'kind':x['kind'],'metadata':{'namespace':x['metadata'].get('namespace',''),'name':x['metadata']['name']}} for x in data['items'] if x['kind']!='Service' or x.get('spec',{}).get('type')=='LoadBalancer']}))
PY
'@
        $parameters = Join-Path $runDirectory 'ssm-parameters.json'
        $command = $command.Replace('CONFIG_BASE64',$encoded)
        [IO.File]::WriteAllText($parameters,(ConvertTo-Json @{commands=@($command);executionTimeout=@('60')} -Depth 4),[Text.UTF8Encoding]::new($false))
        $sent = Invoke-DestroyAws @('ssm','send-command','--document-name','AWS-RunShellScript','--instance-ids',$BastionIds[0],'--parameters',"file://$parameters",'--timeout-seconds','60')
        if (-not $sent.Command.CommandId) { throw 'SSM did not return a command ID; PVC verification failed.' }
        $deadline = [DateTime]::UtcNow.AddSeconds(75)
        do {
            $reply = Invoke-DestroyAws @('ssm','list-command-invocations','--command-id',$sent.Command.CommandId,'--details')
            $invocations = @(Get-DestroyList $reply 'CommandInvocations')
            if ($invocations.Count -eq 1 -and $invocations[0].Status -eq 'Success') {
                $result = ConvertFrom-DestroyJson ($invocations[0].CommandPlugins[0].Output) 'Bastion Kubernetes inventory'
                break
            }
            if ($invocations.Count -and $invocations[0].Status -notin @('Pending','InProgress','Delayed')) { throw 'Bastion PVC check failed. Check SSM/kubectl/EKS read access; deletion is blocked.' }
            if ([DateTime]::UtcNow -ge $deadline) { throw 'Bastion PVC check timed out; deletion is blocked.' }
            Start-Sleep -Seconds 2
        } while ($true)
    } else {
        # Resume when management was already removed: the caller needs EKS network/read access.
        $path = Join-Path $runDirectory 'kubeconfig'
        [IO.File]::WriteAllText($path,$configText,[Text.UTF8Encoding]::new($false))
        $output = @(& kubectl --kubeconfig $path get pvc,pv,ingress,services -A -o json --request-timeout=25s)
        if ($LASTEXITCODE -ne 0) { throw 'Cannot verify PVCs without a bastion. Retry from an EKS-connected host with kubectl and read access.' }
        $result = ConvertFrom-DestroyJson ($output -join "`n") 'Kubernetes inventory'
    }
    $items = @(Get-DestroyList $result 'items')
    $storage = @($items | Where-Object { $_.kind -in @('PersistentVolumeClaim','PersistentVolume') })
    if ($storage.Count) {
        $names = @($storage | ForEach-Object { "$($_.kind) $($_.metadata.namespace)/$($_.metadata.name)" })
        Write-Host ("Storage objects will not block base deletion:`n - " + ($names -join "`n - "))
        Write-Host 'EKS deletion discards cluster objects. This script does not delete PVC/PV objects or data EBS; detached disks remain a separate storage/cost task.'
    }
    # PVC/PV objects alone do not prevent removal of the selected AWS VPC.
    # Attached data disks are checked by Assert-DestroyInventory; keep ingress/LB
    # checks so their controllers can clean AWS dependencies before EKS is gone.
    $blocking = @($items | Where-Object { $_.kind -notin @('PersistentVolumeClaim','PersistentVolume') -and ($_.kind -ne 'Service' -or -not $_.spec -or $_.spec.type -eq 'LoadBalancer') })
    if ($PendingCleanup) {
        $approved = @(@($PendingCleanup.objects.ingresses) + @($PendingCleanup.objects.services) | ForEach-Object { "$($_.namespace)/$($_.name)" })
        $blocking = @($blocking | Where-Object { $_.kind -notin @('Ingress','Service') -or "$($_.metadata.namespace)/$($_.metadata.name)" -notin $approved })
    }
    if ($blocking.Count) {
        $names = @($blocking | ForEach-Object { "$($_.kind) $($_.metadata.namespace)/$($_.metadata.name)" })
        throw ("Kubernetes cleanup is manual. Stop GitOps recreation, clean these objects, then wait for AWS cleanup:`n - " + ($names -join "`n - "))
    }
}

function Invoke-DestroyTerraform([string]$Stack, [string[]]$Arguments, [switch]$Capture) {
    $env:TF_DATA_DIR = Join-Path $runDirectory "$Stack-data"
    if ($Stack -notin $stacks) { throw "Out-of-scope Terraform stack: $Stack." }
    $directory = Join-Path $Root "stacks/$Stack"
    $result = @(& terraform "-chdir=$directory" @Arguments)
    if ($LASTEXITCODE -ne 0) { throw "Terraform $($Arguments[0]) failed in $Stack. Remaining operations stopped; fix the error and rerun to build fresh plans." }
    if ($Capture) { return ($result -join "`n") }
    $result | ForEach-Object { Write-Host $_ }
}
function Assert-DestroyStateUnchanged($Before, $After, [string]$Stack) {
    if (-not $Before.lineage -or -not $After.lineage -or $null -eq $Before.serial -or $null -eq $After.serial -or $Before.lineage -cne $After.lineage -or $Before.serial -ne $After.serial) {
        throw "Shared state changed or has no revision in $Stack. No further deletion; coordinate with teammates and rerun for fresh plans."
    }
}

function Initialize-DestroyCredentials {
    # Reuse the refreshable CLI-to-SDK bridge: aws login profiles need this with older Terraform SDKs.
    # These files contain paths/profile names, never exported access keys or session tokens.
    $sourceConfig = $savedEnvironment['AWS_CONFIG_FILE']
    $sourceCredentials = $savedEnvironment['AWS_SHARED_CREDENTIALS_FILE']
    if (-not $sourceConfig) { $sourceConfig = Join-Path $env:USERPROFILE '.aws/config' }
    if (-not $sourceCredentials) { $sourceCredentials = Join-Path $env:USERPROFILE '.aws/credentials' }
    $helper = Join-Path $Root 'scripts/Export-TeamCredentials.ps1'
    if (-not (Test-Path -LiteralPath $helper -PathType Leaf)) { throw 'Credential refresh helper is missing; update the complete checkout.' }
    $settingsPath = Join-Path $runDirectory 'credential-settings.json'
    $settings = @{SourceConfig=$sourceConfig;SourceCredentials=$sourceCredentials;SourceProfile=$Profile;AwsExecutable=(Get-Command aws).Source;LockPath=(Join-Path $runDirectory 'credentials.lock')}
    [IO.File]::WriteAllText($settingsPath,($settings | ConvertTo-Json),[Text.UTF8Encoding]::new($false))
    $command = "& '$($helper.Replace("'","''"))' -SettingsPath '$($settingsPath.Replace("'","''"))'"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $configPath = Join-Path $runDirectory 'aws-config'
    [IO.File]::WriteAllText($configPath,"[profile safe-destroy]`nregion = ap-northeast-2`ncredential_process = powershell.exe -NoProfile -NonInteractive -OutputFormat Text -ExecutionPolicy Bypass -EncodedCommand $encoded`n",[Text.UTF8Encoding]::new($false))
    $env:AWS_CONFIG_FILE=$configPath; $env:AWS_SHARED_CREDENTIALS_FILE=$sourceCredentials; $env:AWS_PROFILE='safe-destroy'
    if ((Invoke-DestroyAws @('sts','get-caller-identity')).Account -ne '123456789012') { throw 'Credential bridge resolved the wrong account.' }
}

function Assert-DestroyPlan($Plan, $State, [string]$Stack) {
    if (-not $Plan.format_version -or $Plan.errored) { throw "Invalid or errored plan in $Stack." }
    foreach ($pair in @(@('account_id','123456789012'),@('project_name','worker-ants'),@('environment','dev'))) {
        if ($Plan.variables.($pair[0]).value -ne $pair[1]) { throw "Unexpected $($pair[0]) in $Stack plan." }
    }
    $known = @(Get-DestroyResources $State)
    foreach ($change in $Plan.resource_changes) {
        if ($change.mode -eq 'data') { continue }
        $action = $change.change.actions -join ','
        if ($action -notin @('delete','no-op')) { throw "Unexpected plan action $action in $Stack ($($change.address))." }
        if ($action -eq 'no-op') { continue }
        if ($change.type -eq 'aws_eip' -and ($change.address -ceq 'aws_eip.management' -or ($Plan.variables.management_eip_allocation_id.value -and $change.change.before.id -ceq $Plan.variables.management_eip_allocation_id.value) -or $change.change.before.id -ceq 'eipalloc-093fad2778db17934' -or $change.change.before.public_ip -ceq 'x.x.x.x')) { throw 'The retained management IP must not be released; deletion blocked.' }
        $dbLog = $change.type -eq 'aws_cloudwatch_log_group' -and $change.change.before.name -like '/aws/rds/*'
        $dbSg = $change.type -eq 'aws_security_group' -and $change.change.before.name -eq 'worker-ants-dev-postgresql'
        if ($change.type -match '^aws_(s3_|ecr_|db_|rds_|ebs_|efs_|fsx_|backup_|dynamodb_|secretsmanager_)' -or $dbLog -or $dbSg) { throw "Protected resource in deletion plan: $($change.address)." }
        if ($change.type -like 'aws_elasticache_*' -and $change.type -notin @('aws_elasticache_cluster','aws_elasticache_subnet_group')) { throw 'Unexpected cache resource in deletion plan.' }
        if ($change.type -eq 'aws_elasticache_cluster' -and $change.change.before.cluster_id -ne 'worker-ants-dev-redis') { throw 'Unexpected cache identity in deletion plan.' }
        $identities = @($known | Where-Object { $_.Type -eq $change.type -and $_.Attributes.id -eq $change.change.before.id })
        if (-not $identities.Count) { throw "Plan identity absent from reviewed state: $($change.address)." }
        if ($change.change.before.arn -match '^arn:aws:[^:]+:([^:]*):(\d{12}):') {
            if ($Matches[2] -ne '123456789012' -or ($Matches[1] -and $Matches[1] -ne 'ap-northeast-2')) { throw 'Foreign account/region ARN in plan.' }
        }
    }
}

function Invoke-SafeDestroy([string]$Root, [string]$Profile, [switch]$Preview) {
    $ErrorActionPreference = 'Stop'
    $PSNativeCommandUseErrorActionPreference = $false
    $bucket = 'worker-ants-dev-123456789012-tfstate'
    $stacks = @('07-management','02-eks','01-network')
    $savedEnvironment = @{}
    $names = @('PATH','AWS_PROFILE','AWS_REGION','AWS_DEFAULT_REGION','AWS_PAGER','AWS_IGNORE_CONFIGURED_ENDPOINT_URLS','AWS_CLI_AUTO_PROMPT','AWS_CONFIG_FILE','AWS_SHARED_CREDENTIALS_FILE','TF_DATA_DIR','TF_WORKSPACE','TF_INPUT','AWS_ACCESS_KEY_ID','AWS_SECRET_ACCESS_KEY','AWS_SESSION_TOKEN','AWS_SECURITY_TOKEN','AWS_ROLE_ARN','AWS_WEB_IDENTITY_TOKEN_FILE')
    $names += @(Get-ChildItem Env: | Where-Object { $_.Name -like 'TF_CLI_ARGS*' -or $_.Name -like 'AWS_ENDPOINT_URL*' } | ForEach-Object Name)
    foreach ($name in $names | Select-Object -Unique) { $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name,'Process') }
    $runDirectory = Join-Path ([IO.Path]::GetTempPath()) ('wa-destroy-' + [guid]::NewGuid().ToString('N'))
    try {
        foreach ($name in $savedEnvironment.Keys) {
            if ($name -match '^(TF_CLI_ARGS|AWS_ENDPOINT_URL)' -or $name -in @('AWS_ACCESS_KEY_ID','AWS_SECRET_ACCESS_KEY','AWS_SESSION_TOKEN','AWS_SECURITY_TOKEN','AWS_ROLE_ARN','AWS_WEB_IDENTITY_TOKEN_FILE')) { Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue }
        }
        # On newer PowerShell/.NET, SetEnvironmentVariable(null) can leave an empty value.
        # AWS CLI needs absent config overrides to resolve the default profile files.
        foreach ($name in @('AWS_CONFIG_FILE','AWS_SHARED_CREDENTIALS_FILE')) {
            if (-not [Environment]::GetEnvironmentVariable($name,'Process')) { Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue }
        }
        $env:AWS_REGION='ap-northeast-2'; $env:AWS_DEFAULT_REGION='ap-northeast-2'; $env:AWS_PAGER=''; $env:TF_WORKSPACE='default'; $env:TF_INPUT='0'
        $env:AWS_IGNORE_CONFIGURED_ENDPOINT_URLS='true'; $env:AWS_CLI_AUTO_PROMPT='off'
        $ancestor = [IO.DirectoryInfo]::new($Root)
        while ($null -ne $ancestor) {
            foreach ($relative in @('.tools/terraform','.tools/aws-cli/Amazon/AWSCLIV2','.tools/kubectl')) {
                $candidate = Join-Path $ancestor.FullName $relative
                if (Test-Path -LiteralPath $candidate -PathType Container) { $env:PATH = "$candidate$([IO.Path]::PathSeparator)$env:PATH" }
            }
            $ancestor=$ancestor.Parent
        }
        foreach ($tool in @('aws','terraform')) { if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { throw "Missing $tool. Install it or enter the project's tool-enabled terminal." } }
        $Profile = Resolve-DestroyProfile -Profile $Profile
        $env:AWS_PROFILE = $Profile
        Write-Host "Selected AWS profile: $Profile (local configuration; account verification follows)."
        if ((Invoke-DestroyAws @('sts','get-caller-identity')).Account -ne '123456789012') { throw "Wrong AWS account for profile '$Profile'. Expected team account 123456789012; nothing will be deleted. Use -Profile with the team's profile from aws configure list-profiles." }
        foreach ($stack in $stacks) {
            $text = Get-Content -LiteralPath (Join-Path $Root "stacks/$stack/backend.hcl") -Raw
            $expected = @{bucket=$bucket;key="stacks/$stack/terraform.tfstate";region='ap-northeast-2'}
            foreach ($key in $expected.Keys) {
                $hits = [regex]::Matches($text,"(?m)^\s*$key\s*=\s*`"([^`"]+)`"\s*$")
                if ($hits.Count -ne 1 -or $hits[0].Groups[1].Value -ne $expected[$key]) { throw "Unexpected backend $key in $stack." }
            }
            if ($text -match '(?m)^\s*(profile|assume_role|endpoints|endpoint|access_key|secret_key|token)\s*=') { throw "Unsupported backend identity override in $stack." }
        }
        New-Item -ItemType Directory -Path $runDirectory | Out-Null
        # Plans may contain sensitive values. Use a short path (Git/Windows MAX_PATH) and restrictive ACL.
        if ($env:OS -eq 'Windows_NT') {
            $acl = [Security.AccessControl.DirectorySecurity]::new()
            $acl.SetAccessRuleProtection($true,$false)
            $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
            $acl.SetOwner($sid)
            $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid,'FullControl','ContainerInherit,ObjectInherit','None','Allow'))
            Set-Acl -LiteralPath $runDirectory -AclObject $acl
        } else { throw 'This entry point supports Windows PowerShell 5.1/7.' }
        Initialize-DestroyCredentials
        Write-Host 'Scope: 07-management -> 02-eks -> 01-network; team account 123456789012, Seoul. DB resources and 08 state are manual and untouched.'
        $states = Get-DestroyStates
        $privateHelm=@(Get-BaseHelmReleases $states)
        $cleanupPlan = Get-BaseRuntimeCleanupPlan $states -Preview:$Preview
        $vpc=@(Get-DestroyResources $states['01-network'] | Where-Object Type -eq 'aws_vpc' | ForEach-Object {$_.Attributes.id})
        $cniPlan=@(if($vpc.Count -eq 1){Get-BaseCniCleanupPlan $vpc[0] @($cleanupPlan.instances)})
        foreach($eni in $cniPlan){Write-Host "REVIEWED CNI residual: $($eni.id), node $($eni.owner). Only deleted after the node is terminated and the interface is unused."}
        $previewBlockers=@(Assert-DestroyInventory $states -CheckKubernetes -PendingCleanup $cleanupPlan -PendingCni $cniPlan -Preview:$Preview)
        $plans = @{}
        foreach ($stack in $stacks) {
            if (-not @(Get-DestroyResources $states[$stack]).Count) { Write-Host "SKIP $stack (empty managed state)"; continue }
            Invoke-DestroyTerraform $stack @('init','-reconfigure','-input=false','-backend-config=backend.hcl','-lockfile=readonly')
            if ((Invoke-DestroyTerraform $stack @('workspace','show') -Capture).Trim() -ne 'default') { throw 'Only the shared default workspace is supported.' }
            $current = ConvertFrom-DestroyJson (Invoke-DestroyTerraform $stack @('state','pull') -Capture) "State $stack"
            Assert-DestroyStateUnchanged $states[$stack] $current $stack
            $plans[$stack] = Join-Path $runDirectory "$stack.tfplan"
            $planArguments=@('plan','-destroy','-input=false','-lock-timeout=60s',"-out=$($plans[$stack])")
            # Preview only: a Windows PC may not reach the private EKS Helm API.
            # This saved EKS preview MUST be replaced after bastion-side uninstall.
            if ($stack -eq '02-eks' -and $privateHelm.Count) {$planArguments+='-refresh=false'}
            Invoke-DestroyTerraform $stack $planArguments
            $plan = ConvertFrom-DestroyJson (Invoke-DestroyTerraform $stack @('show','-json',$plans[$stack]) -Capture) "Plan $stack"
            Assert-DestroyPlan $plan $current $stack
            $deletes = @($plan.resource_changes | Where-Object { $_.mode -ne 'data' -and ($_.change.actions -join ',') -eq 'delete' }).Count
            Write-Host "REVIEWED $stack : $deletes planned deletions."
        }
        if ($Preview) {
            if ($previewBlockers.Count) { Write-Host 'Conditional preview complete. Actual deletion remains BLOCKED; clear the listed prerequisites and generate a new preview.' -ForegroundColor Yellow }
            else { Write-Host 'Preview complete.' }
            Write-Host 'No Terraform apply, workload stop, resource deletion or backup creation was executed.'
            return
        }
        if (-not $plans.Count) { Write-Host 'No managed resources remain in the three base stacks. DB state and other stores are outside this scope.'; return }
        Write-Host 'ECR/S3/backup storage is retained. Coordinate with teammates: no concurrent deploy or GitOps recreation.'
        if ((Read-Host 'Type DELETE for reviewed runtime/data-EBS cleanup and base deletion (DB/S3/ECR excluded)') -cne 'DELETE') { throw 'Cancelled. No deletion was started.' }
        $latest = Get-DestroyStates
        foreach ($stack in $stacks) { Assert-DestroyStateUnchanged $states[$stack] $latest[$stack] $stack }
        Assert-DestroyInventory $latest -CheckKubernetes -PendingCleanup $cleanupPlan -PendingCni $cniPlan
        if ($cleanupPlan) {
            Invoke-BaseRuntimeCleanup $latest $cleanupPlan
            $latest = Get-DestroyStates
            foreach ($stack in $stacks) { Assert-DestroyStateUnchanged $states[$stack] $latest[$stack] $stack }
        }
        if($cniPlan.Count){Invoke-BaseCniCleanup $vpc[0] $cniPlan}
        Assert-DestroyInventory $latest -CheckKubernetes
        if ($privateHelm.Count) {
            $afterHelm=Remove-BaseAbsentHelmState $latest['02-eks'] $cleanupPlan
            $states['02-eks']=$afterHelm
            $latest=Get-DestroyStates
            foreach($stack in $stacks){Assert-DestroyStateUnchanged $states[$stack] $latest[$stack] $stack}
            # Fresh ordinary plan without Helm in state: never apply the unrefreshed preview.
            Invoke-DestroyTerraform '02-eks' @('plan','-destroy','-input=false','-lock-timeout=60s',"-out=$($plans['02-eks'])")
            $fresh=ConvertFrom-DestroyJson (Invoke-DestroyTerraform '02-eks' @('show','-json',$plans['02-eks']) -Capture) 'Refreshed EKS destroy plan'
            Assert-DestroyPlan $fresh $latest['02-eks'] '02-eks'
        }
        $vpcIds = @($stacks | ForEach-Object { Get-DestroyResources $states[$_] } | Where-Object Type -eq 'aws_vpc' | ForEach-Object { $_.Attributes.id })
        $eipIds = @($stacks | ForEach-Object { Get-DestroyResources $states[$_] } | Where-Object Type -eq 'aws_eip' | ForEach-Object { $_.Attributes.id })
        foreach ($stack in $stacks) {
            if (-not $plans.ContainsKey($stack)) { continue }
            Invoke-DestroyTerraform $stack @('apply','-input=false','-lock-timeout=60s',$plans[$stack])
            $after = ConvertFrom-DestroyJson (Invoke-DestroyTerraform $stack @('state','pull') -Capture) "State $stack"
            if (@(Get-DestroyResources $after).Count) { throw "$stack still has managed resources. Remaining operations stopped." }
        }
        $remainingVpcs = @(Get-DestroyList (Invoke-DestroyAws @('ec2','describe-vpcs')) 'Vpcs' | Where-Object { $_.VpcId -in $vpcIds })
        $remainingIps = @(Get-DestroyList (Invoke-DestroyAws @('ec2','describe-addresses')) 'Addresses' | Where-Object { $_.AllocationId -in $eipIds })
        if ($remainingVpcs.Count -or $remainingIps.Count) { throw 'Postcheck found a remaining VPC/EIP. Deletion is not confirmed complete; inspect AWS and state.' }
        Write-Host 'Base deletion verified: 07-management, 02-eks, 01-network. DB resources/state and ECR/S3/backup storage were not modified.'
    } finally {
        foreach ($name in $savedEnvironment.Keys) {
            if ($null -eq $savedEnvironment[$name]) { Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue }
            else { [Environment]::SetEnvironmentVariable($name,$savedEnvironment[$name],'Process') }
        }
        if (Test-Path -LiteralPath $runDirectory) {
            $resolved = [IO.Path]::GetFullPath($runDirectory)
            $temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
            if (-not $resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -or (Split-Path -Leaf $resolved) -notlike 'wa-destroy-*') { throw 'Unsafe temporary directory cleanup path.' }
            Remove-Item -LiteralPath $resolved -Recurse -Force
        }
    }
}
