[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$source = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$global:SafeDestroyTest_source=$source
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('safe-destroy-' + [guid]::NewGuid().ToString('N'))
$savedLocation = (Get-Location).Path
$originalLocation = $fixture
$failures = [Collections.Generic.List[string]]::new()
$passes = 0
. (Join-Path $PSScriptRoot 'runtime-cleanup-fixtures.ps1')
$testEnvironment=@{}
foreach($name in @('TF_CLI_ARGS','AWS_ACCESS_KEY_ID','TF_WORKSPACE','AWS_PROFILE','AWS_CONFIG_FILE','AWS_SHARED_CREDENTIALS_FILE','AWS_SESSION_TOKEN')){$testEnvironment[$name]=[Environment]::GetEnvironmentVariable($name,'Process')}
New-Item -ItemType Directory -Path (Join-Path $fixture 'scripts') -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $source 'destroy-all.ps1') -Destination $fixture
$helper=Join-Path $source 'scripts/Safe-Destroy.ps1'
if(Test-Path -LiteralPath $helper){Copy-Item -LiteralPath $helper -Destination (Join-Path $fixture 'scripts')}
Copy-Item -LiteralPath (Join-Path $source 'scripts/Export-TeamCredentials.ps1') -Destination (Join-Path $fixture 'scripts')
Copy-Item -LiteralPath (Join-Path $source 'scripts/Base-RuntimeCleanup.ps1') -Destination (Join-Path $fixture 'scripts')
Copy-Item -LiteralPath (Join-Path $source 'scripts/base_runtime_cleanup.py') -Destination (Join-Path $fixture 'scripts')
foreach($stack in @('07-management','02-eks','01-network')){
    $path=Join-Path $fixture "stacks/$stack"
    New-Item -ItemType Directory -Path $path -Force | Out-Null
    "bucket = `"worker-ants-dev-123456789012-tfstate`"`nkey = `"stacks/$stack/terraform.tfstate`"`nregion = `"ap-northeast-2`"`nencrypt = true`nuse_lockfile = true" | Set-Content -LiteralPath (Join-Path $path 'backend.hcl')
}
Copy-Item -LiteralPath (Join-Path $source 'stacks/02-eks/.terraform.lock.hcl') -Destination (Join-Path $fixture 'stacks/02-eks')
function New-StateResource($type,$name,$attributes){return @{mode='managed';type=$type;name=$name;instances=@(@{attributes=$attributes})}}
function Start-Sleep {} # All cloud transitions are simulated, including bounded CNI waits.
function Reset-Fixture($scenario){
    Reset-RuntimeFixture
    $global:SafeDestroyTest_scenario=$scenario
    $global:SafeDestroyTest_profiles=@('test-profile')
    $global:SafeDestroyTest_selectedProfile='test-profile'
    $global:SafeDestroyTest_calls=[Collections.Generic.List[string]]::new()
    $global:SafeDestroyTest_answer='DELETE'
    $global:SafeDestroyTest_promptCount=0
    $global:SafeDestroyTest_inventoryReads=0
    $global:SafeDestroyTest_dbStateReads=0
    $global:SafeDestroyTest_kubeReads=0
    $global:SafeDestroyTest_runtimePreview=$false
    $global:SafeDestroyTest_states=@{
        '01-network'=@{version=4;resources=@((New-StateResource 'aws_vpc' 'this' @{id='vpc-123abc';tags=@{Name='worker-ants-dev'};tags_all=@{Name='worker-ants-dev';Project='worker-ants';Environment='dev'}}),(New-StateResource 'aws_eip' 'nat' @{id='eipalloc-123abc'}))}
        '02-eks'=@{version=4;resources=@((New-StateResource 'aws_eks_cluster' 'this' @{id='worker-ants-dev';name='worker-ants-dev';arn='arn:aws:eks:ap-northeast-2:123456789012:cluster/worker-ants-dev';vpc_config=@(@{cluster_security_group_id='sg-123abc'})}),(New-StateResource 'aws_eks_node_group' 'this' @{id='worker-ants-dev:system-a';node_group_name='system-a'}))}
        '07-management'=@{version=4;resources=@((New-StateResource 'aws_instance' 'management' @{id='i-123abc'}))}
        '08-postgresql-rds'=@{version=4;resources=@()}
    }
    foreach($stack in $global:SafeDestroyTest_states.Keys){$global:SafeDestroyTest_states[$stack].lineage="test-$stack";$global:SafeDestroyTest_states[$stack].serial=1}
    if($scenario -like 'auto-helm-*'){
        $global:SafeDestroyTest_states['02-eks'].resources+=New-StateResource 'helm_release' 'external_dns' @{id='external-dns';name='external-dns';namespace='kube-system';chart='external-dns';repository='https://kubernetes-sigs.github.io/external-dns';version='1.23.0';disable_webhooks=$false;values=@('fixture-sensitive-value')}
        $global:SafeDestroyTest_states['02-eks'].outputs=@{handoff=@{type=@('object',@{subnets=@('tuple',@('string','string'))});value=@{subnets=@('a','c')};sensitive=$false}}
    }
    if($scenario -eq 'db-state-only'){$global:SafeDestroyTest_states['08-postgresql-rds'].resources=@((New-StateResource 'aws_security_group' 'db' @{id='sg-db'}))}
    if($scenario -like 'db-state-*' -and $scenario -ne 'db-state-only'){
        $global:SafeDestroyTest_states['08-postgresql-rds'].resources=@((New-StateResource 'aws_db_instance' 'this' @{id='db-stale'}),(New-StateResource 'aws_db_parameter_group' 'this' @{id='keep-db-parameter-group'}),(New-StateResource 'aws_cloudwatch_log_group' 'this' @{id='keep-db-log'}))
        if($scenario -eq 'db-state-unreadable'){$global:SafeDestroyTest_states['08-postgresql-rds']=@{version=0;contents='manually owned'}}
        if($scenario -eq 'db-state-storage'){$global:SafeDestroyTest_states['08-postgresql-rds'].resources+=@((New-StateResource 'aws_s3_bucket' 'backup' @{id='keep-backups'}),(New-StateResource 'aws_ecr_repository' 'images' @{id='keep-images'}))}
    }
    if($scenario -in @('db-state-empty-base','empty-no-rds-read')){foreach($base in @('01-network','02-eks','07-management')){$global:SafeDestroyTest_states[$base].resources=@()}}
    if($scenario -in @('missing-db-state','missing-db-state-race')){$global:SafeDestroyTest_states.Remove('08-postgresql-rds')}
    if($scenario -eq 'empty') {foreach($stack in @($global:SafeDestroyTest_states.Keys)){$global:SafeDestroyTest_states[$stack].resources=@()}}
    if($scenario -in @('resume','storage-resume')){$global:SafeDestroyTest_states['07-management'].resources=@()}
    if($scenario -eq 'wrong-vpc'){$global:SafeDestroyTest_states['01-network'].resources[0].instances[0].attributes.tags_all.Project='other'}
    if($scenario -eq 'owned-inventory'){
        $global:SafeDestroyTest_states['01-network'].resources+=@((New-StateResource 'aws_nat_gateway' 'this' @{id='nat-owned'}),(New-StateResource 'aws_vpc_endpoint' 's3' @{id='vpce-owned'}))
        $global:SafeDestroyTest_states['02-eks'].resources+=@((New-StateResource 'aws_elasticache_cluster' 'redis' @{id='worker-ants-dev-redis';cluster_id='worker-ants-dev-redis'}))
    }
}
function Get-TestKubernetesItems {
    $global:SafeDestroyTest_kubeReads++
    $case=$global:SafeDestroyTest_scenario
    $items=@()
    if($case -eq 'unbound-pvc'){$items+=@{kind='PersistentVolumeClaim';metadata=@{namespace='kafka';name='pending-data'}}}
    if($case -in @('retained-pvc-pv','storage-preview','storage-resume','storage-ingress','storage-race-ingress')){
        foreach($name in @('data-my-kafka-cluster-dual-role-0','data-my-kafka-cluster-dual-role-1','data-my-kafka-cluster-dual-role-2')){
            $items+=@{kind='PersistentVolumeClaim';metadata=@{namespace='kafka';name=$name}}
        }
        $items+=@{kind='PersistentVolumeClaim';metadata=@{namespace='monitoring';name='storage-loki-0'}}
        foreach($name in @('pvc-kafka-0','pvc-kafka-1','pvc-kafka-2','pvc-loki-0')){$items+=@{kind='PersistentVolume';metadata=@{name=$name}}}
    }
    if($case -in @('kube-ingress','storage-ingress') -or ($case -eq 'storage-race-ingress' -and $global:SafeDestroyTest_kubeReads -gt 1)){
        $items+=@{kind='Ingress';metadata=@{namespace='backend';name='shared-ingress'}}
    }
    if($case -eq 'kube-lb-service'){$items+=@{kind='Service';metadata=@{namespace='istio';name='gateway'};spec=@{type='LoadBalancer'}}}
    if($case -eq 'kube-unknown'){$items+=@{kind='UnexpectedResource';metadata=@{namespace='default';name='unknown'}}}
    return $items
}
function aws {
    $global:LASTEXITCODE=0
    $service=$args[0]; $op=$args[1]
    if("$service/$op" -eq 'configure/list-profiles'){
        $global:SafeDestroyTest_calls.Add('aws/configure/list-profiles')
        if($global:SafeDestroyTest_scenario -eq 'profile-list-failed'){$global:LASTEXITCODE=254;return}
        if($global:SafeDestroyTest_scenario -eq 'profile-custom-paths'){
            foreach($name in @('AWS_CONFIG_FILE','AWS_SHARED_CREDENTIALS_FILE')){
                if([Environment]::GetEnvironmentVariable($name,'Process') -cne $global:SafeDestroyTest_expectedEnvironment[$name]){throw "Profile discovery lost custom config: $name"}
            }
        }
        return $global:SafeDestroyTest_profiles
    }
    if($args -notcontains 'ap-northeast-2' -or $args -notcontains '--profile'){throw 'Missing explicit AWS scope'}
    $selected=$args[[array]::IndexOf($args,'--profile')+1]
    $expected=if($env:AWS_PROFILE -eq 'safe-destroy'){'safe-destroy'}else{$global:SafeDestroyTest_selectedProfile}
    if($selected -cne $expected){throw "Unexpected selected profile: $selected (expected $expected)"}
    $global:SafeDestroyTest_calls.Add("aws/$service/$op")
    if($global:SafeDestroyTest_scenario -like 'auto-*'){
        $reply=Get-RuntimeFixtureAws $service $op @($args)
        if($reply.Handled){return $reply.Output}
    }
    switch("$service/$op"){
        'sts/get-caller-identity' {
            if($global:SafeDestroyTest_scenario -eq 'profile-expired'){$global:LASTEXITCODE=254;return}
            if($global:SafeDestroyTest_scenario -like 'env-*' -and $env:AWS_PROFILE -eq 'test-profile'){
                # AWS CLI treats absent and empty config paths differently; test real process values.
                foreach($name in @('AWS_CONFIG_FILE','AWS_SHARED_CREDENTIALS_FILE')){
                    $actual=[Environment]::GetEnvironmentVariable($name,'Process')
                    $expected=$global:SafeDestroyTest_expectedEnvironment[$name]
                    if($expected){if($actual -cne $expected){throw "Changed explicit config path: $name"}}
                    elseif($null -ne $actual){throw "Empty config path reached AWS CLI: $name"}
                }
                if($null -ne [Environment]::GetEnvironmentVariable('AWS_ACCESS_KEY_ID','Process')){throw 'Static credentials were not removed from process environment'}
            }
            return (@{Account=$(if($global:SafeDestroyTest_scenario -in @('wrong-account','profile-wrong-account')){'000000000000'}else{'123456789012'})} | ConvertTo-Json -Compress)
        }
        's3/cp' {
            if($args[3] -ne '-' -or $args[2] -notmatch '^s3://worker-ants-dev-123456789012-tfstate/stacks/(01-network|02-eks|07-management|08-postgresql-rds)/terraform.tfstate$'){throw 'Unexpected S3 operation in test'}
            $stack=$Matches[1]
            if($stack -eq '08-postgresql-rds'){$global:SafeDestroyTest_dbStateReads++;if($global:SafeDestroyTest_scenario -eq 'db-state-unreadable'){throw 'DB state is manually owned and unreadable'}}
            if($global:SafeDestroyTest_scenario -eq 'state-read-failed'){$global:LASTEXITCODE=1;return ''}
            return ($global:SafeDestroyTest_states[$stack] | ConvertTo-Json -Depth 15 -Compress)
        }
        's3api/list-objects-v2' {return (@{Contents=@($global:SafeDestroyTest_states.Keys | ForEach-Object {@{Key="stacks/$_/terraform.tfstate"}})} | ConvertTo-Json -Depth 5 -Compress)}
        'rds/describe-db-instances' {
            $global:SafeDestroyTest_inventoryReads++
            if($global:SafeDestroyTest_scenario -in @('inventory-denied','env-failure')){$global:LASTEXITCODE=254;return ''}
            if($global:SafeDestroyTest_scenario -eq 'inventory-malformed'){return '{}'}
            if($global:SafeDestroyTest_scenario -eq 'empty-no-rds-read'){throw 'No VPC selected; RDS lookup is unnecessary'}
            $db=@()
            if($global:SafeDestroyTest_scenario -in @('db-live','auto-db-live','auto-db-preview') -or ($global:SafeDestroyTest_scenario -eq 'race' -and $global:SafeDestroyTest_inventoryReads -gt 1)){$db=@(@{DBInstanceIdentifier='worker-ants-dev-postgresql';DBSubnetGroup=@{VpcId='vpc-123abc'}})}
            if($global:SafeDestroyTest_scenario -eq 'db-connected-other-name'){$db=@(@{DBInstanceIdentifier='another-project';DBSubnetGroup=@{VpcId='vpc-123abc'}})}
            if($global:SafeDestroyTest_scenario -eq 'db-outside-vpc'){$db=@(@{DBInstanceIdentifier='worker-ants-dev-postgresql';DBSubnetGroup=@{VpcId='vpc-other'}})}
            if($global:SafeDestroyTest_scenario -eq 'rds-vpc-missing'){$db=@(@{DBInstanceIdentifier='worker-ants-dev-postgresql'})}
            return (@{DBInstances=$db} | ConvertTo-Json -Depth 5 -Compress)
        }
        'ec2/describe-instances' {
            $instances=@()
            if($global:SafeDestroyTest_states['07-management'].resources.Count){$instances+=@{InstanceId='i-123abc';RootDeviceName='/dev/xvda';State=@{Name='running'};Tags=@();BlockDeviceMappings=@(@{DeviceName='/dev/xvda';Ebs=@{VolumeId='vol-root';DeleteOnTermination=$true}})}}
            if($global:SafeDestroyTest_scenario -eq 'owned-inventory'){
                $instances+=@{InstanceId='i-node';RootDeviceName='/dev/xvda';State=@{Name='running'};Tags=@(@{Key='eks:nodegroup-name';Value='system-a'},@{Key='eks:cluster-name';Value='worker-ants-dev'});BlockDeviceMappings=@(@{DeviceName='/dev/xvda';Ebs=@{VolumeId='vol-node-root';DeleteOnTermination=$true}})}
            }
            if($global:SafeDestroyTest_scenario -eq 'karpenter'){$instances+=@{InstanceId='i-dynamic';State=@{Name='running'};Tags=@(@{Key='karpenter.sh/nodepool';Value='default'});BlockDeviceMappings=@()}}
            if($global:SafeDestroyTest_scenario -like 'root-*'){
                $owned=$global:SafeDestroyTest_scenario -eq 'root-owned-retained'
                $tags=if($owned){@(@{Key='eks:nodegroup-name';Value='system-a'},@{Key='eks:cluster-name';Value='worker-ants-dev'})}else{@(@{Key='karpenter.sh/nodepool';Value='default'})}
                $rootName=if($global:SafeDestroyTest_scenario -eq 'root-mapping-missing'){$null}else{'/dev/xvda'}
                $instances+=@{InstanceId='i-dynamic';RootDeviceName=$rootName;State=@{Name='running'};Tags=$tags;BlockDeviceMappings=@(@{DeviceName=$rootName;Ebs=@{VolumeId='vol-dynamic-root';DeleteOnTermination=($global:SafeDestroyTest_scenario -notin @('root-retained','root-owned-retained'))}},@{DeviceName='/dev/sdf';Ebs=@{VolumeId='vol-dynamic-data';DeleteOnTermination=$false}})}
            }
            return (@{Reservations=@(@{Instances=$instances})} | ConvertTo-Json -Depth 10 -Compress)
        }
        'ec2/describe-volumes' {
            $volumes=@()
            if($global:SafeDestroyTest_scenario -eq 'pvc'){$volumes=@(@{VolumeId='vol-data';Size=10;State='in-use';Tags=@(@{Key='KubernetesCluster';Value='worker-ants-dev'},@{Key='kubernetes.io/created-for/pvc/name';Value='data-kafka-0'});Attachments=@(@{InstanceId='i-123abc'})})}
            if($global:SafeDestroyTest_scenario -in @('detached-project-volume','retained-pvc-pv','storage-preview','storage-resume')){$volumes=@(@{VolumeId='vol-retained';State='available';Tags=@(@{Key='KubernetesCluster';Value='worker-ants-dev'});Attachments=@()})}
            if($global:SafeDestroyTest_scenario -eq 'other-vpc-project-volume'){$volumes=@(@{VolumeId='vol-retained';State='in-use';Tags=@(@{Key='KubernetesCluster';Value='worker-ants-dev'});Attachments=@(@{InstanceId='i-other-vpc'})})}
            if($global:SafeDestroyTest_scenario -eq 'volume-attachment-missing'){$volumes=@(@{VolumeId='vol-incomplete';State='in-use';Tags=@(@{Key='KubernetesCluster';Value='worker-ants-dev'})})}
            if($global:SafeDestroyTest_scenario -eq 'volume-attachment-no-instance'){$volumes=@(@{VolumeId='vol-incomplete';State='in-use';Tags=@(@{Key='KubernetesCluster';Value='worker-ants-dev'});Attachments=@(@{State='attached';Device='/dev/sdf'})})}
            if($global:SafeDestroyTest_scenario -eq 'volume-in-use-empty'){$volumes=@(@{VolumeId='vol-incomplete';State='in-use';Tags=@(@{Key='KubernetesCluster';Value='worker-ants-dev'});Attachments=@()})}
            if($global:SafeDestroyTest_scenario -eq 'foreign-volume'){$volumes=@(@{VolumeId='vol-other';Size=10;State='available';Tags=@(@{Key='KubernetesCluster';Value='other-project'});Attachments=@()})}
            if($global:SafeDestroyTest_scenario -eq 'owned-inventory'){$volumes=@(@{VolumeId='vol-node-root';Tags=@(@{Key='Project';Value='worker-ants'},@{Key='Environment';Value='dev'});Attachments=@(@{InstanceId='i-node'})})}
            if($global:SafeDestroyTest_scenario -like 'root-*'){
                $volumes=@(@{VolumeId='vol-dynamic-root';State='in-use';Tags=@();Attachments=@(@{InstanceId='i-dynamic'})},@{VolumeId='vol-dynamic-data';State='in-use';Tags=@(@{Key='kubernetes.io/created-for/pvc/name';Value='data-kafka-0'});Attachments=@(@{InstanceId='i-dynamic'})})
            }
            return (@{Volumes=$volumes} | ConvertTo-Json -Depth 8 -Compress)
        }
        'elbv2/describe-load-balancers' {
            $lb=@();if($global:SafeDestroyTest_scenario -eq 'alb'){$lb=@(@{VpcId='vpc-123abc';LoadBalancerName='shared-alb'})}
            return (@{LoadBalancers=$lb} | ConvertTo-Json -Depth 5 -Compress)
        }
        'ec2/describe-security-groups' {
            $groups=@();if($global:SafeDestroyTest_scenario -eq 'external-sg'){$groups=@(@{GroupId='sg-db';GroupName='postgresql';IpPermissions=@(@{UserIdGroupPairs=@(@{GroupId='sg-123abc'})})})}
            if($global:SafeDestroyTest_scenario -eq 'db-sg-connected'){$groups+=@{GroupId='sg-db000001';GroupName='worker-ants-dev-postgresql';VpcId='vpc-123abc';IpPermissions=@(@{UserIdGroupPairs=@(@{GroupId='sg-123abc'})})}}
            if($global:SafeDestroyTest_scenario -eq 'db-sg-outside-vpc'){$groups+=@{GroupId='sg-other';GroupName='worker-ants-dev-postgresql';VpcId='vpc-other';IpPermissions=@()}}
            return (@{SecurityGroups=$groups} | ConvertTo-Json -Depth 8 -Compress)
        }
        'ec2/describe-network-interfaces' {
            if($global:SafeDestroyTest_scenario -eq 'eni'){return '{"NetworkInterfaces":[{"NetworkInterfaceId":"eni-external","Description":"RDSNetworkInterface"}]}'}
            if($global:SafeDestroyTest_scenario -eq 'owned-inventory'){return '{"NetworkInterfaces":[{"Description":"Amazon EKS worker-ants-dev"},{"Description":"Interface for NAT Gateway nat-owned"},{"Description":"ElastiCache worker-ants-dev-redis"},{"Description":"aws-K8S-i-node"},{"Attachment":{"InstanceId":"i-node"}}]}'}
            return '{"NetworkInterfaces":[]}'
        }
        'ec2/describe-vpc-endpoints' {
            if($global:SafeDestroyTest_scenario -eq 'endpoint'){return '{"VpcEndpoints":[{"VpcEndpointId":"vpce-external"}]}'}
            if($global:SafeDestroyTest_scenario -eq 'owned-inventory'){return '{"VpcEndpoints":[{"VpcEndpointId":"vpce-owned"}]}'}
            return '{"VpcEndpoints":[]}'
        }
        'ec2/describe-vpcs' {
            $vpcs=@();if($global:SafeDestroyTest_states['01-network'].resources.Count -or $global:SafeDestroyTest_scenario -eq 'residual'){$vpcs=@(@{VpcId='vpc-123abc'})}
            return (@{Vpcs=$vpcs} | ConvertTo-Json -Depth 5 -Compress)
        }
        'ec2/describe-addresses' {return '{"Addresses":[]}'}
        'eks/describe-cluster' {return '{"cluster":{"arn":"arn:aws:eks:ap-northeast-2:123456789012:cluster/worker-ants-dev","endpoint":"https://eks.example.invalid","certificateAuthority":{"data":"ZmFrZQ=="},"resourcesVpcConfig":{"vpcId":"vpc-123abc"}}}'}
        'ssm/send-command' {
            $parameterPath=($args[[array]::IndexOf($args,'--parameters')+1] -replace '^file://','')
            $request=Get-Content -LiteralPath $parameterPath -Raw | ConvertFrom-Json
            $global:SafeDestroyTest_runtimePreview=$request.commands[0] -match "(?m)^REQUEST_BASE64="
            if($global:SafeDestroyTest_runtimePreview){
                if($global:SafeDestroyTest_scenario -eq 'ssm-denied'){$global:LASTEXITCODE=254;return ''}
                return '{"Command":{"CommandId":"test-runtime-preview"}}'
            }
            if($request.commands[0] -notmatch "'get','pvc,pv,ingress,services'" -or $request.commands[0] -match "'delete'|'patch'|'apply'"){throw 'Unsafe remote command'}
            if($global:SafeDestroyTest_scenario -eq 'ssm-denied'){$global:LASTEXITCODE=254;return ''}
            return '{"Command":{"CommandId":"test-readonly"}}'
        }
        'ssm/list-command-invocations' {
            if($global:SafeDestroyTest_scenario -eq 'ssm-failed'){return '{"CommandInvocations":[{"Status":"Failed"}]}'}
            if($global:SafeDestroyTest_runtimePreview){return '{"CommandInvocations":[{"Status":"Success"}]}'}
            $items=@(Get-TestKubernetesItems)
            $output=@{items=$items} | ConvertTo-Json -Depth 6 -Compress
            return (@{CommandInvocations=@(@{Status='Success';CommandPlugins=@(@{Output=$output})})} | ConvertTo-Json -Depth 6 -Compress)
        }
        'ssm/get-command-invocation' {
            $content=if($global:SafeDestroyTest_scenario -eq 'ssm-failed'){@{status='error';error='Bastion PVC check failed'}}else{@{plan=@{version=1;account='123456789012';vpc='vpc-123abc';objects=@{ingresses=@();services=@();pvc=@()};volumes=@();instances=@();load_balancers=@();groups=@()}}}
            return (@{StandardOutputContent=($content | ConvertTo-Json -Depth 10 -Compress)} | ConvertTo-Json -Depth 12 -Compress)
        }
        default {throw "Unexpected or mutating AWS command: $service $op"}
    }
}
function terraform {
    $global:LASTEXITCODE=0
    $stack=Split-Path -Leaf ($args[0] -replace '^-chdir=','')
    $verb=$args[1]
    if($args[0] -notlike '-chdir=*'){$stack=Split-Path -Leaf (Get-Location);$verb=$args[0]}
    $global:SafeDestroyTest_calls.Add("tf/$stack/$verb")
    if($stack -notin @('07-management','02-eks','01-network','helm-forget')){throw "Out-of-scope Terraform stack: $stack"}
    if($env:AWS_PROFILE -ne 'safe-destroy' -or $env:TF_WORKSPACE -ne 'default' -or $env:TF_CLI_ARGS -or $env:AWS_ACCESS_KEY_ID){throw 'Unsafe Terraform process environment'}
    $bridge=Get-Content -LiteralPath (Join-Path (Split-Path $env:AWS_CONFIG_FILE) 'credential-settings.json') -Raw | ConvertFrom-Json
    if($bridge.SourceProfile -cne $global:SafeDestroyTest_selectedProfile -or -not $bridge.SourceConfig -or $bridge.PSObject.Properties['AccessKeyId']){throw 'Unsafe credential bridge settings'}
    if($stack -eq 'helm-forget'){
        $eks=$global:SafeDestroyTest_states['02-eks']
        switch($verb){
            'init' {return}
            'workspace' {return 'default'}
            'state' {if($args[2] -cne 'pull'){throw 'Unsafe handoff mutation'};return ($eks | ConvertTo-Json -Depth 30 -Compress)}
            'plan' {if($args -notcontains '-refresh=false' -or $args -notcontains '-target=helm_release.external_dns' -or $args -contains '-destroy'){throw 'Unsafe forget plan'};if($global:SafeDestroyTest_scenario -eq 'auto-helm-plan-state-race'){$eks.serial++};'fixture' | Set-Content -LiteralPath (@($args | Where-Object {$_ -like '-out=*'})[0].Substring(5));return}
            'show' {return (@{resource_changes=@(@{mode='managed';type='helm_release';address='helm_release.external_dns';change=@{actions=@($(if($global:SafeDestroyTest_scenario -eq 'auto-helm-unsafe-forget'){'delete'}else{'forget'}));before=@{id='external-dns'}}})} | ConvertTo-Json -Depth 10 -Compress)}
            'apply' {
                if(-not $global:RuntimeMock_done){throw 'State forgotten before runtime uninstall'}
                $eks.resources=@($eks.resources | Where-Object type -ne 'helm_release');$eks.serial++
                if($global:SafeDestroyTest_scenario -eq 'auto-helm-output-drift'){$eks.outputs.handoff.value.subnets[0]='changed'}
                return
            }
            default {throw 'Unexpected Helm handoff command'}
        }
    }
    if($stack -eq '02-eks' -and $verb -eq 'plan' -and $global:SafeDestroyTest_scenario -like 'auto-helm-*'){
        $hasHelm=@($global:SafeDestroyTest_states['02-eks'].resources | Where-Object type -eq 'helm_release').Count -gt 0
        if($hasHelm -and $args -notcontains '-refresh=false'){throw 'Private Helm API was refreshed from the Windows PC'}
        if(-not $hasHelm -and $args -contains '-refresh=false'){throw 'Unrefreshed EKS preview reused after handoff'}
        if(-not $hasHelm -and $global:SafeDestroyTest_scenario -eq 'auto-helm-replan-failed'){$global:LASTEXITCODE=1;return}
    }
    if($verb -eq 'init' -and $global:SafeDestroyTest_scenario -eq 'init-failed'){$global:LASTEXITCODE=1;return}
    if($verb -eq 'plan' -and $global:SafeDestroyTest_scenario -eq 'plan-failed' -and $stack -eq '01-network'){$global:LASTEXITCODE=1;return}
    if($verb -eq 'apply' -and $global:SafeDestroyTest_scenario -eq 'apply-failed'){$global:LASTEXITCODE=1;return}
    switch($verb){
        'init' {return}
        'workspace' {if($global:SafeDestroyTest_scenario -eq 'workspace'){return 'other'};return 'default'}
        'state' {if($args[2] -ne 'pull'){throw 'Unexpected state mutation'};return ($global:SafeDestroyTest_states[$stack] | ConvertTo-Json -Depth 15 -Compress)}
        'plan' {
            if($args -notcontains '-destroy'){throw 'Not a destroy-only plan'}
            $out=@($args | Where-Object {$_ -like '-out=*'})[0].Substring(5)
            'test plan' | Set-Content -LiteralPath $out
            return
        }
        'show' {
            $changes=@($global:SafeDestroyTest_states[$stack].resources | ForEach-Object {@{mode='managed';type=$_.type;address="$($_.type).$($_.name)";change=@{actions=@('delete');before=$_.instances[0].attributes}}})
            $protected=@{
                'db-instance-plan'=@('aws_db_instance',@{id='db-protected'});
                'db-subnet-plan'=@('aws_db_subnet_group',@{id='worker-ants-dev-postgresql'});
                'db-parameter-plan'=@('aws_db_parameter_group',@{id='worker-ants-dev-postgresql17'});
                'db-log-plan'=@('aws_cloudwatch_log_group',@{id='/aws/rds/instance/worker-ants-dev-postgresql/postgresql';name='/aws/rds/instance/worker-ants-dev-postgresql/postgresql'});
                'db-sg-plan'=@('aws_security_group',@{id='sg-db000001';name='worker-ants-dev-postgresql'});
                'ecr-plan'=@('aws_ecr_repository',@{id='keep-images'})
            }
            if($protected.ContainsKey($global:SafeDestroyTest_scenario)){
                $entry=$protected[$global:SafeDestroyTest_scenario]
                $changes+=@{mode='managed';type=$entry[0];address=($entry[0]+'.protected');change=@{actions=@('delete');before=$entry[1]}}
            }
            if($global:SafeDestroyTest_scenario -eq 'protected-plan'){$changes+=@{mode='managed';type='aws_s3_bucket';address='aws_s3_bucket.backup';change=@{actions=@('delete');before=@{id='backups'}}}}
            if($global:SafeDestroyTest_scenario -eq 'replacement-plan'){$changes[0].change.actions=@('delete','create')}
            return (@{format_version='1.2';errored=$false;variables=@{account_id=@{value='123456789012'};project_name=@{value='worker-ants'};environment=@{value='dev'}};resource_changes=$changes} | ConvertTo-Json -Depth 15 -Compress)
        }
        'apply' {if($global:SafeDestroyTest_scenario -ne 'state-residual'){$global:SafeDestroyTest_states[$stack].resources=@()};return}
        'destroy' {return} # Old entry point is intercepted too; never a real deletion.
        default {throw "Unexpected Terraform invocation: $verb"}
    }
}
function Read-Host {
    $global:SafeDestroyTest_promptCount++
    if($global:SafeDestroyTest_scenario -eq 'state-race'){$global:SafeDestroyTest_states['02-eks'].serial++}
    if($global:SafeDestroyTest_scenario -eq 'db-state-changing'){$global:SafeDestroyTest_states['08-postgresql-rds'].serial++}
    if($global:SafeDestroyTest_scenario -eq 'missing-db-state-race'){$global:SafeDestroyTest_states['08-postgresql-rds']=@{version=4;lineage='new-db';serial=1;resources=@()}}
    return $global:SafeDestroyTest_answer
}
function kubectl {
    $global:LASTEXITCODE=0
    $global:SafeDestroyTest_calls.Add('kubectl/get')
    if($args -notcontains 'get' -or $args -contains 'delete' -or $args -contains 'patch' -or $args -contains 'apply'){throw 'Unsafe local Kubernetes command'}
    return (@{items=@(Get-TestKubernetesItems)} | ConvertTo-Json -Depth 6 -Compress)
}
function Check($condition,$message){if(-not $condition){throw $message}}
try{
    $originalLocation=Join-Path $fixture 'unrelated-caller'
    New-Item -ItemType Directory -Path $originalLocation | Out-Null
    Set-Location -LiteralPath $originalLocation
    $expectedErrors=@{
        'wrong-account'='Wrong AWS account'; 'wrong-vpc'='Unexpected VPC owner'; 'state-read-failed'='AWS s3 cp failed';
        'db-live'='DB: worker-ants-dev-postgresql';
        'pvc'='PVC/data EBS: vol-data'; 'alb'='Incomplete load balancer identity'; 'karpenter'='External EC2 / Karpenter node';
        'external-sg'='External security group'; 'inventory-denied'='AWS rds describe-db-instances failed';
        'inventory-malformed'="expected array 'DBInstances'"; 'plan-failed'='Terraform plan failed in 01-network';
        'init-failed'='Terraform init failed'; 'protected-plan'='Protected resource'; 'replacement-plan'='Unexpected plan action';
        'cancel'='Cancelled'; 'race'='DB: worker-ants-dev-postgresql'; 'apply-failed'='Terraform apply failed in 07-management';
        'residual'='Postcheck found a remaining VPC/EIP';
        'kube-ingress'='Ingress backend/shared-ingress'; 'kube-lb-service'='Service istio/gateway';
        'storage-ingress'='Ingress backend/shared-ingress'; 'storage-race-ingress'='Ingress backend/shared-ingress';
        'kube-unknown'='UnexpectedResource default/unknown';
        'ssm-denied'='AWS ssm send-command failed'; 'ssm-failed'='Bastion PVC check failed';
        'eni'='External network interface'; 'endpoint'='External VPC endpoint'; 'workspace'='Only the shared default workspace';
        'state-residual'='07-management still has managed resources'; 'conflicting-flags'='Choose -PlanOnly or -Apply';
        'state-race'='Shared state changed or has no revision in 02-eks';
        'env-failure'='AWS rds describe-db-instances failed';
        'root-karpenter'='Instance root EBS: vol-dynamic-root'; 'root-retained'='Instance root EBS: vol-dynamic-root';
        'root-owned-retained'='Instance root EBS: vol-dynamic-root'; 'root-mapping-missing'='PVC/data EBS: vol-dynamic-root'
        'profile-missing-explicit'='Selected AWS profile ''team-sydney'' was not found';
        'profile-missing-env'='Selected AWS profile ''team-sydney'' was not found';
        'profile-none'='No AWS CLI profiles were found';
        'profile-multiple'='Multiple AWS CLI profiles were found';
        'profile-list-failed'='AWS profile discovery failed';
        'profile-wrong-account'='Wrong AWS account';
        'profile-expired'='AWS sts get-caller-identity failed';
        'db-connected-other-name'='DB: another-project'; 'db-sg-connected'='External security group';
        'db-instance-plan'='Protected resource'; 'db-subnet-plan'='Protected resource'; 'db-parameter-plan'='Protected resource';
        'db-log-plan'='Protected resource'; 'db-sg-plan'='Protected resource'; 'ecr-plan'='Protected resource';
        'rds-vpc-missing'='RDS VPC identity is incomplete'; 'volume-attachment-missing'="expected array 'Attachments'";
        'auto-db-live'='DB: worker-ants-dev-postgresql';'auto-worker-failed'='Runtime cleanup failed';'auto-volume-changed'='PVC data EBS identity changed';'auto-cancel'='Cancelled';
        'auto-rule-unowned'='Unproven controller security group rule';
        'auto-helm-worker-failed'='Runtime cleanup failed';'auto-helm-unsafe-forget'='must ONLY forget';
        'auto-helm-output-drift'='handoff changed lineage/outputs';'auto-helm-replan-failed'='Terraform plan failed';'auto-helm-cancel'='Cancelled';
        'auto-cni-drift'='CNI identity changed since review';
        'auto-helm-plan-state-race'='Shared state changed or has no revision in 02-eks';
        'volume-attachment-no-instance'='EBS attachment identity is incomplete'; 'volume-in-use-empty'='In-use EBS has no attachment identity';
    }
    $profileSuccess=@('profile-default','profile-single','profile-env','profile-explicit','profile-custom-paths','profile-existing-name','profile-woojin-pc','profile-sugeun-pc')
    $dbSuccess=@('db-state-only','db-state-unreadable','db-state-storage','db-state-changing','db-state-empty-base','db-state-preview','db-state-default-profile','db-outside-vpc','db-sg-outside-vpc','missing-db-state','missing-db-state-race','detached-project-volume','other-vpc-project-volume','empty-no-rds-read')
    $dbSuccess+=@('auto-success','auto-preview','auto-sugeun-default','auto-woojin-profile','auto-kube-only')
    $dbSuccess+=@('auto-helm-success','auto-helm-preview')
    $dbSuccess+=@('auto-cni-success','auto-cni-preview','auto-db-preview')
    $storageSuccess=@('unbound-pvc','retained-pvc-pv','storage-preview','storage-resume')
    $cases=@($expectedErrors.Keys | Sort-Object)+@('success','preview','preview-false','empty','resume','foreign-volume','owned-inventory','env-defaults','env-paths','env-empty')+$profileSuccess+$dbSuccess+$storageSuccess
    foreach($case in $cases){
        Reset-Fixture $case
        if($case -eq 'cancel'){$global:SafeDestroyTest_answer='NO'}
        $options=@{Profile='test-profile'}
        if($case -eq 'db-state-preview'){$options.PlanOnly=$true}
        if($case -in @('auto-preview','auto-db-preview')){$options.PlanOnly=$true}
        if($case -eq 'auto-cni-preview'){$options.PlanOnly=$true}
        if($case -eq 'auto-cancel'){$global:SafeDestroyTest_answer='NO'}
        if($case -eq 'auto-helm-cancel'){$global:SafeDestroyTest_answer='NO'}
        if($case -eq 'auto-helm-preview'){$options.PlanOnly=$true}
        if($case -eq 'preview'){$options.PlanOnly=$true}
        if($case -eq 'storage-preview'){$options.PlanOnly=$true}
        if($case -eq 'preview-false'){$options.Apply=$false}
        if($case -like 'env-*'){$options.PlanOnly=$true}
        if($case -eq 'conflicting-flags'){$options.PlanOnly=$true;$options.Apply=$true}
        $env:TF_CLI_ARGS='-target=do-not-use';$env:AWS_ACCESS_KEY_ID='test-not-a-real-key';$env:TF_WORKSPACE='other';$env:AWS_PROFILE='original-profile'
        Remove-Item Env:AWS_CONFIG_FILE,Env:AWS_SHARED_CREDENTIALS_FILE,Env:AWS_SESSION_TOKEN -ErrorAction SilentlyContinue
        if($case -eq 'env-paths'){$env:AWS_CONFIG_FILE=Join-Path $fixture 'custom config';$env:AWS_SHARED_CREDENTIALS_FILE=Join-Path $fixture 'custom credentials'}
        if($case -eq 'env-empty'){[Environment]::SetEnvironmentVariable('AWS_CONFIG_FILE','','Process');[Environment]::SetEnvironmentVariable('AWS_SHARED_CREDENTIALS_FILE','','Process')}
        if($case -like 'profile-*'){
            $options=@{PlanOnly=$true}
            Remove-Item Env:AWS_PROFILE -ErrorAction SilentlyContinue
            $global:SafeDestroyTest_selectedProfile='sugeun-team'
            $global:SafeDestroyTest_profiles=@('sugeun-team')
            switch($case){
                'profile-default' {$global:SafeDestroyTest_profiles=@('personal','default');$global:SafeDestroyTest_selectedProfile='default'}
                'profile-env' {$global:SafeDestroyTest_profiles=@('default','sugeun-team');$env:AWS_PROFILE='sugeun-team'}
                'profile-explicit' {$global:SafeDestroyTest_profiles=@('default','sugeun-team');$env:AWS_PROFILE='default';$options.Profile='sugeun-team'}
                'profile-missing-explicit' {$global:SafeDestroyTest_profiles=@('default');$env:AWS_PROFILE='default';$options.Profile='team-sydney'}
                'profile-missing-env' {$global:SafeDestroyTest_profiles=@('default');$env:AWS_PROFILE='team-sydney'}
                'profile-none' {$global:SafeDestroyTest_profiles=@()}
                'profile-multiple' {$global:SafeDestroyTest_profiles=@('personal','sugeun-team')}
                'profile-custom-paths' {$env:AWS_CONFIG_FILE=Join-Path $fixture 'custom config';$env:AWS_SHARED_CREDENTIALS_FILE=Join-Path $fixture 'custom credentials'}
                'profile-existing-name' {$global:SafeDestroyTest_profiles=@('personal','team-sydney');$env:AWS_PROFILE='team-sydney';$global:SafeDestroyTest_selectedProfile='team-sydney'}
                'profile-woojin-pc' {$global:SafeDestroyTest_profiles=@('woojin-seoul');$global:SafeDestroyTest_selectedProfile='woojin-seoul'}
                'profile-sugeun-pc' {$global:SafeDestroyTest_profiles=@('sugeun-aws');$global:SafeDestroyTest_selectedProfile='sugeun-aws'}
            }
        }
        if($case -eq 'db-state-default-profile'){
            $options=@{};$global:SafeDestroyTest_profiles=@('default');$global:SafeDestroyTest_selectedProfile='default'
            Remove-Item Env:AWS_PROFILE -ErrorAction SilentlyContinue
        }
        $global:SafeDestroyTest_expectedEnvironment=@{}
        if($case -in @('auto-sugeun-default','auto-woojin-profile')){
            $options=@{}
            $teamName=if($case -eq 'auto-sugeun-default'){'default'}else{'team-sydney'}
            $global:SafeDestroyTest_profiles=@($teamName);$global:SafeDestroyTest_selectedProfile=$teamName
            Remove-Item Env:AWS_PROFILE -ErrorAction SilentlyContinue
        }
        foreach($name in $testEnvironment.Keys){$global:SafeDestroyTest_expectedEnvironment[$name]=[Environment]::GetEnvironmentVariable($name,'Process')}
        $dbStateBefore=ConvertTo-Json $global:SafeDestroyTest_states['08-postgresql-rds'] -Depth 15 -Compress
        $caught=$false;$messages=''
        try{$messages=(@(& (Join-Path $fixture 'destroy-all.ps1') @options 6>&1 | ForEach-Object {$_.ToString()}) -join "`n")}catch{$caught=$true;$messages=$_.Exception.Message}
        try{
            $apply=@($global:SafeDestroyTest_calls | Where-Object {$_ -match '/(apply|destroy)$'})
            $success=$case -in @('success','resume','empty','preview','preview-false','foreign-volume','owned-inventory','env-defaults','env-paths','env-empty')+$profileSuccess+$dbSuccess+$storageSuccess
            Check ($caught -ne $success) "Unexpected outcome: $case; $messages"
            if($expectedErrors.ContainsKey($case)){Check ($messages.Contains($expectedErrors[$case])) "Wrong failure for ${case}: $messages"}
            $extraApplies=@($dbSuccess | Where-Object {$_ -notin @('db-state-preview','db-state-empty-base','empty-no-rds-read','auto-preview','auto-helm-preview','auto-helm-success','auto-cni-preview','auto-db-preview')})+@('unbound-pvc','retained-pvc-pv')
            if($case -notin @('success','resume','storage-resume','foreign-volume','owned-inventory','apply-failed','state-residual','residual','auto-helm-success','auto-helm-output-drift','auto-helm-replan-failed')+$extraApplies){Check ($apply.Count -eq 0) "Deletion started despite $case"}
            Check ($global:SafeDestroyTest_dbStateReads -eq 0) 'Read the manually owned DB state'
            Check (@($global:SafeDestroyTest_calls | Where-Object {$_ -like 'tf/08-postgresql-rds/*'}).Count -eq 0) 'Executed Terraform against DB state'
            if($case -in @('success','foreign-volume','owned-inventory')+$extraApplies){Check (($apply -join ',') -eq 'tf/07-management/apply,tf/02-eks/apply,tf/01-network/apply') 'Wrong deletion order or scope'}
            if($case -in @('resume','storage-resume')){Check (($apply -join ',') -eq 'tf/02-eks/apply,tf/01-network/apply') 'Empty stack was planned/applied'}
            if($case -in $storageSuccess){
                Check ($messages.Contains('Storage objects will not block base deletion:')) 'Missing nonblocking PVC/PV notice'
                Check ($global:SafeDestroyTest_calls.Contains('tf/01-network/plan')) 'Storage-only case did not reach base plans'
                if($case -eq 'storage-preview'){Check ($global:SafeDestroyTest_promptCount -eq 0) 'Storage preview asked for deletion confirmation'}
                if($case -eq 'storage-resume'){Check ($global:SafeDestroyTest_calls.Contains('kubectl/get')) 'Resumed storage case did not use read-only local inventory'}
            }
            if($case -eq 'storage-race-ingress'){
                Check ($global:SafeDestroyTest_calls.Contains('tf/01-network/plan')) 'Storage was blocked before reviewing plans'
                Check ($global:SafeDestroyTest_promptCount -eq 1) 'Late ingress case did not reach the final recheck'
            }
            if($case -in @('db-state-empty-base','empty-no-rds-read')){Check (@($global:SafeDestroyTest_calls | Where-Object {$_ -like 'tf/*'}).Count -eq 0) 'Empty base stacks executed Terraform'}
            if($case -eq 'db-state-preview'){
                Check ($global:SafeDestroyTest_calls.Contains('tf/01-network/plan')) 'Preview omitted base plans'
                Check ($global:SafeDestroyTest_promptCount -eq 0) 'Preview requested deletion confirmation'
            }
            if($case -in @('detached-project-volume','other-vpc-project-volume')){Check ($messages.Contains('Retained EBS outside selected instances: vol-retained')) 'Missing retained-volume notice'}
            Check (@($global:SafeDestroyTest_calls | Where-Object {$_ -match '^aws/(s3|s3api|ecr|rds)/(delete|put|remove|modify)'}).Count -eq 0) 'Store or DB mutation escaped guards'
            if($case -in @('auto-success','auto-sugeun-default','auto-woojin-profile')){
                Check (($global:RuntimeMock_operations -join ',') -eq 'kubernetes/apply,ec2/delete-volume,ec2/revoke-rule,ec2/revoke-rule,ec2/delete-security-group') 'Wrong runtime cleanup scope/order'
                Check ($global:SafeDestroyTest_calls.IndexOf('aws/ec2/delete-security-group') -lt $global:SafeDestroyTest_calls.IndexOf('tf/07-management/apply')) 'Base deletion preceded runtime cleanup'
                Check ($global:SafeDestroyTest_promptCount -eq 1) 'Expected exactly one deletion confirmation'
            }
            if($case -in @('auto-preview','auto-cancel','auto-db-live','auto-db-preview')){Check ($global:RuntimeMock_operations.Count -eq 0) 'Preview/cancellation/live DB allowed cleanup'}
            if($case -eq 'auto-db-preview'){
                Check ($messages.Contains('PREVIEW BLOCKERS:') -and $messages.Contains('worker-ants-dev-postgresql')) 'Live DB prerequisite missing from preview'
                Check ($global:SafeDestroyTest_calls.Contains('tf/01-network/plan')) 'Live DB prevented readonly base plans'
                Check ($global:SafeDestroyTest_promptCount -eq 0) 'Live DB preview asked for deletion'
            }
            if($case -in @('auto-worker-failed','auto-volume-changed')){Check (($global:RuntimeMock_operations -join ',') -eq 'kubernetes/apply') 'Continued after partial runtime cleanup failed'}
            if($case -eq 'auto-rule-unowned'){Check (($global:RuntimeMock_operations -join ',') -eq 'kubernetes/apply,ec2/delete-volume') 'Revoked an unproven rule or continued base deletion'}
            if($case -eq 'auto-kube-only'){Check (($global:RuntimeMock_operations -join ',') -eq 'kubernetes/apply') 'Kubernetes-only cleanup skipped or touched AWS runtime resources'}
            if($case -eq 'auto-helm-success'){
                Check (($apply -join ',') -ceq 'tf/helm-forget/apply,tf/07-management/apply,tf/02-eks/apply,tf/01-network/apply') 'Private Helm cleanup did not precede bastion/EKS deletion'
                Check (@($global:SafeDestroyTest_calls | Where-Object {$_ -ceq 'tf/02-eks/plan'}).Count -eq 2) 'Missing refreshed EKS plan after handoff'
            }
            if($case -in @('auto-helm-output-drift','auto-helm-replan-failed')){Check (($apply -join ',') -ceq 'tf/helm-forget/apply') 'Bastion deleted after handoff/replan failure'}
            if($case -in @('auto-helm-preview','auto-helm-cancel')){Check ($global:RuntimeMock_operations.Count -eq 0) 'Preview/cancel uninstalled Helm'}
            if($case -eq 'auto-cni-preview'){Check ($global:RuntimeMock_operations.Count -eq 0) 'CNI preview mutated resources'}
            if($case -eq 'auto-cni-success'){Check ($global:RuntimeMock_operations[$global:RuntimeMock_operations.Count-1] -ceq 'ec2/delete-network-interface') 'Unused CNI was not cleaned before base deletion'}
            if($case -in @('apply-failed','state-residual')){Check ($apply.Count -eq 1) 'Continued deletion after an incomplete apply'}
            if($case -in @('success','foreign-volume')){
                $firstApply=$global:SafeDestroyTest_calls.IndexOf('tf/07-management/apply')
                Check ($global:SafeDestroyTest_calls.IndexOf('tf/01-network/plan') -lt $firstApply) 'Did not review every plan before first deletion'
            }
            if($case -in @('preview','preview-false')){Check ($global:SafeDestroyTest_promptCount -eq 0) 'Preview asked for deletion confirmation'}
            if($case -like 'env-*'){
                foreach($name in $testEnvironment.Keys){
                    Check ([Environment]::GetEnvironmentVariable($name,'Process') -ceq $global:SafeDestroyTest_expectedEnvironment[$name]) "Did not restore exact environment value/absence: $name"
                }
                Check ($global:SafeDestroyTest_promptCount -eq 0) 'Environment preview requested deletion'
            }
            if($case -like 'root-*'){
                Check ($messages.Contains('PVC/data EBS: vol-dynamic-data')) 'Attached data disk was hidden by root classification'
                Check (@($global:SafeDestroyTest_calls | Where-Object {$_ -like 'tf/*'}).Count -eq 0) 'Root/data blocker allowed Terraform to start'
                if($case -ne 'root-mapping-missing'){
                    Check (-not $messages.Contains('PVC/data EBS: vol-dynamic-root')) 'Root disk was labelled as PVC/data'
                    Check ($messages.Contains('i-dynamic') -and $messages.Contains('do not detach')) 'Root disk owner/safe handling missing'
                    $retention=if($case -in @('root-retained','root-owned-retained')){'DeleteOnTermination=False'}else{'DeleteOnTermination=True'}
                    Check ($messages.Contains($retention)) 'Root retention setting missing'
                }
            }
            if($case -like 'profile-*'){
                Check ($global:SafeDestroyTest_promptCount -eq 0) 'Profile check requested deletion confirmation'
                foreach($name in $testEnvironment.Keys){
                    Check ([Environment]::GetEnvironmentVariable($name,'Process') -ceq $global:SafeDestroyTest_expectedEnvironment[$name]) "Profile resolution leaked environment: $name"
                }
                if(-not $success){
                    Check (@($global:SafeDestroyTest_calls | Where-Object {$_ -like 'tf/*' -or $_ -like 'aws/s3*' -or $_ -like 'aws/ssm/*'}).Count -eq 0) 'Profile/account failure reached state, SSM or Terraform'
                }
                if($case -in @('profile-missing-explicit','profile-missing-env','profile-none','profile-multiple','profile-list-failed')){
                    Check (@($global:SafeDestroyTest_calls | Where-Object {$_ -eq 'aws/sts/get-caller-identity'}).Count -eq 0) 'Unresolved profile reached AWS authentication'
                }
            }else{
                Check ([Environment]::GetEnvironmentVariable('AWS_PROFILE','Process') -ceq $global:SafeDestroyTest_expectedEnvironment['AWS_PROFILE'] -and $env:TF_CLI_ARGS -eq '-target=do-not-use' -and $env:AWS_ACCESS_KEY_ID -eq 'test-not-a-real-key' -and $env:TF_WORKSPACE -eq 'other') 'Did not restore caller environment'
            }
            if($case -notin @('db-state-changing','missing-db-state-race')){Check ((ConvertTo-Json $global:SafeDestroyTest_states['08-postgresql-rds'] -Depth 15 -Compress) -ceq $dbStateBefore) 'Changed manually owned DB state'}
            Check ((Get-Location).Path -eq $originalLocation) 'Changed caller working directory'
            $passes++;Write-Host "PASS $case"
        }catch{$failures.Add("${case}: $($_.Exception.Message)");Write-Host "FAIL $case $($_.Exception.Message)"}
        Set-Location -LiteralPath $originalLocation
    }
}finally{
    foreach($name in $testEnvironment.Keys){
        if($null -eq $testEnvironment[$name]){Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue}
        else{[Environment]::SetEnvironmentVariable($name,$testEnvironment[$name],'Process')}
    }
    Set-Location -LiteralPath $savedLocation
    $resolved=[IO.Path]::GetFullPath($fixture)
    $tempRoot=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')+'\'
    if(-not $resolved.StartsWith($tempRoot,[StringComparison]::OrdinalIgnoreCase) -or (Split-Path -Leaf $resolved) -notlike 'safe-destroy-*'){throw 'Unsafe fixture cleanup path'}
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
Write-Host "RESULT $passes passed; $($failures.Count) failed; all AWS/Terraform commands were simulated."
if($failures.Count){throw ($failures -join "`n")}
