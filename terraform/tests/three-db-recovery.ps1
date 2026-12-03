# All transports/lifecycle functions below are replaced. No AWS/SQL/Docker calls.
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../scripts/Database-Recovery.ps1')
$root=Join-Path $env:TEMP ('three-db-recovery-'+[guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root | Out-Null
$fixtureReceipt=Join-Path $root 'receipt.json';'{}' | Set-Content $fixtureReceipt
$backupKey='postgresql/shutdown/2026/11/02/'+('a'*32)+'/app-auth-mlflow.zip'
function Protect-TeamRun {param([string]$Path)}
function Get-TeamRecoveryData {
    param([string]$Action,[string]$Profile,[string]$Key,[string]$OutputRoot,[switch]$VerifyLocal,
          [string]$ExpectedSha256,[string]$Receipt,[string]$SourceRoot,[string]$DatabaseSettings,[switch]$WritesStopped,[switch]$Airflow)
    $stage=if($VerifyLocal){'verify'}else{$Action};$script:events.Add($stage)
    switch($Action){
        'assert-absent' {if($script:case -eq 'existing'){throw 'DB exists'};return @{absent=$true}}
        'check-credentials' {
            if($Airflow.IsPresent -ne ($script:case -like 'four-*')){throw 'Airflow keys required only for four-DB backup'}
            if($script:case -in @('missing-password','four-missing-keys')){throw 'Missing retained credentials'}
            return @{credentials_ready=$true}
        }
        'apply-verified' {
            if($Receipt -ne $fixtureReceipt -or -not $WritesStopped){throw 'Lost verified receipt or stop guard'}
            if($script:case -eq 'restore-failure'){throw 'MLflow failed'}
            return @{success=$true}
        }
        'prepare' {
            $keyForCase=if($script:case -like 'four-*'){$backupKey -replace 'app-auth-mlflow\.zip$','complete.json'}else{$backupKey}
            if($Key -and $Key -cne $keyForCase){throw 'Wrong selected key'}
            if($script:case -like 'four-*'){
                if($VerifyLocal){throw 'Portable archive already has verified restore evidence'}
                $package=if($script:case -eq 'four-changed' -and $script:events.Contains('base')){'e'*64}else{'d'*64}
                return @{key=$keyForCase;verified=$true;databases=@('app','auth','mlflow','airflow');receipt=$fixtureReceipt;
                         requires_local_verification=$false;archive_sha256=('a'*64);manifest_sha256=('b'*64);package_sha256=$package;
                         source_resource_id='db-old';backup_completed_at=100}
            }
            if($VerifyLocal -and $ExpectedSha256 -cne ('a'*64)){throw 'Unpinned verification'}
            if($VerifyLocal -and $script:case -eq 'verify-failure'){throw 'Isolated verification failed'}
            $sha=if($script:case -eq 'changed' -and $script:events.Contains('base')){'b'*64}else{'a'*64}
            $r=@{key=$backupKey;verified=[bool]$VerifyLocal;databases=@('app','auth','mlflow');file_hashes_valid=$true;
                 requires_local_verification=(-not $VerifyLocal);archive_sha256=$sha;source_resource_id='db-old';backup_completed_at=100}
            if($VerifyLocal){$r.receipt=$fixtureReceipt;$r.manifest_sha256='manifest'}
            return $r
        }
        default {throw 'Unexpected helper action'}
    }
}
function Test-TeamDbInputs {param([string]$Settings,[string]$Receipt);if($Receipt -ne $fixtureReceipt){throw 'Wrong receipt'};$script:events.Add('inputs')}
function Invoke-TeamLifecycle {
    param([string]$SourceRoot,[string]$Mode,[string]$Profile,[switch]$Apply,[switch]$RebuildInfrastructure)
    if(-not $Apply -or -not $RebuildInfrastructure){throw 'Only base restore can be called directly'}
    $script:events.Add('base')
}
try {
    foreach($case in @('preview','success','rds-only','existing','missing-password','verify-failure','changed','restore-failure','writers-active','four-db','four-changed','four-missing-keys')){
        $script:case=$case;$script:events=[Collections.Generic.List[string]]::new();$failed=$false
        try {Invoke-TeamS3Recovery -SourceRoot $root -Profile fixture -Apply:($case -ne 'preview') -WritesStopped:($case -ne 'writers-active') -RdsOnly:($case -eq 'rds-only')}
        catch {$failed=$true;$failureMessage=$_.Exception.Message}
        if($failed -eq ($case -in @('preview','success','rds-only','four-db'))){throw "Unexpected outcome: $case $failureMessage"}
        if($case -eq 'preview' -and ($script:events -join ',') -cne 'assert-absent,prepare,check-credentials'){throw 'Preview ran verification or lifecycle'}
        if($case -eq 'success' -and ($script:events -join ',') -cne 'assert-absent,prepare,check-credentials,verify,inputs,base,assert-absent,prepare,inputs,apply-verified'){throw 'Verification must precede every Terraform apply'}
        if($case -in @('missing-password','verify-failure','existing','writers-active') -and $script:events.Contains('base')){throw 'Creation began after failed prerequisite'}
        if($case -eq 'changed' -and $script:events.Contains('apply-verified')){throw 'DB creation began after changed backup'}
        if($case -eq 'four-db' -and -not $script:events.Contains('apply-verified')){throw 'Airflow DB recovery was skipped'}
        if($case -eq 'four-changed' -and $script:events.Contains('apply-verified')){throw 'DB creation began after changed four-DB backup'}
        if($case -eq 'four-missing-keys' -and $script:events.Contains('base')){throw 'Creation began after missing Airflow keys'}
        Write-Host "PASS DB recovery $case"
    }
    # Profile lookup never logs in or creates a profile; authentication/account is
    # checked by the read-only helper next, before any Terraform stage.
    function aws {
        param([Parameter(ValueFromRemainingArguments=$true)]$Arguments)
        if($env:AWS_PROFILE -or $env:AWS_DEFAULT_PROFILE){throw 'Profile discovery must not resolve a possibly stale environment profile'}
        $global:LASTEXITCODE=0;return @('default','personal')
    }
    $savedProfile=$env:AWS_PROFILE;$savedDefault=$env:AWS_DEFAULT_PROFILE
    try {
        Remove-Item Env:AWS_PROFILE,Env:AWS_DEFAULT_PROFILE -ErrorAction SilentlyContinue
        if((Resolve-RecoveryProfile '') -cne 'default'){throw 'Default profile was not portable'}
        if((Resolve-RecoveryProfile 'personal') -cne 'personal'){throw 'Explicit local profile lost'}
        $env:AWS_PROFILE='personal'
        if((Resolve-RecoveryProfile '') -cne 'personal' -or $env:AWS_PROFILE -cne 'personal'){throw 'Environment profile lost'}
        Remove-Item Env:AWS_PROFILE
        $failed=$false;try {Resolve-RecoveryProfile 'team-sydney' | Out-Null}catch{$failed=$true}
        if(-not $failed){throw 'Missing profile silently changed'}
    } finally {$env:AWS_PROFILE=$savedProfile;$env:AWS_DEFAULT_PROFILE=$savedDefault}
    Write-Host 'PASS local profile selection; no authentication or infrastructure changes'
} finally {
    $resolved=[IO.Path]::GetFullPath($root);$tempRoot=[IO.Path]::GetFullPath($env:TEMP).TrimEnd('\','/')+[IO.Path]::DirectorySeparatorChar
    if(-not $resolved.StartsWith($tempRoot,[StringComparison]::OrdinalIgnoreCase) -or (Split-Path -Leaf $resolved) -notlike 'three-db-recovery-*'){throw 'Unsafe test cleanup path'}
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
