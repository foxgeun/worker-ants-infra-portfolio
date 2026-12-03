[CmdletBinding()]
param([ValidateSet('deploy','destroy')][string]$Mode='deploy')
$ErrorActionPreference='Stop'
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('entrypoint-contract-'+[guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path (Join-Path $fixture 'scripts') -Force | Out-Null
$entry=if($Mode -eq 'deploy'){'deploy-with-db.ps1'}else{'destroy-with-db-backup.ps1'}
Copy-Item -LiteralPath (Join-Path $PSScriptRoot "../$entry") -Destination $fixture
@'
function Initialize-TeamTools { $global:ContractInitialized++ }
function Invoke-TeamLifecycle {
    param([string]$SourceRoot,[string]$Mode,[string]$Profile,[switch]$Apply,[switch]$RdsOnly,
          [switch]$MonitoringOnly,[switch]$RebuildInfrastructure,[switch]$InfrastructureOnly,
          [switch]$KeepAppStopped,[string]$RestoreReceipt,[string]$DatabaseSettings,[string]$DbClientImage)
    $global:ContractCall=@{}+$PSBoundParameters
    if($global:ContractFailure){throw 'injected lifecycle failure'}
}
'@ | Set-Content -LiteralPath (Join-Path $fixture 'scripts/Team-Lifecycle.ps1')
@'
[CmdletBinding()]
param([string]$Profile,[switch]$Apply,[switch]$PlanOnly)
$global:ContractCall=@{}+$PSBoundParameters
if($global:ContractFailure){throw 'injected lifecycle failure'}
'@ | Set-Content -LiteralPath (Join-Path $fixture 'destroy-all.ps1')
'throw "DB wrapper must call the guarded DB lifecycle, not deploy-all.ps1"' |
    Set-Content -LiteralPath (Join-Path $fixture 'deploy-all.ps1')
function aws {throw 'No AWS calls allowed in entrypoint tests'}
function terraform {throw 'No Terraform calls allowed in entrypoint tests'}
function Require($Condition,[string]$Message){if(-not $Condition){throw $Message}}
function Expect-Failure([scriptblock]$Action,[string]$Message){
    $caught=$false
    try {& $Action} catch {if($_.Exception.Message -notlike "*$Message*"){throw};$caught=$true}
    Require $caught "Expected failure: $Message"
}
$before=(Get-Location).Path
try {
    $path=Join-Path $fixture $entry
    $global:ContractFailure=$false;$global:ContractInitialized=0;$global:ContractCall=$null
    & $path -Profile 'test-team'
    Require ($global:ContractCall -and -not $global:ContractCall.Apply) 'Default must remain preview'
    Require ($global:ContractCall.Profile -eq 'test-team') 'Selected profile lost'
    if($Mode -eq 'deploy'){
        Require ($global:ContractCall.Mode -eq 'deploy' -and $global:ContractCall.SourceRoot -eq $fixture) 'DB lifecycle source/scope lost'
        Require ($global:ContractInitialized -eq 1) 'Tools not initialized'
        $options=@{Profile='test-team';Apply=$true;RdsOnly=$true;KeepAppStopped=$true;RestoreReceipt='receipt with spaces.json';DatabaseSettings='settings with spaces.json';DbClientImage='client@sha256:test'}
        & $path @options
        foreach($key in $options.Keys){Require ($global:ContractCall[$key] -eq $options[$key]) "Lost option $key"}
        & $path -PlanOnly -MonitoringOnly
        Require (-not $global:ContractCall.Apply -and $global:ContractCall.MonitoringOnly) 'Monitoring preview changed scope'
        & $path -RebuildInfrastructure -PlanOnly
        Require (-not $global:ContractCall.Apply -and $global:ContractCall.RebuildInfrastructure) 'Infrastructure preview changed scope'
        & $path -Apply:$false -RdsOnly
        Require (-not $global:ContractCall.Apply -and $global:ContractCall.RdsOnly) 'Explicit false Apply ignored'
        $global:ContractInitialized=0;$global:ContractCall=$null
        Expect-Failure {& $path -Apply -PlanOnly} 'Choose -PlanOnly or -Apply'
        Require (-not $global:ContractCall -and $global:ContractInitialized -eq 0) 'Conflicting flags reached lifecycle'
    }else{
        & $path -Profile 'test-team' -Apply
        Require ($global:ContractCall.Apply -and $global:ContractCall.Profile -eq 'test-team') 'Base deletion delegation lost'
        foreach($unsupported in @('RdsOnly','WritesStopped','DatabaseSettings')){
            $global:ContractCall=$null
            $options=@{};$options[$unsupported]=if($unsupported -eq 'DatabaseSettings'){'settings.json'}else{$true}
            Expect-Failure {& $path @options} 'no longer supports DB operations'
            Require (-not $global:ContractCall) 'Unsupported DB cleanup reached base deletion'
        }
    }
    $global:ContractFailure=$true
    Expect-Failure {& $path -Profile 'test-team'} 'injected lifecycle failure'
    Require ((Get-Location).Path -eq $before) 'Caller working directory changed'
    Write-Host "PASS ${entry}: preview, explicit scope/profile, unsupported/conflicting options and failure propagation"
} finally {
    $resolved=[IO.Path]::GetFullPath($fixture)
    $tempRoot=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
    if(-not $resolved.StartsWith($tempRoot,[StringComparison]::OrdinalIgnoreCase) -or (Split-Path -Leaf $resolved) -notlike 'entrypoint-contract-*'){throw 'Unsafe test cleanup path'}
    Remove-Item -LiteralPath $resolved -Recurse -Force
    Remove-Variable ContractFailure,ContractInitialized,ContractCall -Scope Global -ErrorAction SilentlyContinue
}
