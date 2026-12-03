# Loaded by Team-Lifecycle.ps1. Loading this file performs no AWS operations.
function Assert-TeamInfrastructurePrerequisites {
    $raw=aws iam get-instance-profile --instance-profile-name bastion-eks-profile --output json --no-cli-pager
    if($LASTEXITCODE -ne 0){throw 'The retained bastion-eks-profile must exist before infrastructure restore.'}
    $roles=@(($raw | ConvertFrom-Json).InstanceProfile.Roles)
    if($roles.Count -ne 1 -or $roles[0].Arn -cne 'arn:aws:iam::123456789012:role/bastion-eks-access-role'){throw 'Unexpected retained bastion role; restore stopped.'}
    # 07-management looks up the retained EIP; base deletion keeps its allocation.
}

function Assert-TeamInfrastructurePlan {
    param($Plan,[string]$Stack)
    Assert-TeamPlan $plan 'deploy'
    foreach($resource in @($plan.resource_changes | Where-Object mode -eq 'managed')){
        if(@($resource.change.actions | Where-Object {$_ -notin @('create','update','no-op')}).Count){throw 'State removal or unsupported action requires the separate reviewed migration procedure.'}
        if($resource.type -in @('aws_db_instance','aws_rds_cluster','aws_rds_cluster_instance')){throw 'RDS is outside the base infrastructure restore scope.'}
    }
    if($Stack -in @('02-eks','07-management')){
        if($plan.variables.state_bucket.value -cne 'worker-ants-dev-123456789012-tfstate' -or $plan.variables.network_state_key.value -cne 'stacks/01-network/terraform.tfstate'){throw 'Plan reads a different network state; restore stopped.'}
    }
    if($Stack -eq '07-management' -and ($plan.variables.eks_state_key.value -cne 'stacks/02-eks/terraform.tfstate' -or $plan.variables.install_kafka_on_boot.value -ne $false)){throw 'Management must read the restored EKS and disable Kafka bootstrap.'}
}

function New-TeamInfrastructurePlan {
    param([string]$SourceRoot,[string]$Stack,[string]$Run)
    $path=Join-Path $Run "$Stack.tfplan"
    $arguments=@('plan','-input=false','-no-color','-lock-timeout=60s',"-out=$path")
    if($Stack -eq '07-management'){$arguments+='-var=install_kafka_on_boot=false'}
    Write-Host "[$Stack] fresh infrastructure restore plan" -ForegroundColor Cyan
    Invoke-TeamTerraform $SourceRoot $Stack $arguments | Out-Host
    $hash=(Get-FileHash $path -Algorithm SHA256).Hash
    $plan=(Invoke-TeamTerraform $SourceRoot $Stack @('show','-json',$path)) | ConvertFrom-Json
    Assert-TeamInfrastructurePlan -Plan $plan -Stack $Stack
    return @{Path=$path;Hash=$hash;Document=$plan}
}

function Get-TeamInfrastructureHandoff {
    param([string]$SourceRoot,[string]$Stack,$Network)
    $value=(Invoke-TeamTerraform $SourceRoot $Stack @('output','-json','handoff')) | ConvertFrom-Json
    if($value.region -cne 'ap-northeast-2'){throw "Invalid handoff region: $Stack"}
    switch($Stack){
        '01-network' {
            if($value.name -cne 'worker-ants-dev' -or $value.vpc_id -notmatch '^vpc-' -or $value.zones.a.app_subnet_id -notmatch '^subnet-' -or $value.zones.c.app_subnet_id -notmatch '^subnet-' -or $value.zones.a.app_subnet_id -eq $value.zones.c.app_subnet_id){throw 'Network handoff is incomplete; downstream planning stopped.'}
        }
        '02-eks' {
            $subnets=@($value.subnet_ids)
            if($value.cluster_name -cne 'worker-ants-dev' -or $value.endpoint -notmatch '^https://' -or $value.node_security_group_id -notmatch '^sg-' -or $subnets.Count -ne 2 -or $subnets -cnotcontains $Network.zones.a.app_subnet_id -or $subnets -cnotcontains $Network.zones.c.app_subnet_id){throw 'EKS handoff does not match the restored network.'}
        }
        '07-management' {
            if($value.name -cne 'worker-ants-dev' -or $value.cluster_name -cne 'worker-ants-dev' -or $value.instance_id -notmatch '^i-' -or -not $value.public_ip -or $value.username -cne 'ubuntu'){throw 'Management handoff is incomplete.'}
        }
    }
    return $value
}

