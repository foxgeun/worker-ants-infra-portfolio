# S3 selection and the two existing lifecycle phases. Loading performs no I/O.
function Get-TeamRecoveryData {
    param([ValidateSet('list','prepare','assert-absent','check-credentials','apply-verified')][string]$Action,
          [string]$Profile,[string]$Key,[string]$OutputRoot,[switch]$VerifyLocal,[string]$ExpectedSha256,
          [string]$Receipt,[string]$SourceRoot,[string]$DatabaseSettings,[switch]$WritesStopped,[switch]$Airflow)
    $tools=Get-TeamBackupTools
    $arguments=@('-X','utf8',(Join-Path $tools.Root 'scripts/rds_recovery.py'),$Action,'--profile',$Profile)
    if($Key){$arguments+=@('--key',$Key)}
    if($OutputRoot){$arguments+=@('--output-root',$OutputRoot)}
    if($VerifyLocal){$arguments+='--verify-local'}
    if($ExpectedSha256){$arguments+=@('--expected-sha256',$ExpectedSha256)}
    if($Receipt){$arguments+=@('--receipt',$Receipt)}
    if($SourceRoot){$arguments+=@('--source-root',$SourceRoot)}
    if($DatabaseSettings){$arguments+=@('--settings',$DatabaseSettings)}
    if($WritesStopped){$arguments+='--writes-stopped'}
    if($Airflow){$arguments+='--airflow'}
    $raw=@(& $tools.Python @arguments)
    if($LASTEXITCODE -ne 0){throw "S3 recovery $Action failed; no subsequent stage will run."}
    return ($raw -join "`n") | ConvertFrom-Json
}

function Resolve-RecoveryProfile([string]$Profile) {
    $selected=if($Profile){$Profile}elseif($env:AWS_PROFILE){$env:AWS_PROFILE}else{$env:AWS_DEFAULT_PROFILE}
    $before=@{}
    foreach($name in @('AWS_PROFILE','AWS_DEFAULT_PROFILE')){$before[$name]=[Environment]::GetEnvironmentVariable($name,'Process')}
    try {
        foreach($name in $before.Keys){Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue}
        $output=@(& aws configure list-profiles --no-cli-pager)
        if($LASTEXITCODE -ne 0){throw 'Cannot list local AWS profiles; no recovery started.'}
    } finally {
        foreach($name in $before.Keys){
            if($null -eq $before[$name]){Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue}
            else{[Environment]::SetEnvironmentVariable($name,$before[$name],'Process')}
        }
    }
    $profiles=@($output | ForEach-Object {([string]$_).Trim()} | Where-Object {$_} | Select-Object -Unique)
    if($selected){
        if($profiles -cnotcontains $selected){throw 'Selected AWS profile is missing on this PC. Use -Profile with an existing local profile.'}
        return $selected
    }
    if($profiles -ccontains 'default'){return 'default'}
    if($profiles.Count -eq 1){return $profiles[0]}
    throw 'Choose an existing local AWS profile explicitly with -Profile. Credentials are never created or copied.'
}

function Assert-TeamRecoveryEvidence {
    param($Evidence,[string]$Key,[switch]$AllowFileOnly)
    if(-not $Key){throw 'Recovery evidence lacks an exact S3 key.'}
    if($AllowFileOnly -and $Evidence.verified -eq $false -and $Evidence.file_hashes_valid -eq $true -and
       $Evidence.requires_local_verification -eq $true -and $Evidence.key -ceq $Key -and
       ($Evidence.databases -join ',') -ceq 'app,auth,mlflow' -and
       $Evidence.archive_sha256 -cmatch '^[a-f0-9]{64}$'){return}
    if($Evidence.verified -ne $true -or $Evidence.key -cne $Key -or -not $Evidence.receipt -or
       -not (Test-Path -LiteralPath $Evidence.receipt -PathType Leaf)){
        throw 'Selected recovery archive did not produce a verified local receipt.'
    }
}

