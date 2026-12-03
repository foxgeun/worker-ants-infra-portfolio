$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../scripts/Team-Lifecycle.ps1')
$fixture=Join-Path $env:TEMP ('shutdown-hook-'+[guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path (Join-Path $fixture 'scripts') -Force | Out-Null
New-Item -ItemType File -Path (Join-Path $fixture 'scripts/rds_shutdown.py') | Out-Null
$receipt=Join-Path $fixture 'receipt.json'
'{}' | Set-Content $receipt
function Get-TeamBackupTools {return @{Python='Invoke-FakePython';Root=$fixture;Helper='SHOULD-NOT-USE-LOCAL-ONLY-BACKUP'}}
function Invoke-FakePython {
    $global:LASTEXITCODE=0
    $script:commands+=,@($args)
    if($script:scenario -eq 'prepare-fails' -and $args[3] -eq 'prepare'){$global:LASTEXITCODE=1;return}
    if($script:scenario -eq 'verify-fails' -and $args[3] -eq 'verify'){$global:LASTEXITCODE=1;return}
    if($args[2] -notlike '*rds_shutdown.py'){throw 'Shutdown bypassed the S3 helper'}
    if($args[3] -eq 'prepare'){return $receipt}
    if($args[3] -eq 'verify'){return 'Remote backup verified'}
    throw 'Unexpected command'
}
foreach($case in @('success','prepare-fails','verify-fails')){
    $script:scenario=$case;$script:commands=@();$continued=$false;$failed=$false
    try {
        $result=Invoke-TeamBackup -Profile test -RunId test-invocation -Settings test-settings.json
        Assert-TeamBackupReceipt -Profile test -RunId test-invocation -Receipt $result
        $continued=$true
    }catch{$failed=$true}
    if($case -eq 'success'){
        if(-not $continued -or $failed){throw 'Verified S3 backup did not release the gate'}
        if($script:commands.Count -ne 2 -or $script:commands[0][3] -ne 'prepare' -or $script:commands[1][3] -ne 'verify'){throw 'Wrong gate sequence'}
        if($script:commands[0] -notcontains 'test-settings.json' -or $script:commands[1] -notcontains $receipt){throw 'Settings or selected receipt lost'}
    }elseif($continued -or -not $failed){throw "S3 failure allowed continuation: $case"}
    Write-Host "PASS $case"
}
Write-Host '3 real PowerShell hook scenarios passed; no AWS commands were executed.'
