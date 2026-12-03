# Runtime-only cleanup. All AWS writes use the operator's chosen profile, never
# exported credentials or the bastion's instance role. DB/S3/ECR are excluded.
function Get-BaseHelmReleases($States) {
    foreach ($stack in $stacks) {
        foreach ($resource in @($States[$stack].resources | Where-Object { $_.mode -eq 'managed' -and $_.type -eq 'helm_release' })) {
            if ($stack -cne '02-eks' -or $resource.name -cne 'external_dns' -or $resource.module -or @($resource.instances).Count -ne 1 -or ($resource.provider -and $resource.provider -cne 'provider["registry.terraform.io/hashicorp/helm"]')) { throw 'Unreviewed Helm state; no automatic uninstall.' }
            $instance=$resource.instances[0];$a=$instance.attributes
            $knownIndex=($null -eq $instance.index_key) -or (($instance.index_key -is [int] -or $instance.index_key -is [long]) -and $instance.index_key -eq 0)
            if ($instance.deposed -or -not $knownIndex -or $a.id -cne 'external-dns' -or $a.name -cne 'external-dns' -or $a.namespace -cne 'kube-system' -or $a.chart -cne 'external-dns' -or ([string]$a.repository).TrimEnd('/') -cne 'https://kubernetes-sigs.github.io/external-dns' -or $a.version -cnotmatch '^\d+\.\d+\.\d+$') { throw 'Unreviewed Helm release identity; no automatic uninstall.' }
            # Never forward values/set/metadata: ExternalDNS values contain a DNS API token.
            @{name=$a.name;namespace=$a.namespace;chart=$a.chart;repository=([string]$a.repository).TrimEnd('/');version=$a.version;disable_webhooks=($a.disable_webhooks -eq $true)}
        }
    }
}

function ConvertTo-BaseStableValue($Value) {
    if ($null -eq $Value) { return $null }
    # Pipeline-wrapped primitives can satisfy [pscustomobject]; classify them first.
    if ($Value -is [string] -or $Value.GetType().IsValueType) { return $Value }
    if ($Value -is [array]) {
        $items=[Collections.Generic.List[object]]::new()
        foreach($item in $Value){$items.Add((ConvertTo-BaseStableValue $item))}
        return ,$items.ToArray()
    }
    if ($Value -is [Collections.IDictionary]) {
        $map=[ordered]@{};foreach($key in @($Value.Keys | Sort-Object)){$map[$key]=ConvertTo-BaseStableValue $Value[$key]};return $map
    }
    if ($Value -is [pscustomobject]) {
        $map=[ordered]@{};foreach($key in @($Value.PSObject.Properties.Name | Sort-Object)){$map[$key]=ConvertTo-BaseStableValue $Value.$key};return $map
    }
    return $Value
}
function ConvertTo-BaseStableJson($Value) { return ConvertTo-Json -InputObject (ConvertTo-BaseStableValue $Value) -Depth 90 -Compress }

