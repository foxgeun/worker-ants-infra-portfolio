$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../scripts/Team-Lifecycle.ps1')
. (Join-Path $PSScriptRoot '../scripts/Safe-Destroy.ps1')

# These tests only validate in-memory plans. No AWS/Terraform calls are allowed.
function aws { throw 'Unexpected AWS call in retained-IP plan tests.' }
function terraform { throw 'Unexpected Terraform call in retained-IP plan tests.' }
function Expect-Blocked([scriptblock]$Action, [string]$Message) {
    try { & $Action } catch {
        if ($_.Exception.Message -like "*$Message*") { return }
        throw
    }
    throw "FAIL: expected rejection: $Message"
}
function New-TestPlan([string]$Allocation, [string]$Address, [string]$Action='delete') {
    return [pscustomobject]@{
        format_version='1.2'; errored=$false
        variables=@{account_id=@{value='123456789012'};project_name=@{value='worker-ants'};environment=@{value='dev'}}
        resource_changes=@(@{
            mode='managed'; type='aws_eip'; address='aws_eip.management'
            change=@{actions=@($Action);before=@{id=$Allocation;public_ip=$Address};after=$null}
        })
    }
}
$retained='eipalloc-093fad2778db17934'
$plan=New-TestPlan $retained 'x.x.x.x'
$state=[pscustomobject]@{version=4;resources=@(@{mode='managed';type='aws_eip';instances=@(@{attributes=@{id=$retained}})})}
Expect-Blocked { Assert-TeamPlan $plan 'destroy' } 'retained management IP'
Expect-Blocked { Assert-DestroyPlan $plan $state '07-management' } 'retained management IP'

# A transferred/staging allocation has a different ID but must be equally protected.
$newId='eipalloc-0123456789abcdef0'
$newPlan=New-TestPlan $newId '203.0.113.20'
$newPlan.variables.management_eip_allocation_id=@{value=$newId}
$newState=[pscustomobject]@{version=4;resources=@(@{mode='managed';type='aws_eip';instances=@(@{attributes=@{id=$newId}})})}
Expect-Blocked { Assert-TeamPlan $newPlan 'destroy' } 'retained management IP'
Expect-Blocked { Assert-DestroyPlan $newPlan $newState '07-management' } 'retained management IP'
# Identity remains protected even if an older state has an unexpected address.
$plan.resource_changes[0].address='aws_eip.old_bastion'
Expect-Blocked { Assert-TeamPlan $plan 'destroy' } 'retained management IP'
Expect-Blocked { Assert-DestroyPlan $plan $state '07-management' } 'retained management IP'

# NAT IPs are still disposable; the association may be removed on host teardown.
$nat=New-TestPlan 'eipalloc-nat' '203.0.113.10'
$nat.resource_changes[0].address='aws_eip.nat'
$natState=[pscustomobject]@{version=4;resources=@(@{mode='managed';type='aws_eip';instances=@(@{attributes=@{id='eipalloc-nat'}})})}
Assert-TeamPlan $nat 'destroy'
Assert-DestroyPlan $nat $natState '01-network'
$association=New-TestPlan 'eipassoc-bastion' ''
$association.resource_changes[0].type='aws_eip_association'
$association.resource_changes[0].address='aws_eip_association.management'
$associationState=[pscustomobject]@{version=4;resources=@(@{mode='managed';type='aws_eip_association';instances=@(@{attributes=@{id='eipassoc-bastion'}})})}
Assert-TeamPlan $association 'destroy'
Assert-DestroyPlan $association $associationState '07-management'

$planPath=Join-Path $env:TEMP ('retained-ip-' + [guid]::NewGuid().ToString('N') + '.plan')
try {
    'mock reviewed plan' | Set-Content -LiteralPath $planPath
    $forget=New-TestPlan $retained 'x.x.x.x' 'forget'
    $forget | Add-Member configuration @{root_module=@{resources=@(@{mode='data';type='aws_eip';address='data.aws_eip.management';expressions=@{id=@{constant_value=$retained}}})}}
    $forget | Add-Member planned_values @{root_module=@{resources=@(@{mode='managed';address='aws_eip_association.management';values=@{allocation_id=$retained}})};outputs=@{handoff=@{value=@{public_ip='x.x.x.x'}}}}
    $item=[pscustomobject]@{Stack='07-management';Path=$planPath;Hash=(Get-FileHash $planPath -Algorithm SHA256).Hash;Document=$forget}
    Assert-TeamPlan $forget 'deploy'
    Assert-TeamPlanSet @($item) 'deploy'
    $variableForget=New-TestPlan $newId '203.0.113.20' 'forget'
    $variableForget.variables.management_eip_allocation_id=@{value=$newId}
    $variableForget | Add-Member configuration @{root_module=@{resources=@(@{mode='data';type='aws_eip';address='data.aws_eip.management';expressions=@{id=@{references=@('var.management_eip_allocation_id')}}})}}
    $variableForget | Add-Member planned_values @{root_module=@{resources=@(@{mode='managed';address='aws_eip_association.management';values=@{allocation_id=$newId}})};outputs=@{handoff=@{value=@{public_ip='203.0.113.20'}}}}
    $variableItem=[pscustomobject]@{Stack='07-management';Path=$planPath;Hash=$item.Hash;Document=$variableForget}
    Assert-TeamPlanSet @($variableItem) 'deploy'
    $variableForget.variables.management_eip_allocation_id.value='eipalloc-fffffffffffffffff'
    Expect-Blocked { Assert-TeamPlanSet @($variableItem) 'deploy' } 'retained management IP'
    $forget.configuration.root_module.resources[0].expressions.id.constant_value='eipalloc-other'
    Expect-Blocked { Assert-TeamPlanSet @($item) 'deploy' } 'retained management IP'
    $forget.configuration.root_module.resources[0].expressions.id.constant_value=$retained
    $forget.resource_changes[0].change.before.public_ip='203.0.113.99'
    Expect-Blocked { Assert-TeamPlanSet @($item) 'deploy' } 'retained management IP'
    $forget.resource_changes[0].change.before.public_ip='x.x.x.x'
    $forget.resource_changes[0].change.before.id='eipalloc-other'
    Expect-Blocked { Assert-TeamPlanSet @($item) 'deploy' } 'retained management IP'
    $forget.resource_changes[0].change.before.id=$retained
    $forget.planned_values.root_module.resources[0].values.allocation_id='eipalloc-other'
    Expect-Blocked { Assert-TeamPlanSet @($item) 'deploy' } 'retained management IP'
    $forget.planned_values.root_module.resources[0].values.allocation_id=$retained
    $forget.planned_values.outputs.handoff.value.public_ip='203.0.113.99'
    Expect-Blocked { Assert-TeamPlanSet @($item) 'deploy' } 'retained management IP'
} finally {
    Remove-Item -LiteralPath $planPath -ErrorAction SilentlyContinue
}
Write-Host 'PASS: retained IP migration, deletion protection, NAT deletion and association teardown.'
