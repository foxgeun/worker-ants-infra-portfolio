$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../scripts/Safe-Destroy.ps1')
. (Join-Path $PSScriptRoot '../scripts/Base-RuntimeCleanup.ps1')
$lockedText=Get-Content -LiteralPath (Join-Path $PSScriptRoot '../stacks/02-eks/.terraform.lock.hcl') -Raw
$locked=Get-BaseLockedProviders $lockedText
if($locked.Count -ne 6 -or $locked.aws.version -cne '= 6.69.1' -or $locked.helm.version -cne '= 2.12.1'){throw 'All original provider versions must stay pinned during the temporary handoff'}
Assert-BaseProviderSelection $lockedText $lockedText
foreach($modified in @($lockedText.Replace('6.69.1','6.69.2'),$lockedText.Replace('hashicorp/helm','foreign/helm'))){
    $blocked=$false;try{Assert-BaseProviderSelection $lockedText $modified}catch{$blocked=$true}
    if(-not $blocked){throw 'Temporary init accepted changed provider versions or sources'}
}
foreach($pair in @(@('{"a":[1,2]}','{"a":[9,8]}'),@('{"a":["one","two"]}','{"a":["six","ten"]}'))){
    if((ConvertTo-BaseStableJson (ConvertFrom-Json $pair[0])) -ceq (ConvertTo-BaseStableJson (ConvertFrom-Json $pair[1]))){throw 'Canonical comparison discarded scalar array values'}
}
$state=[pscustomobject]@{version=4;lineage='fixture';serial=3;outputs=[pscustomobject]@{handoff=@{value=@{subnets=@('a','c')};type=@('object',@{subnets=@('tuple',@('string','string'))});sensitive=$false}};resources=@(
    [pscustomobject]@{mode='managed';type='helm_release';name='external_dns';instances=@(@{attributes=@{id='external-dns';name='external-dns';namespace='kube-system';chart='external-dns';repository='https://kubernetes-sigs.github.io/external-dns/';version='1.23.0';disable_webhooks=$false;values=@('never-forward-this-value')}})},
    [pscustomobject]@{mode='managed';type='aws_eks_cluster';name='this';instances=@(@{attributes=@{id='worker-ants-dev'}})})}
$states=@{'02-eks'=$state}
$stacks=@('02-eks')
$header=@(Get-BaseHelmReleases $states)
if($header.Count -ne 1 -or ($header | ConvertTo-Json -Compress) -match 'never-forward'){throw 'Unsafe Helm header'}
$config=New-BaseHelmForgetConfiguration $state
if($config.removed[0].from -cne 'helm_release.external_dns' -or $config.removed[0].lifecycle.destroy -ne $false){throw 'Wrong forget configuration'}
if($config.output.handoff.value -cne '${var.preserved_0}' -or $config.variable.preserved_0.type -cne 'object({subnets=tuple([string,string])})'){throw 'Lost output type/value binding'}
$plan=[pscustomobject]@{errored=$false;resource_changes=@(@{mode='managed';address='helm_release.external_dns';type='helm_release';change=@{actions=@('forget');before=$state.resources[0].instances[0].attributes}})}
Assert-BaseHelmForgetPlan $plan $state
$state.resources[0].instances[0].index_key=0
$header=@(Get-BaseHelmReleases $states)
if($header.Count -ne 1){throw 'Counted ExternalDNS not recognized'}
$plan.resource_changes[0].address='helm_release.external_dns[0]'
Assert-BaseHelmForgetPlan $plan $state
foreach($index in @(1,'0','foreign')){
    $state.resources[0].instances[0].index_key=$index
    $blocked=$false;try{Get-BaseHelmReleases $states}catch{$blocked=$true}
    if(-not $blocked){throw 'Accepted unreviewed Helm index'}
}
$state.resources[0].instances[0].Remove('index_key')
$plan.resource_changes[0].address='helm_release.external_dns'
foreach($action in @('delete','update','create')){
    $plan.resource_changes[0].change.actions=@($action)
    $blocked=$false;try{Assert-BaseHelmForgetPlan $plan $state}catch{$blocked=$true}
    if(-not $blocked){throw "Accepted non-forget action $action"}
}
$after=$state | ConvertTo-Json -Depth 50 | ConvertFrom-Json
$after.serial=4;$after.resources=@($after.resources | Where-Object type -ne 'helm_release')
Assert-BaseHelmForgottenState $state $after
$after.outputs.handoff.value.subnets[0]='changed'
$blocked=$false;try{Assert-BaseHelmForgottenState $state $after}catch{$blocked=$true}
if(-not $blocked){throw 'Lost handoff outputs without blocking'}
$state.resources[0].instances[0].attributes.name='foreign'
$blocked=$false;try{Get-BaseHelmReleases $states}catch{$blocked=$true}
if(-not $blocked){throw 'Accepted foreign Helm release'}
Write-Host 'RESULT private Helm guards passed; no tools or AWS calls.'