function ConvertTo-BaseOutputType($Type) {
    if ($Type -is [string] -and $Type -cin @('string','number','bool')) { return $Type }
    if ($Type -isnot [array] -or $Type.Count -ne 2) { throw 'Unsupported state output type; preserve state manually.' }
    switch -CaseSensitive ($Type[0]) {
        'object' { $keys=if($Type[1] -is [Collections.IDictionary]){@($Type[1].Keys)}else{@($Type[1].PSObject.Properties.Name)};foreach($key in $keys){if($key -cnotmatch '^[A-Za-z_][A-Za-z0-9_-]*$'){throw 'Unsupported output attribute name.'}};if($Type[1] -is [Collections.IDictionary]){$fields=@($Type[1].Keys | Sort-Object | ForEach-Object {$_+'='+(ConvertTo-BaseOutputType $Type[1][$_])})}else{$fields=@($Type[1].PSObject.Properties | Sort-Object Name | ForEach-Object {$_.Name+'='+(ConvertTo-BaseOutputType $_.Value)})};return 'object({'+($fields -join ',')+'})' }
        'tuple' { return 'tuple(['+(@($Type[1] | ForEach-Object {ConvertTo-BaseOutputType $_}) -join ',')+'])' }
        {$_ -cin @('list','set','map')} { return $Type[0]+'('+(ConvertTo-BaseOutputType $Type[1])+')' }
        default { throw 'Unsupported state output type; no state handoff.' }
    }
}
function New-BaseHelmForgetConfiguration($State) {
    $variables=[ordered]@{};$outputs=[ordered]@{};$index=0
    foreach($property in @($State.outputs.PSObject.Properties | Sort-Object Name)) {
        $name='preserved_'+$index;$index++
        $variables[$name]=@{type=(ConvertTo-BaseOutputType $property.Value.type);sensitive=($property.Value.sensitive -eq $true)}
        $outputs[$property.Name]=@{value=('${var.'+$name+'}');sensitive=($property.Value.sensitive -eq $true)}
    }
    return @{removed=@(@{from='helm_release.external_dns';lifecycle=@{destroy=$false}});variable=$variables;output=$outputs}
}
function Assert-BaseHelmForgetPlan($Plan,$State) {
    $changes=@($Plan.resource_changes)
    $resource=@($State.resources | Where-Object {$_.mode -eq 'managed' -and $_.type -eq 'helm_release' -and $_.name -eq 'external_dns'})
    if($resource.Count -ne 1){throw 'Expected one reviewed ExternalDNS state resource.'}
    $expectedAddress=if($null -eq $resource[0].instances[0].index_key){'helm_release.external_dns'}else{'helm_release.external_dns[0]'}
    if ($Plan.errored -or $changes.Count -ne 1 -or $changes[0].address -cne $expectedAddress -or $changes[0].type -cne 'helm_release' -or ($changes[0].change.actions -join ',') -cne 'forget' -or $changes[0].change.before.id -cne 'external-dns') { throw 'Helm state plan must ONLY forget the already absent ExternalDNS release.' }
    if($Plan.output_changes){foreach($change in $Plan.output_changes.PSObject.Properties) { if(($change.Value.actions -join ',') -cne 'no-op'){throw 'Helm state plan would change stack outputs.'} }}
}
function Assert-BaseHelmForgottenState($Before,$After) {
    $outputSets=@()
    foreach($state in @($Before,$After)) {
        $map=@{}
        foreach($property in $state.outputs.PSObject.Properties){$map[$property.Name]=@{type=$property.Value.type;value=$property.Value.value;sensitive=($property.Value.sensitive -eq $true)}}
        $outputSets+=ConvertTo-BaseStableJson $map
    }
    if ($After.lineage -cne $Before.lineage -or $After.serial -le $Before.serial -or $outputSets[0] -cne $outputSets[1]) { throw 'Helm state handoff changed lineage/outputs or did not advance revision; stop.' }
    $remaining=@($Before.resources | Where-Object {-not ($_.mode -eq 'managed' -and $_.type -eq 'helm_release' -and $_.name -eq 'external_dns' -and -not $_.module)})
    if ((ConvertTo-BaseStableJson $remaining) -cne (ConvertTo-BaseStableJson @($After.resources))) { throw 'Helm state handoff changed other state resources; stop.' }
}
function Invoke-BaseHelmTerraform([string[]]$Arguments,[switch]$Capture) {
    $env:TF_DATA_DIR=Join-Path $runDirectory 'helm-forget-data'
    $result=@(& terraform "-chdir=$helmDirectory" @Arguments)
    if ($LASTEXITCODE -ne 0) { throw "ExternalDNS state handoff $($Arguments[0]) failed; base deletion stopped. Keep the bastion and rerun after inspection." }
    if ($Capture) {return ($result -join "`n")}
    $result | ForEach-Object {Write-Host $_}
}
function Get-BaseLockedProviders([string]$Text) {
    $providers=@{}
    $blocks=[regex]::Matches($Text,'(?m)^provider "([^"]+)"\s*\{\s*version\s*=\s*"([0-9]+\.[0-9]+\.[0-9]+)"')
    if($blocks.Count -ne [regex]::Matches($Text,'(?m)^provider ').Count){throw 'Unreadable provider lock entry.'}
    foreach($block in $blocks){
        $source=$block.Groups[1].Value
        if($source -cnotmatch '^registry\.terraform\.io/hashicorp/(aws|helm|cloudinit|null|time|tls)$'){throw 'Unreviewed provider source in state handoff lock.'}
        $name=$Matches[1]
        if($providers.ContainsKey($name)){throw 'Duplicate provider lock entry.'}
        $providers[$name]=@{source="hashicorp/$name";version=('= '+$block.Groups[2].Value)}
    }
    if(-not $providers.ContainsKey('aws') -or -not $providers.ContainsKey('helm')){throw 'Missing locked provider for bounded state handoff.'}
    return $providers
}
function Assert-BaseProviderSelection([string]$Before,[string]$After) {
    if((ConvertTo-BaseStableJson (Get-BaseLockedProviders $Before)) -cne (ConvertTo-BaseStableJson (Get-BaseLockedProviders $After))){throw 'Temporary state handoff changed provider selections; no state apply.'}
}
function Remove-BaseAbsentHelmState($Before,$CleanupPlan) {
    $releases=@(Get-BaseHelmReleases @{'02-eks'=$Before})
    # This function is called only after the SSM worker confirmed normal uninstall/absence.
    if ($releases.Count -ne 1 -or @($CleanupPlan.helm).Count -ne 1) { throw 'No reviewed ExternalDNS cleanup receipt; state remains unchanged.' }
    $helmDirectory=Join-Path $runDirectory 'helm-forget';New-Item -ItemType Directory -Path $helmDirectory | Out-Null
    $lock=Join-Path $Root 'stacks/02-eks/.terraform.lock.hcl'
    $lockText=Get-Content -LiteralPath $lock -Raw
    $providers=Get-BaseLockedProviders $lockText
    $config=New-BaseHelmForgetConfiguration $Before
    $config.terraform=@{required_version='>= 1.15.0, < 2.0.0';required_providers=$providers;backend=@{s3=@{bucket=$bucket;key='stacks/02-eks/terraform.tfstate';region='ap-northeast-2';encrypt=$true;use_lockfile=$true}}}
    $config.provider=@{aws=@{region='ap-northeast-2';allowed_account_ids=@('123456789012')};helm=@{}}
    $values=[ordered]@{};$index=0
    foreach($property in @($Before.outputs.PSObject.Properties | Sort-Object Name)){$values['preserved_'+$index]=$property.Value.value;$index++}
    [IO.File]::WriteAllText((Join-Path $helmDirectory 'main.tf.json'),(ConvertTo-Json $config -Depth 90),[Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText((Join-Path $helmDirectory 'preserved.auto.tfvars.json'),(ConvertTo-Json $values -Depth 90),[Text.UTF8Encoding]::new($false))
    Copy-Item -LiteralPath $lock -Destination (Join-Path $helmDirectory '.terraform.lock.hcl')
    # The minimal configuration has different dependency constraints from the
    # full EKS stack. Update only this private COPY, with every version pinned;
    # the original lock/checksums remain the source of provider selections.
    Invoke-BaseHelmTerraform @('init','-reconfigure','-input=false')
    Assert-BaseProviderSelection $lockText (Get-Content -LiteralPath (Join-Path $helmDirectory '.terraform.lock.hcl') -Raw)
    if ((Invoke-BaseHelmTerraform @('workspace','show') -Capture).Trim() -cne 'default') {throw 'Only default workspace is allowed for Helm state handoff.'}
    $current=ConvertFrom-DestroyJson (Invoke-BaseHelmTerraform @('state','pull') -Capture) 'EKS state before Helm handoff'
    Assert-DestroyStateUnchanged $Before $current '02-eks'
    $path=Join-Path $runDirectory 'helm-forget.tfplan'
    Invoke-BaseHelmTerraform @('plan','-refresh=false','-input=false','-lock-timeout=60s','-target=helm_release.external_dns',"-out=$path")
    $plan=ConvertFrom-DestroyJson (Invoke-BaseHelmTerraform @('show','-json',$path) -Capture) 'Helm state plan'
    Assert-BaseHelmForgetPlan $plan $Before
    # The plan itself may have read a concurrent newer state after our first pull.
    # Check after planning too; saved-plan locking rejects mutations after this check.
    $plannedState=ConvertFrom-DestroyJson (Invoke-BaseHelmTerraform @('state','pull') -Capture) 'EKS state after Helm planning'
    Assert-DestroyStateUnchanged $Before $plannedState '02-eks'
    Invoke-BaseHelmTerraform @('apply','-input=false','-lock-timeout=60s',$path)
    $after=ConvertFrom-DestroyJson (Invoke-BaseHelmTerraform @('state','pull') -Capture) 'EKS state after Helm handoff'
    Assert-BaseHelmForgottenState $Before $after
    return $after
}

function Get-BaseCniIdentity($Eni,[string]$Vpc) {
    $tags=@{};foreach($tag in $Eni.TagSet){if($tags.ContainsKey($tag.Key)){throw 'Duplicate CNI ownership tag.'};$tags[$tag.Key]=$tag.Value}
    $owner=$tags['node.k8s.amazonaws.com/instance_id']
    if ($Eni.NetworkInterfaceId -cnotmatch '^eni-[a-f0-9]{8,17}$' -or $Eni.VpcId -cne $Vpc -or $Eni.OwnerId -cne '123456789012' -or $Eni.InterfaceType -cne 'interface' -or $Eni.RequesterManaged -ne $false -or $Eni.Association -or $owner -cnotmatch '^i-[a-f0-9]{8,17}$' -or $Eni.Description -cne "aws-K8S-$owner" -or $tags['cluster.k8s.amazonaws.com/name'] -cne 'worker-ants-dev' -or $tags['eks:eni:owner'] -cne 'amazon-vpc-cni' -or -not $Eni.SubnetId -or -not $Eni.MacAddress -or -not $Eni.PrivateIpAddress) {throw 'Unproven CNI network interface; no automatic deletion.'}
    return @{id=$Eni.NetworkInterfaceId;owner=$owner;vpc=$Vpc;subnet=$Eni.SubnetId;mac=$Eni.MacAddress;ip=$Eni.PrivateIpAddress}
}
function Get-BaseCniOwner([string]$InstanceId,[string]$Vpc) {
    $reply=Invoke-DestroyAws @('ec2','describe-instances','--instance-ids',$InstanceId)
    $owners=@(Get-DestroyList $reply 'Reservations' | ForEach-Object {Get-DestroyList $_ 'Instances'})
    if($owners.Count -ne 1 -or $owners[0].InstanceId -cne $InstanceId){throw 'CNI node ownership could not be verified.'}
    $owner=$owners[0];$tags=Get-DestroyTags $owner
    $cluster=$tags['kubernetes.io/cluster/worker-ants-dev'] -ceq 'owned' -or $tags['eks:eks-cluster-name'] -ceq 'worker-ants-dev' -or $tags['eks:cluster-name'] -ceq 'worker-ants-dev'
    if(-not $cluster -or (-not $tags['karpenter.sh/nodepool'] -and -not $tags['eks:nodegroup-name']) -or ($owner.State.Name -cne 'terminated' -and $owner.VpcId -cne $Vpc)){throw 'CNI owner is not a verified project node.'}
    return $owner
}
function Get-BaseCniCleanupPlan([string]$Vpc,[string[]]$DynamicInstances=@()) {
    foreach($eni in @(Get-DestroyList (Invoke-DestroyAws @('ec2','describe-network-interfaces','--filters',"Name=vpc-id,Values=$Vpc")) 'NetworkInterfaces')) {
        $tags=@{};foreach($tag in $eni.TagSet){$tags[$tag.Key]=$tag.Value}
        if($tags['cluster.k8s.amazonaws.com/name'] -cne 'worker-ants-dev' -or $tags['eks:eni:owner'] -cne 'amazon-vpc-cni'){continue}
        # VPC CNI also tags the node's primary interface. EC2 owns its lifecycle;
        # it is not a detached residual ENI and has no aws-K8S-* description.
        if ($null -ne $eni.Attachment.DeviceIndex -and [string]$eni.Attachment.DeviceIndex -ceq '0') {
            $owner=$tags['node.k8s.amazonaws.com/instance_id']
            if ($eni.NetworkInterfaceId -cnotmatch '^eni-[a-f0-9]{8,17}$' -or $eni.VpcId -cne $Vpc -or $eni.OwnerId -cne '123456789012' -or $eni.InterfaceType -cne 'interface' -or $eni.RequesterManaged -ne $false -or $owner -cnotmatch '^i-[a-f0-9]{8,17}$' -or $eni.Attachment.InstanceId -cne $owner) { throw 'Unproven primary CNI interface owner; no automatic deletion.' }
            $null=Get-BaseCniOwner $owner $Vpc
            continue
        }
        $identity=Get-BaseCniIdentity $eni $Vpc
        $owner=Get-BaseCniOwner $identity.owner $Vpc
        if($owner.State.Name -ceq 'terminated' -or $identity.owner -cin $DynamicInstances){$identity}
    }
}
function Invoke-BaseCniCleanup([string]$Vpc,$Plan) {
    foreach($identity in $Plan) {
        # Give VPC CNI/AWS a bounded chance to finish normal release first.
        for($attempt=0;$attempt -lt 13;$attempt++) {
            $items=@(Get-DestroyList (Invoke-DestroyAws @('ec2','describe-network-interfaces','--filters',"Name=network-interface-id,Values=$($identity.id)")) 'NetworkInterfaces')
            if(-not $items.Count){break}
            if($items.Count -ne 1 -or (ConvertTo-BaseStableJson (Get-BaseCniIdentity $items[0] $Vpc)) -cne (ConvertTo-BaseStableJson $identity)){throw 'CNI identity changed since review; stop.'}
            $owner=Get-BaseCniOwner $identity.owner $Vpc
            if($owner.State.Name -cne 'terminated'){throw 'CNI owner is not terminated; no interface deletion.'}
            if($attempt -eq 12) {
                $eni=$items[0]
                if($eni.Status -cne 'available' -or $eni.Attachment){throw 'CNI is still attached/unavailable; no force detach.'}
                Assert-BaseDbDetached $Vpc
                Invoke-BaseCleanupAwsWrite @('ec2','delete-network-interface','--network-interface-id',$identity.id)
                for($wait=0;$wait -lt 13;$wait++){
                    $remaining=@(Get-DestroyList (Invoke-DestroyAws @('ec2','describe-network-interfaces','--filters',"Name=network-interface-id,Values=$($identity.id)")) 'NetworkInterfaces')
                    if(-not $remaining.Count){break}
                    if($wait -eq 12){throw 'CNI deletion not confirmed; rerun after AWS finishes.'}
                    Start-Sleep -Seconds 5
                }
                break
            }
            Start-Sleep -Seconds 5
        }
    }
}

function Get-BaseCleanupContext($States, [switch]$Preview) {
    $all = @($stacks | ForEach-Object { Get-DestroyResources $States[$_] })
    $vpcs = @($all | Where-Object Type -eq 'aws_vpc')
    if (-not $vpcs.Count) { return $null }
    if ($vpcs.Count -ne 1) { throw 'Multiple VPCs in state; no automatic cleanup.' }
    $vpc = $vpcs[0].Attributes
    $owner = if ($vpc.tags_all) { $vpc.tags_all } else { $vpc.tags }
    if ($owner.Project -cne 'worker-ants' -or $owner.Environment -cne 'dev') { throw 'Unexpected VPC owner in shared state.' }
    $dbs = @(Get-DestroyList (Invoke-DestroyAws @('rds','describe-db-instances')) 'DBInstances')
    # Retain the existing, detailed DB/dependency diagnostics before any mutation.
    foreach ($db in $dbs) {
        if (-not $db.DBSubnetGroup.VpcId) { throw 'RDS VPC identity is incomplete; cannot exclude a network dependency.' }
        if ($db.DBSubnetGroup.VpcId -eq $vpc.id -and -not $Preview) { return $null }
    }
    $reservations = @(Get-DestroyList (Invoke-DestroyAws @('ec2','describe-instances','--filters',"Name=vpc-id,Values=$($vpc.id)")) 'Reservations')
    $instances = @($reservations | ForEach-Object { Get-DestroyList $_ 'Instances' } | Where-Object { $_.State.Name -ne 'terminated' })
    $owned = @($all | Where-Object Type -eq 'aws_instance' | ForEach-Object { $_.Attributes.id })
    $nodegroups = @($all | Where-Object Type -eq 'aws_eks_node_group' | ForEach-Object { $_.Attributes.node_group_name })
    foreach ($instance in $instances) {
        $t = Get-DestroyTags $instance
        if ($nodegroups -contains $t['eks:nodegroup-name'] -and $t['eks:cluster-name'] -eq 'worker-ants-dev') { $owned += $instance.InstanceId }
    }
    $volumes = @(Get-DestroyList (Invoke-DestroyAws @('ec2','describe-volumes')) 'Volumes')
    $lbs = @(Get-DestroyList (Invoke-DestroyAws @('elbv2','describe-load-balancers')) 'LoadBalancers' | Where-Object { $_.VpcId -eq $vpc.id })
    $groups = @(Get-DestroyList (Invoke-DestroyAws @('ec2','describe-security-groups')) 'SecurityGroups')
    $candidate = @($instances | Where-Object { $t=Get-DestroyTags $_; $t['karpenter.sh/nodepool'] -and ($t['kubernetes.io/cluster/worker-ants-dev'] -eq 'owned' -or $t['eks:eks-cluster-name'] -eq 'worker-ants-dev') }).Count -gt 0
    $candidate = $candidate -or @($volumes | Where-Object { $t=Get-DestroyTags $_; $t['KubernetesCluster'] -eq 'worker-ants-dev' -and $t['ebs.csi.aws.com/cluster-name'] -eq 'worker-ants-dev' -and $t['kubernetes.io/cluster/worker-ants-dev'] -eq 'owned' -and $t['kubernetes.io/created-for/pvc/name'] }).Count -gt 0
    $candidate = $candidate -or @($lbs | Where-Object { $_.LoadBalancerArn }).Count -gt 0
    $candidate = $candidate -or @($groups | Where-Object { $t=Get-DestroyTags $_; $_.VpcId -eq $vpc.id -and $t['elbv2.k8s.aws/cluster'] -eq 'worker-ants-dev' }).Count -gt 0
    $hasCluster=@($all | Where-Object Type -eq 'aws_eks_cluster').Count -gt 0
    $hasBastion=@($all | Where-Object Type -eq 'aws_instance').Count -eq 1
    if (-not $candidate -and (-not $hasCluster -or -not $hasBastion)) { return $null }
    foreach ($lb in $lbs) {
        if (-not $lb.LoadBalancerArn) { throw 'Incomplete load balancer identity; no automatic cleanup.' }
        $description = @(Get-DestroyList (Invoke-DestroyAws @('elbv2','describe-tags','--resource-arns',$lb.LoadBalancerArn)) 'TagDescriptions')
        if ($description.Count -ne 1 -or $description[0].ResourceArn -cne $lb.LoadBalancerArn) { throw 'Invalid load balancer ownership response.' }
        $lb | Add-Member NoteProperty Tags @($description[0].Tags) -Force
    }
    $sgs = @($all | Where-Object Type -eq 'aws_security_group' | ForEach-Object { $_.Attributes.id })
    $sgs += @($all | Where-Object Type -eq 'aws_eks_cluster' | ForEach-Object { $_.Attributes.vpc_config.cluster_security_group_id })
    $instanceIds=@($instances.InstanceId)
    $selectedVolumes=@($volumes | Where-Object { $t=Get-DestroyTags $_; $t.KubernetesCluster -eq 'worker-ants-dev' -or @($_.Attachments | Where-Object { $_.InstanceId -in $instanceIds }).Count })
    return @{account='123456789012';cluster='worker-ants-dev';vpc=$vpc.id;helm=@(Get-BaseHelmReleases $States);
        databases=@($dbs | ForEach-Object { @{DBInstanceIdentifier=$_.DBInstanceIdentifier;DBSubnetGroup=@{VpcId=$_.DBSubnetGroup.VpcId};VpcSecurityGroups=@($_.VpcSecurityGroups)} });
        instances=@($instances | Select-Object InstanceId,VpcId,State,RootDeviceName,Tags,BlockDeviceMappings);owned_instances=@($owned);owned_groups=@($sgs);
        volumes=@($selectedVolumes | Select-Object VolumeId,State,Size,CreateTime,AvailabilityZone,Tags,Attachments);
        all_volume_ids=@($volumes | ForEach-Object { $_.VolumeId });
        load_balancers=@($lbs | Select-Object LoadBalancerArn,VpcId,Tags);
        security_groups=@($groups | Where-Object { $_.VpcId -eq $vpc.id } | Select-Object GroupId,GroupName,VpcId,OwnerId,Tags)}
}

function Invoke-BaseCleanupWorker($States, $Context, [string]$Mode, $Plan) {
    $bastions = @($stacks | ForEach-Object { Get-DestroyResources $States[$_] } | Where-Object Type -eq 'aws_instance' | ForEach-Object { $_.Attributes.id })
    if ($bastions.Count -ne 1) { throw 'Automatic runtime cleanup needs the existing SSM-online bastion. No force cleanup is attempted; restore its access or resolve the remaining runtime resources first.' }
    $cluster = (Invoke-DestroyAws @('eks','describe-cluster','--name','worker-ants-dev')).cluster
    if ($cluster.arn -cne 'arn:aws:eks:ap-northeast-2:123456789012:cluster/worker-ants-dev' -or $cluster.resourcesVpcConfig.vpcId -cne $Context.vpc -or -not $cluster.endpoint -or -not $cluster.certificateAuthority.data) { throw 'Wrong/incomplete runtime cleanup cluster.' }
    $Context.cluster_endpoint=$cluster.endpoint
    $kube = @{apiVersion='v1';kind='Config';'current-context'='runtime-cleanup';clusters=@(@{name='target';cluster=@{server=$cluster.endpoint;'certificate-authority-data'=$cluster.certificateAuthority.data}});contexts=@(@{name='runtime-cleanup';context=@{cluster='target';user='operator'}});users=@(@{name='operator';user=@{exec=@{apiVersion='client.authentication.k8s.io/v1beta1';command='aws';args=@('eks','get-token','--cluster-name','worker-ants-dev','--region','ap-northeast-2');interactiveMode='Never'}}})}
    $request = @{mode=$Mode;context=$Context;kubeconfig=$kube;plan=$Plan}
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json $request -Depth 40 -Compress)))
    $source = Get-Content -LiteralPath (Join-Path $Root 'scripts/base_runtime_cleanup.py') -Raw
    # Raw DEFLATE keeps the entire ownership inventory within SSM's bounded payload.
    $buffer=[IO.MemoryStream]::new()
    $compressor=[IO.Compression.DeflateStream]::new($buffer,[IO.Compression.CompressionMode]::Compress,$true)
    $bytes=[Text.Encoding]::UTF8.GetBytes($source)
    $compressor.Write($bytes,0,$bytes.Length);$compressor.Dispose()
    $compressed=[Convert]::ToBase64String($buffer.ToArray());$buffer.Dispose()
    $command = "python3 - <<'BASE_RUNTIME_EOF'`nREQUEST_BASE64='$encoded'`nimport base64,zlib`nexec(compile(zlib.decompress(base64.b64decode('$compressed'),-15),'base_runtime_cleanup.py','exec'))`nBASE_RUNTIME_EOF"
    if ([Text.Encoding]::UTF8.GetByteCount($command) -gt 60000) { throw 'Runtime inventory exceeds the bounded SSM request size; inspect scope before retrying.' }
    $path = Join-Path $runDirectory "runtime-$Mode-parameters.json"
    [IO.File]::WriteAllText($path,(ConvertTo-Json @{commands=@($command);executionTimeout=@('3600')} -Depth 5 -Compress),[Text.UTF8Encoding]::new($false))
    $sent = Invoke-DestroyAws @('ssm','send-command','--document-name','AWS-RunShellScript','--instance-ids',$bastions[0],'--parameters',"file://$path",'--timeout-seconds','60')
    if (-not $sent.Command.CommandId) { throw 'SSM runtime cleanup did not return a command ID.' }
    $deadline = [DateTime]::UtcNow.AddSeconds($(if ($Mode -eq 'preview') { 180 } else { 3650 }))
    do {
        $status = Invoke-DestroyAws @('ssm','list-command-invocations','--command-id',$sent.Command.CommandId,'--details')
        $invocations = @(Get-DestroyList $status 'CommandInvocations')
        if ($invocations.Count -eq 1 -and $invocations[0].Status -notin @('Pending','InProgress','Delayed')) {
            $detail = Invoke-DestroyAws @('ssm','get-command-invocation','--command-id',$sent.Command.CommandId,'--instance-id',$bastions[0])
            $result = ConvertFrom-DestroyJson $detail.StandardOutputContent 'Runtime cleanup result'
            if ($invocations[0].Status -ne 'Success' -or $result.status -eq 'error') { throw "Runtime cleanup failed: $($result.error). Base Terraform deletion was not started; partial runtime cleanup may need a fresh retry." }
            return $result
        }
        if ([DateTime]::UtcNow -ge $deadline) { throw "Runtime cleanup timed out (SSM $($sent.Command.CommandId)). Do not start another destroy until this command finishes; base deletion was not started." }
        Start-Sleep -Seconds 3
    } while ($true)
}

