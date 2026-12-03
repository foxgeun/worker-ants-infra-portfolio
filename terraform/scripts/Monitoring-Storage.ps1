# Loaded by Team-Lifecycle.ps1; loading this file performs no AWS operations.
function Test-TeamMonitoringString {
    param($Value,[string]$Expected)
    # IAM permits a scalar or a singleton array; reject empty/broader values.
    $values=@($Value)
    return ($values.Count -eq 1 -and $values[0] -is [string] -and $values[0] -ceq $Expected)
}

function Get-TeamMonitoringCluster {
    $raw=aws eks describe-cluster --name worker-ants-dev --region ap-northeast-2 --output json --no-cli-pager
    if($LASTEXITCODE -ne 0){throw 'Cannot read the current EKS cluster; monitoring reconnect stopped.'}
    $cluster=($raw | ConvertFrom-Json).cluster
    if($cluster.arn -cne 'arn:aws:eks:ap-northeast-2:123456789012:cluster/worker-ants-dev' -or $cluster.status -cne 'ACTIVE' -or $cluster.identity.oidc.issuer -cnotmatch '^https://oidc\.eks\.ap-northeast-2\.amazonaws\.com/id/[A-Za-z0-9]+$'){
        throw 'Expected the ACTIVE team Seoul EKS cluster with its OIDC issuer.'
    }
    return $cluster
}

function Assert-TeamMonitoringConnection {
    param([string]$ExpectedIssuer)
    $cluster=Get-TeamMonitoringCluster
    if($cluster.identity.oidc.issuer -cne $ExpectedIssuer){throw 'EKS changed during monitoring reconnect; generate a fresh plan before retrying.'}
    $issuer=$ExpectedIssuer.Substring('https://'.Length)
    $workloads=@(
        @{Role='worker-ants-dev-loki-s3';ServiceAccount='lgtm-loki'},
        @{Role='worker-ants-dev-tempo-s3';ServiceAccount='lgtm-tempo'},
        @{Role='worker-ants-dev-grafana-cloudwatch';ServiceAccount='lgtm-metrics-grafana'}
    )
    foreach($workload in $workloads){
        $role=$workload.Role
        $raw=aws iam get-role --role-name $role --output json --no-cli-pager
        if($LASTEXITCODE -ne 0){throw "Cannot verify $role; later deployment stopped."}
        $statements=@(($raw | ConvertFrom-Json).Role.AssumeRolePolicyDocument.Statement)
        if($statements.Count -ne 1){throw "Unexpected trust statements on $role."}
        $statement=$statements[0]
        $equals=$statement.Condition.StringEquals
        if($statement.Effect -cne 'Allow' -or -not (Test-TeamMonitoringString $statement.Action 'sts:AssumeRoleWithWebIdentity') -or
           @($statement.Principal.PSObject.Properties).Count -ne 1 -or -not (Test-TeamMonitoringString $statement.Principal.Federated "arn:aws:iam::123456789012:oidc-provider/$issuer") -or
           @($statement.Condition.PSObject.Properties).Count -ne 1 -or @($equals.PSObject.Properties).Count -ne 2 -or
           -not (Test-TeamMonitoringString $equals."${issuer}:aud" 'sts.amazonaws.com') -or -not (Test-TeamMonitoringString $equals."${issuer}:sub" "system:serviceaccount:monitoring:$($workload.ServiceAccount)")){
            throw "$role does not trust only the current EKS and its exact monitoring service account; later deployment stopped."
        }
    }
}

function Invoke-TeamMonitoringStorage {
    param([string]$SourceRoot,[string]$Run,[string]$Base,[switch]$Apply,[scriptblock]$ValidatePlan,[scriptblock]$BeforeApply)
    $stack='09-monitoring-storage'
    # Query and plan here, after EKS apply, never from a saved pre-recreation plan.
    $cluster=Get-TeamMonitoringCluster
    Write-Host "[$stack] fresh plan for current EKS" -ForegroundColor Cyan
    Invoke-TeamTerraform $SourceRoot $stack @('init','-reconfigure','-backend-config=backend.hcl','-lockfile=readonly','-input=false','-no-color')
    $workspace=Invoke-TeamTerraform $SourceRoot $stack @('workspace','show')
    if(($workspace -join '').Trim() -ne 'default'){throw 'Only the default monitoring Terraform workspace is supported.'}
    $path=Join-Path $Run "$stack.tfplan"
    Invoke-TeamTerraform $SourceRoot $stack @('plan','-input=false','-no-color','-lock-timeout=60s',"-out=$path")
    $hash=(Get-FileHash $path -Algorithm SHA256).Hash
    $plan=(Invoke-TeamTerraform $SourceRoot $stack @('show','-json',$path)) | ConvertFrom-Json
    Assert-TeamPlan $plan 'deploy'
    if($ValidatePlan){& $ValidatePlan $plan}
    if(-not $Apply){Write-Host 'Monitoring preview only; no S3 or IAM changes applied.';return}
    if($BeforeApply){& $BeforeApply}
    if((Get-FileHash $path -Algorithm SHA256).Hash -ne $hash){throw 'Monitoring plan changed; apply stopped.'}
    if((Get-TeamMonitoringCluster).identity.oidc.issuer -cne $cluster.identity.oidc.issuer){throw 'EKS changed after the monitoring plan; apply stopped.'}
    Invoke-TeamTerraform $SourceRoot $stack @('apply','-input=false','-no-color','-lock-timeout=60s',$path)
    Assert-TeamMonitoringConnection -ExpectedIssuer $cluster.identity.oidc.issuer
    $handoff=(Invoke-TeamTerraform $SourceRoot $stack @('output','-json','handoff')) | ConvertFrom-Json
    if($handoff.cluster_name -ne 'worker-ants-dev' -or $handoff.region -ne 'ap-northeast-2' -or $handoff.namespace -ne 'monitoring'){throw 'Monitoring handoff identity mismatch.'}
    $handoff | Add-Member -NotePropertyName verified_oidc_issuer -NotePropertyValue $cluster.identity.oidc.issuer -Force
    $handoff | Add-Member -NotePropertyName verified_at_utc -NotePropertyValue ([DateTime]::UtcNow.ToString('o')) -Force
    $destination=Join-Path $Base 'monitoring-handoff.json'
    [IO.File]::WriteAllText($destination,($handoff | ConvertTo-Json -Depth 12),[Text.UTF8Encoding]::new($false))
    Write-Host "Loki/Tempo S3 and Grafana CloudWatch roles verified against the current EKS. Handoff: $destination"
    Write-Host 'This checks infrastructure trust; pod S3 access, CloudWatch queries and log/trace tests remain separate.'
}
