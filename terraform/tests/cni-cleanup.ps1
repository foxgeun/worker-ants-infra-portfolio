$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../scripts/Safe-Destroy.ps1')
. (Join-Path $PSScriptRoot '../scripts/Base-RuntimeCleanup.ps1')
$script:writes=@();$script:gone=$false;$script:running=$false
$script:eni=[pscustomobject]@{NetworkInterfaceId='eni-0123456789abcdef0';OwnerId='123456789012';VpcId='vpc-01234567';SubnetId='subnet-01234567';MacAddress='02:00:00:00:00:01';PrivateIpAddress='10.0.11.10';InterfaceType='interface';RequesterManaged=$false;Description='aws-K8S-i-0123456789abcdef0';Status='available';TagSet=@(
    @{Key='cluster.k8s.amazonaws.com/name';Value='worker-ants-dev'},@{Key='node.k8s.amazonaws.com/instance_id';Value='i-0123456789abcdef0'},@{Key='eks:eni:owner';Value='amazon-vpc-cni'})}
function Invoke-DestroyAws($Arguments){
    if($Arguments[1] -eq 'describe-network-interfaces'){return [pscustomobject]@{NetworkInterfaces=@(if(-not $script:gone){$script:eni})}}
    if($Arguments[1] -eq 'describe-instances'){return (@{Reservations=@(@{Instances=@(@{InstanceId='i-0123456789abcdef0';VpcId='vpc-01234567';State=@{Name=$(if($script:running){'running'}else{'terminated'})};Tags=@(@{Key='eks:eks-cluster-name';Value='worker-ants-dev'},@{Key='karpenter.sh/nodepool';Value='default'})})})} | ConvertTo-Json -Depth 15 | ConvertFrom-Json)}
    if($Arguments[0] -eq 'rds'){return [pscustomobject]@{DBInstances=@()}}
    throw "Unexpected command $Arguments"
}
function Invoke-BaseCleanupAwsWrite($Arguments){if(($Arguments[0..1] -join '/') -cne 'ec2/delete-network-interface' -or $Arguments[3] -cne $script:eni.NetworkInterfaceId){throw 'Wrong CNI write'};$script:writes+=($Arguments -join ' ');$script:gone=$true}
function Start-Sleep {}
$plan=@(Get-BaseCniCleanupPlan 'vpc-01234567')
if($plan.Count -ne 1 -or $script:writes.Count){throw 'Preview did not select CNI without writes'}
Invoke-BaseCniCleanup 'vpc-01234567' $plan
if($script:writes.Count -ne 1){throw 'Proven unused CNI was not cleaned'}
foreach($field in @('RequesterManaged','Attachment','Description','PrivateIpAddress')){
    $script:gone=$false;$script:writes=@()
    $old=$script:eni.$field
    if($field -eq 'RequesterManaged'){$script:eni.RequesterManaged=$true}
    elseif($field -eq 'Attachment'){$script:eni | Add-Member NoteProperty Attachment @{InstanceId='i-0123456789abcdef0'} -Force}
    else{$script:eni.$field='changed'}
    $blocked=$false;try{Invoke-BaseCniCleanup 'vpc-01234567' $plan}catch{$blocked=$true}
    if(-not $blocked -or $script:writes.Count){throw "Unsafe CNI was deleted: $field"}
    if($field -eq 'Attachment'){$script:eni.PSObject.Properties.Remove('Attachment')}else{$script:eni.$field=$old}
}
$script:running=$true;$script:gone=$false;$script:writes=@()
$blocked=$false;try{Invoke-BaseCniCleanup 'vpc-01234567' $plan}catch{$blocked=$true}
if(-not $blocked -or $script:writes.Count){throw 'Deleted CNI of nonterminated node'}
$script:eni.Description=''
$script:eni.Status='in-use'
$script:eni | Add-Member NoteProperty Attachment @{DeviceIndex=0;InstanceId='i-0123456789abcdef0'} -Force
$primary=@(Get-BaseCniCleanupPlan 'vpc-01234567' @('i-0123456789abcdef0'))
if($primary.Count -or $script:writes.Count){throw 'Primary ENI must be left to its owning instance'}
$script:eni.Attachment.InstanceId='i-99999999999999999'
$blocked=$false;try{Get-BaseCniCleanupPlan 'vpc-01234567'}catch{$blocked=$true}
if(-not $blocked){throw 'Primary attachment/owner mismatch was ignored'}
$script:eni.Attachment.InstanceId='i-0123456789abcdef0'
$script:eni.Attachment.DeviceIndex=1
$blocked=$false;try{Get-BaseCniCleanupPlan 'vpc-01234567'}catch{$blocked=$true}
if(-not $blocked){throw 'Unproven secondary ENI was ignored'}
Write-Host 'RESULT CNI cleanup guards passed; all AWS calls mocked.'