function Get-BaseRuntimeCleanupPlan($States, [switch]$Preview) {
    $context = Get-BaseCleanupContext $States -Preview:$Preview
    if ($null -eq $context) { return $null }
    $result = Invoke-BaseCleanupWorker $States $context 'preview' $null
    if ($result.plan.version -ne 1 -or $result.plan.account -cne '123456789012' -or $result.plan.vpc -cne $context.vpc) { throw 'Invalid runtime cleanup plan.' }
    if (@($context.helm).Count -and @($result.plan.helm | Where-Object {$_.name -ceq 'external-dns'}).Count -ne 1) { throw 'ExternalDNS was not checked from the bastion; deletion blocked.' }
    $objectCount=0
    foreach ($property in $result.plan.objects.PSObject.Properties) { $objectCount+=@($property.Value).Count }
    if (-not $objectCount -and -not @($result.plan.helm | Where-Object {$_}).Count -and -not @($result.plan.volumes).Count -and -not @($result.plan.instances).Count -and -not @($result.plan.load_balancers).Count -and -not @($result.plan.groups).Count) { return $null }
    Write-Host ("AUTO CLEANUP REVIEW: {0} app(s), {1} PVC(s), {2} data EBS, {3} Karpenter instance(s), {4} load balancer(s). DB, S3 and ECR excluded." -f @($result.plan.objects.'applications.argoproj.io').Count,@($result.plan.objects.pvc).Count,@($result.plan.volumes).Count,@($result.plan.instances).Count,@($result.plan.load_balancers).Count)
    foreach ($volume in @($result.plan.volumes)) { Write-Host "DATA WILL BE DELETED after confirmation: $($volume.id) $($volume.namespace)/$($volume.claim)" }
    return $result.plan
}