function Assert-TeamInfrastructureDependencies {
    param([string]$SourceRoot,[string]$Stack,[hashtable]$Handoffs)
    $dependencies=if($Stack -eq '02-eks'){@('01-network')}elseif($Stack -in @('09-monitoring-storage','07-management')){@('01-network','02-eks')}else{@()}
    foreach($dependency in $dependencies){
        $current=Get-TeamInfrastructureHandoff -SourceRoot $SourceRoot -Stack $dependency -Network $Handoffs['01-network']
        if(($current | ConvertTo-Json -Depth 30 -Compress) -cne ($Handoffs[$dependency] | ConvertTo-Json -Depth 30 -Compress)){throw "Upstream $dependency changed; retry with fresh plans. No further apply will run."}
    }
}

function Invoke-TeamInfrastructureRestore {
    param([string]$SourceRoot,[string]$Run,[switch]$Apply)
    $stacks=@('01-network','02-eks','09-monitoring-storage','07-management')
    $handoffs=@{}
    $report=[ordered]@{mode=$(if($Apply){'apply'}else{'preview'});status='running';current_stack=$null;planned_stacks=@();completed_stacks=@();handoffs=@{}}
    $reportPath=Join-Path $Run 'infrastructure-restore.json'
    try {
        Assert-TeamInfrastructurePrerequisites
        # Initialize and validate every selected root before the first AWS change.
        foreach($stack in $stacks){
            $report.current_stack=$stack
            Invoke-TeamTerraform $SourceRoot $stack @('init','-reconfigure','-backend-config=backend.hcl','-lockfile=readonly','-input=false','-no-color') | Out-Host
            $workspace=Invoke-TeamTerraform $SourceRoot $stack @('workspace','show')
            if(($workspace -join '').Trim() -cne 'default'){throw "Only the default Terraform workspace is supported: $stack"}
            Invoke-TeamTerraform $SourceRoot $stack @('validate','-no-color') | Out-Host
        }
        foreach($stack in $stacks){
            $report.current_stack=$stack
            Assert-TeamInfrastructureDependencies -SourceRoot $SourceRoot -Stack $stack -Handoffs $handoffs
            if($stack -eq '09-monitoring-storage'){
                Invoke-TeamMonitoringStorage -SourceRoot $SourceRoot -Run $Run -Base $Run -Apply:$Apply -ValidatePlan {
                    param($document)
                    Assert-TeamInfrastructurePlan -Plan $document -Stack '09-monitoring-storage'
                } -BeforeApply {
                    Assert-TeamInfrastructureDependencies -SourceRoot $SourceRoot -Stack '09-monitoring-storage' -Handoffs $handoffs
                }
                $report.planned_stacks+=@($stack)
                if($Apply){$report.completed_stacks+=@($stack)}
                continue
            }
            $plan=New-TeamInfrastructurePlan -SourceRoot $SourceRoot -Stack $stack -Run $Run
            $report.planned_stacks+=@($stack)
            if(-not $Apply -and $stack -in @('01-network','02-eks')){
                $output=$plan.Document.output_changes.handoff
                $unknown=($output.after_unknown | ConvertTo-Json -Depth 100 -Compress) -match '\btrue\b'
                if(-not $output -or ($output.actions -join ',') -ne 'no-op' -or $unknown){
                    $report.status='preview-partial'
                    Write-Host "Preview stops at $stack because downstream IDs will be known only after apply. No resources were changed."
                    return
                }
            }
            if($Apply){
                Assert-TeamInfrastructureDependencies -SourceRoot $SourceRoot -Stack $stack -Handoffs $handoffs
                if((Get-FileHash $plan.Path -Algorithm SHA256).Hash -cne $plan.Hash){throw 'Saved plan changed; restore stopped.'}
                Invoke-TeamTerraform $SourceRoot $stack @('apply','-input=false','-no-color','-lock-timeout=60s',$plan.Path) | Out-Host
                $report.completed_stacks+=@($stack)
            }
            if($Apply -or $stack -in @('01-network','02-eks')){
                $handoffs[$stack]=Get-TeamInfrastructureHandoff -SourceRoot $SourceRoot -Stack $stack -Network $handoffs['01-network']
                $report.handoffs[$stack]=$handoffs[$stack]
            }
        }
        $report.status=if($Apply){'infrastructure-applied'}else{'preview-complete'}
        Write-Host "Base infrastructure $($report.status). RDS was excluded. Bastion cloud-init, SSH and application readiness require separate verification."
    } catch {
        $report.status='failed'
        Write-Host "Restore stopped at $($report.current_stack). Earlier changes remain; inspect the report and retry with fresh plans."
        throw
    } finally {
        $report.finished_at_utc=[DateTime]::UtcNow.ToString('o')
        [IO.File]::WriteAllText($reportPath,($report | ConvertTo-Json -Depth 30),[Text.UTF8Encoding]::new($false))
        Write-Host "Infrastructure restore report: $reportPath"
    }
}
