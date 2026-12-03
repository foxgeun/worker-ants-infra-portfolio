[CmdletBinding()]
param([Parameter(Mandatory)][ValidateSet('base','db','destroy','preview-destroy')][string]$Phase,
      [Parameter(Mandatory)][string]$SourceRoot,[string]$Profile='eks-seoul',
      [string]$Settings,[string]$Image,[string]$Receipt,[string]$Checkpoint,
      [string]$BackupRun,[string]$BackupReceipt,[switch]$RequireNewDatabase,[switch]$PlanOnly,[switch]$DiscardData)
$ErrorActionPreference='Stop'
if($Phase -eq 'destroy'){
    if($PlanOnly -or $Checkpoint -cnotmatch '^[0-9a-f]{32}$'){throw 'Applied destroy requires an exact preservation checkpoint; use preview-destroy for a preview.'}
    if($DiscardData -and ($BackupRun -or $BackupReceipt)){throw 'DiscardData cannot be combined with backup run or receipt inputs.'}
    if([bool]$BackupRun -ne [bool]$BackupReceipt){throw 'Preserved backup run and receipt must be supplied together.'}
}elseif($Checkpoint -or $BackupRun -or $BackupReceipt -or $DiscardData){throw 'Checkpoint and data deletion inputs are only valid for the destroy phase.'}
if($RequireNewDatabase -and ($Phase -ne 'db' -or $PlanOnly)){throw 'RequireNewDatabase needs an applied DB phase.'}
if($Receipt -and $Phase -ne 'db'){throw 'A recovery receipt is only valid for the DB phase.'}
. (Join-Path $PSScriptRoot 'Team-Lifecycle.ps1')
Initialize-TeamTools
$options=@{SourceRoot=$SourceRoot;Profile=$Profile}
switch($Phase){
    'base' {Invoke-TeamLifecycle @options -Mode deploy -Apply:(-not $PlanOnly) -RebuildInfrastructure}
    'db' {Invoke-TeamLifecycle @options -Mode deploy -Apply:(-not $PlanOnly) -RdsOnly -KeepAppStopped -RequireNewDatabase:$RequireNewDatabase -DatabaseSettings $Settings -DbClientImage $Image -RestoreReceipt $Receipt}
    'destroy' {Invoke-TeamLifecycle @options -Mode destroy -Apply -WritesStopped -PreservationCheckpoint $Checkpoint -BackupRun $BackupRun -BackupReceipt $BackupReceipt -DatabaseSettings $Settings -DiscardData:$DiscardData}
    'preview-destroy' {Invoke-TeamLifecycle @options -Mode destroy -DatabaseSettings $Settings}
}