function Assert-BaseDbDetached([string]$Vpc) {
    foreach ($db in @(Get-DestroyList (Invoke-DestroyAws @('rds','describe-db-instances')) 'DBInstances')) {
        if (-not $db.DBSubnetGroup.VpcId -or $db.DBSubnetGroup.VpcId -ceq $Vpc) { throw 'DB still uses the selected VPC, or its identity is incomplete. DB cleanup remains manual; no further cleanup.' }
    }
}

function Invoke-BaseCleanupAwsWrite([string[]]$Arguments) {
    if (($Arguments[0]+'/'+$Arguments[1]) -notin @('ec2/delete-volume','ec2/delete-network-interface','ec2/delete-security-group','ec2/revoke-security-group-ingress','ec2/revoke-security-group-egress')) { throw 'Out-of-scope AWS cleanup write.' }
    $null = @(& aws @Arguments --profile $env:AWS_PROFILE --region ap-northeast-2 --no-cli-pager --output json)
    if ($LASTEXITCODE -ne 0) { throw "AWS cleanup $($Arguments[1]) failed; remaining deletion stopped. No force cleanup was attempted." }
}

function Invoke-BaseRuntimeCleanup($States, $Plan) {
    $context = Get-BaseCleanupContext $States
    if ($null -eq $context) { throw 'Runtime selection changed; rerun to review fresh cleanup targets.' }
    Assert-BaseDbDetached $Plan.vpc
    $result = Invoke-BaseCleanupWorker $States $context 'apply' $Plan
    if ($result.status -cne 'runtime_cleaned') { throw 'Runtime cleanup was not confirmed; no base Terraform deletion.' }
    if (@($Plan.helm | Where-Object {$_}).Count -and ($result.helm_absent -join ',') -cne 'external-dns') { throw 'ExternalDNS absence was not confirmed; state and base remain unchanged.' }
    # Controllers own ALB ENIs and dynamic node/root-disk deletion. Never force it.
    for ($attempt=0; $attempt -lt 120; $attempt++) {
        $lbs = @(Get-DestroyList (Invoke-DestroyAws @('elbv2','describe-load-balancers')) 'LoadBalancers' | Where-Object { $_.VpcId -ceq $Plan.vpc })
        $reservations = @(Get-DestroyList (Invoke-DestroyAws @('ec2','describe-instances','--filters',"Name=vpc-id,Values=$($Plan.vpc)")) 'Reservations')
        $nodes = @($reservations | ForEach-Object { Get-DestroyList $_ 'Instances' } | Where-Object { $_.InstanceId -in $Plan.instances -and $_.State.Name -ne 'terminated' })
        if (-not $lbs.Count -and -not $nodes.Count) { break }
        if ($attempt -eq 119) { throw 'ALB/Karpenter AWS cleanup is incomplete; no Terraform deletion and no force ENI/root-disk deletion.' }
        Start-Sleep -Seconds 5
    }
    foreach ($volume in @($Plan.volumes)) {
        for ($attempt=0; $attempt -lt 120; $attempt++) {
            $current = @(Get-DestroyList (Invoke-DestroyAws @('ec2','describe-volumes','--filters',"Name=volume-id,Values=$($volume.id)")) 'Volumes')
            if (-not $current.Count) { break } # CSI Delete policy already removed it.
            if ($current.Count -ne 1) { throw 'Ambiguous cleanup volume response.' }
            $disk=$current[0]; $t=Get-DestroyTags $disk
            if ($disk.VolumeId -cne $volume.id -or $disk.Size -ne $volume.size -or $disk.AvailabilityZone -cne $volume.az -or ([DateTimeOffset]$disk.CreateTime) -ne ([DateTimeOffset]$volume.created) -or $t.KubernetesCluster -cne 'worker-ants-dev' -or $t.'ebs.csi.aws.com/cluster-name' -cne 'worker-ants-dev' -or $t.'kubernetes.io/cluster/worker-ants-dev' -cne 'owned' -or $t.'kubernetes.io/created-for/pvc/namespace' -cne $volume.namespace -or $t.'kubernetes.io/created-for/pvc/name' -cne $volume.claim -or $t.'kubernetes.io/created-for/pv/name' -cne $volume.pv -or $t.CSIVolumeName -cne $volume.pv) { throw 'PVC data EBS identity changed; deletion stopped.' }
            $attachments=@(Get-DestroyList $disk 'Attachments')
            if ($disk.State -ceq 'available' -and -not $attachments.Count) {
                Assert-BaseDbDetached $Plan.vpc
                Invoke-BaseCleanupAwsWrite @('ec2','delete-volume','--volume-id',$volume.id)
            } elseif ($disk.State -notin @('available','in-use','deleting')) { throw 'Unexpected EBS cleanup state.' }
            if ($attempt -eq 119) { throw 'PVC disk detach/deletion timed out; no force detach and no Terraform deletion.' }
            Start-Sleep -Seconds 5
        }
    }
    $approved=@($Plan.groups | ForEach-Object { $_.id })
    if ($approved.Count) {
        $groups=@(Get-DestroyList (Invoke-DestroyAws @('ec2','describe-security-groups')) 'SecurityGroups')
        $remaining=@($groups | Where-Object { $_.GroupId -in $approved })
        $allowedOwners=@($context.owned_groups)+$approved
        foreach ($group in $remaining) {
            $t=Get-DestroyTags $group
            $reviewed=@($Plan.groups | Where-Object { $_.id -ceq $group.GroupId })
            if ($reviewed.Count -ne 1 -or $group.VpcId -cne $Plan.vpc -or $group.OwnerId -cne '123456789012' -or $group.GroupName -cne $reviewed[0].name -or $t.'elbv2.k8s.aws/cluster' -cne 'worker-ants-dev') { throw 'Controller security group identity changed.' }
        }
        foreach ($owner in @($groups | Where-Object { $_.GroupId -in $allowedOwners })) {
            $rules=@(Get-DestroyList (Invoke-DestroyAws @('ec2','describe-security-group-rules','--filters',"Name=group-id,Values=$($owner.GroupId)")) 'SecurityGroupRules')
            foreach ($rule in @($rules | Where-Object { $_.ReferencedGroupInfo.GroupId -in $approved })) {
                if ($rule.GroupId -cne $owner.GroupId -or -not $rule.SecurityGroupRuleId -or $owner.VpcId -cne $Plan.vpc) { throw 'Invalid controller rule identity.' }
                if ($owner.GroupId -notin $approved -and $rule.Description -cnotin @('elbv2.k8s.aws/targetGroupBinding=shared','elbv2.k8s.aws/targetGroupBinding=resource')) { throw 'Unproven controller security group rule; leave the rule and inspect its owner.' }
                Assert-BaseDbDetached $Plan.vpc
                $verb=if ($rule.IsEgress) { 'revoke-security-group-egress' } else { 'revoke-security-group-ingress' }
                Invoke-BaseCleanupAwsWrite @('ec2',$verb,'--group-id',$owner.GroupId,'--security-group-rule-ids',$rule.SecurityGroupRuleId)
            }
        }
        foreach ($group in $remaining) {
            Assert-BaseDbDetached $Plan.vpc
            for ($attempt=0; $attempt -lt 120; $attempt++) {
                $interfaces=@(Get-DestroyList (Invoke-DestroyAws @('ec2','describe-network-interfaces','--filters',"Name=group-id,Values=$($group.GroupId)")) 'NetworkInterfaces')
                if (-not $interfaces.Count) { break }
                if ($attempt -eq 119) { throw 'Controller ENIs still use the security group; no force detach or base deletion.' }
                Start-Sleep -Seconds 5
            }
            Invoke-BaseCleanupAwsWrite @('ec2','delete-security-group','--group-id',$group.GroupId)
        }
    }
    Write-Host 'Runtime cleanup completed; strict AWS/Kubernetes dependencies will be checked again before base deletion.'
}
