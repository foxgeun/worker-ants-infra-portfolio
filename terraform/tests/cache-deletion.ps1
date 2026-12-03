$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../scripts/Team-Lifecycle.ps1')

function New-CachePlan {
    return ('{"variables":{"account_id":{"value":"123456789012"},"environment":{"value":"dev"},"project_name":{"value":"worker-ants"}},"resource_changes":[{"address":"aws_elasticache_cluster.redis","mode":"managed","type":"aws_elasticache_cluster","change":{"actions":["delete"],"before":{"cluster_id":"worker-ants-dev-redis","arn":"arn:aws:elasticache:ap-northeast-2:123456789012:cluster:worker-ants-dev-redis","engine":"redis","tags":{"Project":"worker-ants","Environment":"dev"}}}}]}' | ConvertFrom-Json)
}

$cases=@('project-cache','different-address','different-cluster','different-account','different-region','missing-arn','different-engine','different-project','different-environment','missing-tags','missing-before','replace','deploy-delete','serverless','replication-group','database','ecr','mixed-plan')
foreach($case in $cases){
    $plan=New-CachePlan
    $resource=$plan.resource_changes[0]
    $mode='destroy'
    switch($case){
        'different-address' {$resource.address='aws_elasticache_cluster.other'}
        'different-cluster' {$resource.change.before.cluster_id='other-redis'}
        'different-account' {$resource.change.before.arn=$resource.change.before.arn.Replace('123456789012','000000000000')}
        'different-region' {$resource.change.before.arn=$resource.change.before.arn.Replace('ap-northeast-2','ap-southeast-2')}
        'missing-arn' {$resource.change.before.arn=$null}
        'different-engine' {$resource.change.before.engine='memcached'}
        'different-project' {$resource.change.before.tags.Project='other'}
        'different-environment' {$resource.change.before.tags.Environment='prod'}
        'missing-tags' {$resource.change.before.tags=$null}
        'missing-before' {$resource.change.before=$null}
        'replace' {$resource.change.actions=@('delete','create')}
        'deploy-delete' {$mode='deploy'}
        'serverless' {$resource.type='aws_elasticache_serverless_cache'}
        'replication-group' {$resource.type='aws_elasticache_replication_group'}
        'database' {$resource.type='aws_dynamodb_table'}
        'ecr' {$resource.type='aws_ecr_repository'}
        'mixed-plan' {
            $other=(New-CachePlan).resource_changes[0]
            $other.address='aws_elasticache_cluster.other'
            $plan.resource_changes+=@($other)
        }
    }
    $failed=$false
    try {Assert-TeamPlan -Plan $plan -Mode $mode} catch {$failed=$true}
    if($failed -ne ($case -ne 'project-cache')){throw "Unexpected cache deletion guard result: $case (blocked=$failed)"}
    Write-Host "PASS $case"
}
Write-Host "$($cases.Count) cache deletion guard scenarios passed. No AWS commands ran."
