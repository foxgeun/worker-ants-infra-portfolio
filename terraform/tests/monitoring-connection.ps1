$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../scripts/Monitoring-Storage.ps1')
$script:issuer='https://oidc.eks.ap-northeast-2.amazonaws.com/id/CURRENT'
$script:fault=''
$script:seen=@()
function aws {
    $global:LASTEXITCODE=0
    if($args[0] -eq 'eks'){
        return (@{cluster=@{arn='arn:aws:eks:ap-northeast-2:123456789012:cluster/worker-ants-dev';status='ACTIVE';identity=@{oidc=@{issuer=$script:issuer}}}} | ConvertTo-Json -Depth 10)
    }
    if($args[0] -ne 'iam' -or $args[1] -ne 'get-role'){throw 'Unexpected AWS call'}
    $role=$args[3];$script:seen+= $role
    $sa=switch($role){
        'worker-ants-dev-loki-s3' {'lgtm-loki'}
        'worker-ants-dev-tempo-s3' {'lgtm-tempo'}
        'worker-ants-dev-grafana-cloudwatch' {'lgtm-metrics-grafana'}
        default {throw 'Unexpected IAM role'}
    }
    $oidc=$script:issuer.Substring(8)
    $principal="arn:aws:iam::123456789012:oidc-provider/$oidc"
    $sub="system:serviceaccount:monitoring:$sa";$aud='sts.amazonaws.com'
    if($sa -eq 'lgtm-metrics-grafana'){
        switch($script:fault){
            'issuer' {$principal=$principal.Replace('/CURRENT','/OLD')}
            'subject' {$sub='system:serviceaccount:monitoring:another-app'}
            'audience' {$aud='another-service'}
            'unreadable' {$global:LASTEXITCODE=1;return ''}
        }
    }
    $statement=@{Effect='Allow';Action='sts:AssumeRoleWithWebIdentity';Principal=@{Federated=$principal};Condition=@{StringEquals=@{"${oidc}:aud"=$aud;"${oidc}:sub"=$sub}}}
    return (@{Role=@{AssumeRolePolicyDocument=@{Statement=@($statement)}}} | ConvertTo-Json -Depth 10)
}
Assert-TeamMonitoringConnection -ExpectedIssuer $script:issuer
if($script:seen.Count -ne 3 -or $script:seen -notcontains 'worker-ants-dev-grafana-cloudwatch'){throw 'Grafana role was not verified during restore'}
Write-Host 'PASS all three monitoring roles verified'
foreach($fault in @('issuer','subject','audience','unreadable')){
    $script:fault=$fault;$caught=$false
    try{Assert-TeamMonitoringConnection -ExpectedIssuer $script:issuer}catch{
        if($_.Exception.Message -notlike '*worker-ants-dev-grafana-cloudwatch*'){throw}
        $caught=$true
    }
    if(-not $caught){throw "Unsafe Grafana trust was accepted: $fault"}
    Write-Host "PASS Grafana $fault rejected"
}
$script:fault='';$script:seen=@();$caught=$false
try{Assert-TeamMonitoringConnection -ExpectedIssuer 'https://oidc.eks.ap-northeast-2.amazonaws.com/id/OLD'}catch{
    if($_.Exception.Message -notlike 'EKS changed*'){throw};$caught=$true
}
if(-not $caught -or $script:seen.Count -ne 0){throw 'Changed EKS issuer was not rejected before IAM validation'}
Write-Host 'PASS cluster recreation during restore rejected'
