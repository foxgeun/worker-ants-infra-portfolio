[CmdletBinding()]
param([string]$SourceRoot,[string]$Profile,[string]$ArchiveKey,
      [string]$DatabaseSettings,[switch]$Apply,[switch]$WritesStopped,[switch]$RdsOnly,[switch]$Interactive)
$ErrorActionPreference='Stop'
# Windows PowerShell 5.1 -File does not populate PSScriptRoot in parameter defaults.
if(-not $SourceRoot){$SourceRoot=$PSScriptRoot}
. (Join-Path $PSScriptRoot 'scripts/Team-Lifecycle.ps1')
. (Join-Path $PSScriptRoot 'scripts/Database-Recovery.ps1')
Initialize-TeamTools
$Profile=Resolve-RecoveryProfile $Profile
if($Interactive){
    if($Apply -or $WritesStopped){throw 'Interactive chooses preview/apply itself; do not combine apply flags.'}
    if(-not $ArchiveKey){Write-Host 'The latest complete App+Auth+MLflow shutdown backup will be selected by source backup time.'}
    Write-Host '1. Check recovery prerequisites only (default)'
    Write-Host '2. Recreate the deleted DB and restore the selected S3 backup'
    $choice=Read-Host 'Choose 1 or 2'
    if($choice -eq '2'){
        $answer=Read-Host 'Stop all DB writers/jobs/GitOps restarts first. Type RESTORE to confirm'
        if($answer -cne 'RESTORE'){throw 'Recovery cancelled.'}
        $Apply=$true;$WritesStopped=$true
    }elseif($choice -notin @('1','')){throw 'Unknown action; recovery cancelled.'}
}
Invoke-TeamS3Recovery -SourceRoot $SourceRoot -Profile $Profile -ArchiveKey $ArchiveKey -DatabaseSettings $DatabaseSettings `
    -Apply:$Apply -WritesStopped:$WritesStopped -RdsOnly:$RdsOnly
