# Complete API-boundary fixtures. These functions never invoke real tools.
$runtimeFixture=Get-Content (Join-Path $PSScriptRoot 'fixtures/runtime-cleanup.json') -Raw | ConvertFrom-Json
function Reset-RuntimeFixture {
    $global:RuntimeMock_done=$false;$global:RuntimeMock_diskGone=$false;$global:RuntimeMock_groupGone=$false
    $global:RuntimeMock_mode=''
    $global:RuntimeMock_eniGone=$false
    $global:RuntimeMock_operations=[Collections.Generic.List[string]]::new()
}
function Get-RuntimeFixtureAws([string]$Service,[string]$Operation,[object[]]$Arguments) {
    $c=$runtimeFixture.context;$plan=$runtimeFixture.plan;$result=$null
    if($global:SafeDestroyTest_scenario -like 'auto-helm-*'){
        $plan=$plan | ConvertTo-Json -Depth 30 | ConvertFrom-Json
        $plan | Add-Member NoteProperty helm @(@{name='external-dns';namespace='kube-system';chart='external-dns';repository='https://kubernetes-sigs.github.io/external-dns';version='1.23.0';disable_webhooks=$false;revision='1';status='deployed';absent=$false})
    }
    if($global:SafeDestroyTest_scenario -eq 'auto-kube-only'){
        $c=$runtimeFixture.context | ConvertTo-Json -Depth 30 | ConvertFrom-Json
        $plan=$runtimeFixture.plan | ConvertTo-Json -Depth 30 | ConvertFrom-Json
        $c.instances=@($c.instances | Where-Object {$_.InstanceId -in $c.owned_instances});$c.volumes=@();$c.load_balancers=@();$c.security_groups=@($c.security_groups | Where-Object {$_.GroupId -in $c.owned_groups})
        $plan.volumes=@();$plan.instances=@();$plan.groups=@();$plan.load_balancers=@();$plan.objects.pvc=@()
    }
    switch ("$Service/$Operation") {
        'ec2/describe-instances' {
            if($Arguments -contains '--instance-ids'){
                $items=@($c.instances | Where-Object {$_.InstanceId -eq $Arguments[[array]::IndexOf($Arguments,'--instance-ids')+1]} | ForEach-Object {$_ | ConvertTo-Json -Depth 15 | ConvertFrom-Json})
                if($global:RuntimeMock_done){foreach($item in $items){$item.State.Name='terminated'}}
            }else{$items=if($global:RuntimeMock_done){@($c.instances | Where-Object {$_.InstanceId -in $c.owned_instances -and $global:SafeDestroyTest_states['07-management'].resources.Count})}else{@($c.instances)}}
            $result=@{Reservations=@(@{Instances=@($items)})}
        }
        'ec2/describe-volumes' {
            $items=@();if(-not $global:RuntimeMock_diskGone -and @($c.volumes).Count){
                $disk=$c.volumes[0] | ConvertTo-Json -Depth 12 | ConvertFrom-Json
                if($global:RuntimeMock_done){$disk.State='available';$disk.Attachments=@()}
                if($global:RuntimeMock_done -and $global:SafeDestroyTest_scenario -eq 'auto-volume-changed'){$disk.Tags=@($disk.Tags | Where-Object {$_.Key -ne 'CSIVolumeName'})}
                $items=@($disk)
            };$result=@{Volumes=@($items)}
        }
        'elbv2/describe-load-balancers' {$result=@{LoadBalancers=@(if(-not $global:RuntimeMock_done){$c.load_balancers})}}
        'elbv2/describe-tags' {$result=@{TagDescriptions=@(@{ResourceArn=$c.load_balancers[0].LoadBalancerArn;Tags=@($c.load_balancers[0].Tags)})}}
        'ec2/describe-security-groups' {$result=@{SecurityGroups=@($c.security_groups | Where-Object {$_.GroupId -notin @($plan.groups.id) -or -not $global:RuntimeMock_groupGone})}}
        'ec2/describe-network-interfaces' {
            $items=@()
            if(-not $global:RuntimeMock_done -and $global:SafeDestroyTest_scenario -ne 'auto-kube-only' -and ($Arguments -join ' ') -notlike '*Name=network-interface-id*'){$items+=@{NetworkInterfaceId='eni-lb';Description='ELB app/test/0123'}}
            if($global:SafeDestroyTest_scenario -like 'auto-cni-*' -and -not $global:RuntimeMock_eniGone -and ($Arguments -join ' ') -notlike '*Name=group-id*'){
                $items+=@{NetworkInterfaceId='eni-0123456789abcdef0';OwnerId='123456789012';VpcId=$c.vpc;SubnetId='subnet-1234';MacAddress='02:00:00:00:00:01';PrivateIpAddress=$(if($global:RuntimeMock_done -and $global:SafeDestroyTest_scenario -eq 'auto-cni-drift'){'changed'}else{'10.0.11.10'});InterfaceType='interface';RequesterManaged=$false;Description='aws-K8S-i-0123456789abcdef0';Status='available';TagSet=@(@{Key='cluster.k8s.amazonaws.com/name';Value='worker-ants-dev'},@{Key='node.k8s.amazonaws.com/instance_id';Value='i-0123456789abcdef0'},@{Key='eks:eni:owner';Value='amazon-vpc-cni'})}
            }
            $result=@{NetworkInterfaces=@($items)}
        }
        'ec2/describe-security-group-rules' {
            $owner=if(($Arguments -join ' ') -like '*sg-runtime*'){'sg-runtime'}else{'sg-123abc'}
            $description=if($global:SafeDestroyTest_scenario -eq 'auto-rule-unowned'){'manual rule'}else{'elbv2.k8s.aws/targetGroupBinding=shared'}
            $result=@{SecurityGroupRules=@(@{GroupId=$owner;SecurityGroupRuleId='sgr-1234';IsEgress=$false;Description=$description;ReferencedGroupInfo=@{GroupId='sg-runtime'}})}
        }
        'eks/describe-cluster' {$result=@{cluster=@{arn='arn:aws:eks:ap-northeast-2:123456789012:cluster/worker-ants-dev';endpoint='https://eks.example.invalid';certificateAuthority=@{data='ZmFrZQ=='};resourcesVpcConfig=@{vpcId='vpc-123abc'}}}}
        'ssm/send-command' {
            $path=($Arguments[[array]::IndexOf($Arguments,'--parameters')+1] -replace '^file://','')
            $request=Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
            if($request.commands[0] -match "(?m)^REQUEST_BASE64='([^']+)'$"){
                $payload=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[1])) | ConvertFrom-Json
                if($payload.context.account -ne '123456789012' -or $payload.context.vpc -ne 'vpc-123abc'){throw 'Wrong runtime context'}
                if(($payload | ConvertTo-Json -Depth 50 -Compress) -match 'fixture-sensitive-value'){throw 'Helm secret leaked to SSM'}
                if($request.commands[0] -notmatch "base64.b64decode\('([^']+)'\),-15") {throw 'Missing bounded compressed worker'}
                $compressed=[IO.MemoryStream]::new([Convert]::FromBase64String($Matches[1]))
                $decoder=[IO.Compression.DeflateStream]::new($compressed,[IO.Compression.CompressionMode]::Decompress)
                $reader=[IO.StreamReader]::new($decoder,[Text.Encoding]::UTF8)
                $decoded=$reader.ReadToEnd();$reader.Dispose();$compressed.Dispose()
                $expected=Get-Content -LiteralPath (Join-Path $global:SafeDestroyTest_source 'scripts/base_runtime_cleanup.py') -Raw
                if($decoded -cne $expected){throw 'SSM worker source was truncated/changed in transport'}
                $global:RuntimeMock_mode=$payload.mode
                if($payload.mode -eq 'apply'){$global:RuntimeMock_operations.Add('kubernetes/apply');if(-not $payload.plan.volumes.Count -and -not $payload.plan.objects.ingresses.Count){throw 'Approved plan omitted'}}
            }else{$global:RuntimeMock_mode='inventory'}
            $result=@{Command=@{CommandId='runtime-test'}}
        }
        'ssm/list-command-invocations' {
            $items=if($global:RuntimeMock_done){@()}else{@(@{kind='Ingress';metadata=@{namespace='backend';name='backend'}})}
            $output=@{items=@($items)} | ConvertTo-Json -Depth 6 -Compress
            $result=@{CommandInvocations=@(@{Status='Success';CommandPlugins=@(@{Output=$output})})}
        }
        'ssm/get-command-invocation' {
            $content=if($global:RuntimeMock_mode -eq 'preview'){@{plan=$plan}}elseif($global:SafeDestroyTest_scenario -in @('auto-worker-failed','auto-helm-worker-failed')){@{status='error';error='controller timeout'}}else{$global:RuntimeMock_done=$true;@{status='runtime_cleaned';helm_absent=@(if($global:SafeDestroyTest_scenario -like 'auto-helm-*'){'external-dns'})}}
            $result=@{StandardOutputContent=($content | ConvertTo-Json -Depth 25 -Compress)}
        }
        'ec2/delete-volume' {if($Arguments -notcontains 'vol-0123456789abcdef0'){throw 'Deleted wrong disk'};$global:RuntimeMock_operations.Add('ec2/delete-volume');$global:RuntimeMock_diskGone=$true;$result=@{}}
        'ec2/revoke-security-group-ingress' {if($Arguments -notcontains 'sgr-1234'){throw 'Wrong rule'};$global:RuntimeMock_operations.Add('ec2/revoke-rule');$result=@{}}
        'ec2/delete-security-group' {if($Arguments -notcontains 'sg-runtime'){throw 'Wrong SG'};$global:RuntimeMock_operations.Add('ec2/delete-security-group');$global:RuntimeMock_groupGone=$true;$result=@{}}
        'ec2/delete-network-interface' {if($Arguments -notcontains 'eni-0123456789abcdef0' -or -not $global:RuntimeMock_done){throw 'Wrong CNI or premature deletion'};$global:RuntimeMock_operations.Add('ec2/delete-network-interface');$global:RuntimeMock_eniGone=$true;$result=@{}}
    }
    if($null -eq $result){return @{Handled=$false}}
    return @{Handled=$true;Output=($result | ConvertTo-Json -Depth 30 -Compress)}
}
