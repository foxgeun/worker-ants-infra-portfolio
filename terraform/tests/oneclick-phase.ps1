$ErrorActionPreference='Stop'
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('oneclick-phase-'+[guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $fixture -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $PSScriptRoot '../scripts/Invoke-OneClickPhase.ps1') -Destination $fixture
@'
function Initialize-TeamTools {$global:OneClickPhaseInit++}
function Invoke-TeamLifecycle {
    param([string]$SourceRoot,[string]$Mode,[string]$Profile,[switch]$Apply,[switch]$RdsOnly,
          [switch]$RebuildInfrastructure,[switch]$KeepAppStopped,[switch]$RequireNewDatabase,
          [switch]$WritesStopped,[string]$DatabaseSettings,[string]$DbClientImage,[string]$RestoreReceipt,
          [string]$PreservationCheckpoint,[string]$BackupRun,[string]$BackupReceipt,[switch]$DiscardData)
    $global:OneClickPhaseCall=@{}+$PSBoundParameters
    if($global:OneClickPhaseFail){throw 'injected phase failure'}
}
'@ | Set-Content -LiteralPath (Join-Path $fixture 'Team-Lifecycle.ps1')
$entry=Join-Path $fixture 'Invoke-OneClickPhase.ps1'
try{
    $global:OneClickPhaseInit=0;$global:OneClickPhaseFail=$false
    & $entry -Phase base -SourceRoot $fixture -Profile selected -Settings 'settings.json' -Image 'image@sha256:test'
    if(-not $global:OneClickPhaseCall.Apply -or -not $global:OneClickPhaseCall.RebuildInfrastructure -or $global:OneClickPhaseCall.DatabaseSettings -or $global:OneClickPhaseCall.DbClientImage){throw 'Base phase did not isolate infrastructure restore'}
    & $entry -Phase base -SourceRoot $fixture -Profile selected -PlanOnly
    if($global:OneClickPhaseCall.Apply){throw 'Base preview applied changes'}
    Write-Host 'PASS base phase applies or previews dependency-ordered infrastructure'
    & $entry -Phase db -SourceRoot $fixture -Profile selected -Settings 'settings.json' -Image 'image@sha256:test' -Receipt 'receipt.json' -RequireNewDatabase
    $call=$global:OneClickPhaseCall
    if(-not $call.Apply -or -not $call.RdsOnly -or -not $call.KeepAppStopped -or -not $call.RequireNewDatabase -or $call.RestoreReceipt -ne 'receipt.json' -or $call.DatabaseSettings -ne 'settings.json' -or $call.DbClientImage -ne 'image@sha256:test'){throw 'DB phase lost recovery or paused-app scope'}
    Write-Host 'PASS DB phase preserves exact recovery receipt and keeps writers paused'
    & $entry -Phase db -SourceRoot $fixture -Profile selected -Settings 'settings.json' -RequireNewDatabase
    $call=$global:OneClickPhaseCall
    if(-not $call.Apply -or -not $call.RdsOnly -or -not $call.KeepAppStopped -or -not $call.RequireNewDatabase -or $call.RestoreReceipt){throw 'Empty DB phase lost the create-only guard or invented a recovery receipt'}
    Write-Host 'PASS fresh DB phase requests create-only deployment without a recovery receipt'
    & $entry -Phase destroy -SourceRoot $fixture -Profile selected -Checkpoint ('a'*32) -BackupRun ('b'*32) -BackupReceipt 'backup.json' -Settings 'settings.json'
    $call=$global:OneClickPhaseCall
    if(-not $call.Apply -or $call.Mode -ne 'destroy' -or -not $call.WritesStopped -or $call.RdsOnly -or $call.PreservationCheckpoint -ne ('a'*32) -or $call.BackupRun -ne ('b'*32) -or $call.BackupReceipt -ne 'backup.json'){throw 'Destroy phase lost the verified preservation scope'}
    Write-Host 'PASS destroy phase forwards checkpoint and preserved backup without prompting'
    & $entry -Phase destroy -SourceRoot $fixture -Profile selected -Checkpoint ('a'*32) -DiscardData -Settings 'settings.json'
    $call=$global:OneClickPhaseCall
    if(-not $call.DiscardData -or -not $call.Apply -or -not $call.WritesStopped -or $call.PreservationCheckpoint -ne ('a'*32) -or $call.BackupRun -or $call.BackupReceipt){throw 'Discard phase lost its checkpoint or invented a backup'}
    Write-Host 'PASS discard phase requires a checkpoint and forwards no backup receipt'
    & $entry -Phase preview-destroy -SourceRoot $fixture -Profile selected
    if($global:OneClickPhaseCall.Mode -ne 'destroy' -or $global:OneClickPhaseCall.Apply -or $global:OneClickPhaseCall.PreservationCheckpoint){throw 'Destroy preview applied or claimed a checkpoint'}
    Write-Host 'PASS destroy preview cannot apply changes'
    foreach($options in @(
        @{Phase='destroy'},
        @{Phase='destroy';Checkpoint='../wrong'},
        @{Phase='destroy';Checkpoint=('a'*32);BackupRun=('b'*32)},
        @{Phase='destroy';Checkpoint=('a'*32);PlanOnly=$true},
        @{Phase='base';Checkpoint=('a'*32)},
        @{Phase='destroy';DiscardData=$true},
        @{Phase='destroy';DiscardData=$true;Checkpoint=('a'*32);PlanOnly=$true},
        @{Phase='destroy';DiscardData=$true;Checkpoint=('a'*32);BackupRun=('b'*32);BackupReceipt='backup.json'},
        @{Phase='destroy';DiscardData=$true;Checkpoint=('a'*32);Receipt='restore.json'},
        @{Phase='preview-destroy';DiscardData=$true},
        @{Phase='base';DiscardData=$true},
        @{Phase='db';DiscardData=$true},
        @{Phase='base';RequireNewDatabase=$true},
        @{Phase='db';RequireNewDatabase=$true;PlanOnly=$true},
        @{Phase='db';RequireNewDatabase=$true;Receipt='receipt.json';PlanOnly=$true}
    )){
        $caught=$false;$global:OneClickPhaseCall=$null;$before=$global:OneClickPhaseInit
        try{& $entry -SourceRoot $fixture @options}catch{$caught=$true}
        if(-not $caught -or $global:OneClickPhaseCall -or $global:OneClickPhaseInit -ne $before){throw 'Invalid internal phase arguments reached tools or lifecycle'}
    }
    Write-Host 'PASS invalid checkpoint and recovery combinations fail before tool initialization'
    $global:OneClickPhaseFail=$true;$caught=$false
    try{& $entry -SourceRoot $fixture -Phase base}catch{$caught=$true}
    if(-not $caught){throw 'Phase failure was swallowed'}
    Write-Host 'PASS phase errors propagate to the coordinator'
}finally{
    foreach($name in @('OneClickPhaseCall','OneClickPhaseFail','OneClickPhaseInit')){Remove-Variable -Name $name -Scope Global -ErrorAction SilentlyContinue}
    $resolved=[IO.Path]::GetFullPath($fixture)
    $tempRoot=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')+'\'
    if(-not $resolved.StartsWith($tempRoot,[StringComparison]::OrdinalIgnoreCase) -or (Split-Path -Leaf $resolved) -notlike 'oneclick-phase-*'){throw 'Unexpected fixture cleanup path'}
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