function Invoke-TeamS3Recovery {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$SourceRoot,[string]$Profile,
          [string]$ArchiveKey,[string]$DatabaseSettings,
          [switch]$Apply,[switch]$WritesStopped,[switch]$RdsOnly)
    $ErrorActionPreference='Stop'
    $PSNativeCommandUseErrorActionPreference=$false
    if($ArchiveKey -and $ArchiveKey -cnotmatch '^postgresql/(shutdown/)?\d{4}/\d{2}/\d{2}/[0-9a-f]{32}/(complete\.json|app-auth-mlflow\.zip)$'){throw 'Choose an exact project S3 backup key.'}
    if($Apply -and -not $WritesStopped){throw 'Stop application writers, jobs and GitOps restarts, then pass -WritesStopped.'}
    $SourceRoot=[IO.Path]::GetFullPath($SourceRoot)
    $base=Join-Path $SourceRoot '.local/s3-recovery'
    New-Item -ItemType Directory -Path $base -Force | Out-Null
    Protect-TeamRun -Path $base
    $operationLock=[IO.File]::Open((Join-Path $base 'operation.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    try {
        $absent=Get-TeamRecoveryData -Action assert-absent -Profile $Profile
        if($absent.absent -ne $true){throw 'Cannot prove the project DB is absent.'}
        $selected=Get-TeamRecoveryData -Action prepare -Profile $Profile -Key $ArchiveKey -OutputRoot $base
        if(-not $ArchiveKey){$ArchiveKey=$selected.key}
        Assert-TeamRecoveryEvidence -Evidence $selected -Key $ArchiveKey -AllowFileOnly
        $inventory=$selected.databases -join ','
        $airflow=$inventory -ceq 'app,auth,mlflow,airflow'
        $multiDb=$airflow -or $inventory -ceq 'app,auth,mlflow'
        if($multiDb){
            $credentials=Get-TeamRecoveryData -Action check-credentials -Profile $Profile -Airflow:$airflow
            if($credentials.credentials_ready -ne $true){throw 'Retained credentials are unavailable; no replacement passwords or DBs will be created.'}
        }
        Write-Host ('Selected backup time (UTC): '+[DateTimeOffset]::FromUnixTimeSeconds([long]$selected.backup_completed_at).UtcDateTime.ToString('s'))
        Write-Host "Selected S3 backup: $ArchiveKey"
        if(-not $Apply){
            if($selected.requires_local_verification){Write-Host 'File hashes passed. Full isolated three-DB verification is deferred until explicit -Apply; no restore has been tested by this preview.'}
            Write-Host 'Recovery preflight passed. No Terraform plan/apply, Secret changes or restore SQL were executed. Use -Apply -WritesStopped to recover the deleted DB.'
            return
        }
        if($selected.requires_local_verification){
            $selected=Get-TeamRecoveryData -Action prepare -Profile $Profile -Key $ArchiveKey -OutputRoot $base -VerifyLocal -ExpectedSha256 $selected.archive_sha256
            Assert-TeamRecoveryEvidence -Evidence $selected -Key $ArchiveKey
        }
        Test-TeamDbInputs -Settings $DatabaseSettings -Receipt $selected.receipt
        if(-not $RdsOnly){
            Invoke-TeamLifecycle -SourceRoot $SourceRoot -Mode deploy -Profile $Profile -Apply -RebuildInfrastructure
        }
        # Infrastructure can take a long time. Do not create the DB if the
        # chosen backup expired/changed or somebody else created that DB.
        $absent=Get-TeamRecoveryData -Action assert-absent -Profile $Profile
        if($absent.absent -ne $true){throw 'Project DB appeared during infrastructure recovery.'}
        $current=Get-TeamRecoveryData -Action prepare -Profile $Profile -Key $ArchiveKey -OutputRoot $base
        Assert-TeamRecoveryEvidence -Evidence $current -Key $ArchiveKey -AllowFileOnly
        $fields=@('archive_sha256','source_resource_id','backup_completed_at')
        if(-not $current.requires_local_verification){$fields+=@('manifest_sha256','package_sha256')}
        foreach($field in $fields){
            if($current.$field -cne $selected.$field){throw 'Selected S3 backup changed during recovery; DB creation blocked.'}
        }
        Test-TeamDbInputs -Settings $DatabaseSettings -Receipt $selected.receipt
        if($multiDb){
            $result=Get-TeamRecoveryData -Action apply-verified -Profile $Profile -Receipt $selected.receipt `
                -SourceRoot $SourceRoot -DatabaseSettings $DatabaseSettings -WritesStopped
            if($result.success -ne $true){throw 'Multi-database restore failed; application rollout remains stopped.'}
        }else{
            Invoke-TeamLifecycle -SourceRoot $SourceRoot -Mode deploy -Profile $Profile -Apply -RdsOnly `
                -RestoreReceipt $selected.receipt -DatabaseSettings $DatabaseSettings -KeepAppStopped -RequireNewDatabase
        }
        Write-Host 'S3 data restore and DB access preparation completed. Application rollout remains with its owner.'
    } finally {
        $operationLock.Dispose()
    }
}
