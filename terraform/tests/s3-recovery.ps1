$ErrorActionPreference='Stop'
$helper=Join-Path $PSScriptRoot '../scripts/Database-Recovery.ps1'
if(-not (Test-Path $helper)){throw 'S3 recovery orchestration missing'}
. (Join-Path $PSScriptRoot '../scripts/Team-Lifecycle.ps1')
. $helper
$root=Join-Path $env:TEMP ('s3-recovery-test-'+[guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root | Out-Null
$receipt=Join-Path $root 'receipt.json'
'{}' | Set-Content $receipt
function Protect-TeamRun {param([string]$Path)}
function Get-TeamRecoveryData {
    param([string]$Action,[string]$Profile,[string]$Key,[string]$OutputRoot)
    $script:events.Add($Action)
    if($Action -eq 'assert-absent'){
        if($script:case -eq 'existing-db' -or ($script:case -eq 'db-appeared' -and $script:events.Contains('base/apply'))){throw 'DB already exists'}
        return @{absent=$true}
    }
    if($Action -ne 'prepare'){throw 'Unexpected action'}
    $recheck=$script:events.Contains('base/apply')
    if($script:case -eq 'download-fails' -or ($script:case -eq 's3-removed' -and $recheck)){throw 'S3 unavailable'}
    $hash=if($script:case -eq 's3-changed' -and $recheck){'changed'}else{'original'}
    return @{receipt=$receipt;archive_sha256=$hash;manifest_sha256='manifest';source_resource_id='db-old';backup_completed_at=100;key=$Key;verified=$true}
}
function Test-TeamDbInputs {
    param([string]$Settings,[string]$Receipt,[string]$Image)
    $script:events.Add('inputs')
    if($script:case -eq 'inputs-fail'){throw 'No approved key'}
}
function Invoke-TeamLifecycle {
    param([string]$SourceRoot,[string]$Mode,[string]$Profile,[switch]$Apply,[switch]$RebuildInfrastructure,[switch]$RdsOnly,[string]$RestoreReceipt,[string]$DatabaseSettings,[switch]$KeepAppStopped,[switch]$RequireNewDatabase)
    if(-not $Apply -or $Mode -ne 'deploy'){throw 'Wrong lifecycle mode'}
    if($RebuildInfrastructure){
        $script:events.Add('base/apply')
        if($script:case -eq 'base-fails'){throw 'Base restore failed'}
    }elseif($RdsOnly){
        if($RestoreReceipt -ne $receipt -or -not $KeepAppStopped -or -not $RequireNewDatabase){throw 'Lost backup, new-only plan or application stop constraint'}
        $script:events.Add('db/apply')
        if($script:case -eq 'db-fails'){throw 'DB restore failed'}
    }else{throw 'Unexpected scope'}
}
$cases=@('preview','success','rds-only','existing-db','download-fails','inputs-fail','base-fails','s3-removed','s3-changed','db-appeared','db-fails','writers-not-stopped')
foreach($case in $cases){
    $script:case=$case;$script:events=[Collections.Generic.List[string]]::new();$failed=$false
    try{
        Invoke-TeamS3Recovery -SourceRoot $root -Profile test -ArchiveKey ('postgresql/2026/10/14/'+('a'*32)+'/complete.json') -DatabaseSettings 'settings.json' -Apply:($case -ne 'preview') -WritesStopped:($case -ne 'writers-not-stopped') -RdsOnly:($case -eq 'rds-only')
    }catch{$failed=$true}
    $success=$case -in @('preview','success','rds-only')
    if($failed -eq $success){throw "Wrong outcome: $case"}
    if($case -in @('preview','existing-db','download-fails','inputs-fail','writers-not-stopped') -and @($script:events | Where-Object {$_ -like '*/apply'}).Count){throw "Mutation before preflight: $case"}
    if($case -in @('base-fails','s3-removed','s3-changed','db-appeared') -and $script:events.Contains('db/apply')){throw "DB started after failed gate: $case"}
    if($case -eq 'success' -and ($script:events -join ',') -ne 'assert-absent,prepare,inputs,base/apply,assert-absent,prepare,inputs,db/apply'){throw 'Wrong recovery order'}
    if($case -eq 'rds-only' -and ($script:events.Contains('base/apply') -or -not $script:events.Contains('db/apply'))){throw 'RdsOnly touched base infrastructure'}
    Write-Host "PASS $case"
}
Write-Host "$($cases.Count) S3 recovery scenarios passed; no AWS mutations performed."
