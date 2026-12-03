$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../scripts/Team-Lifecycle.ps1')
. (Join-Path $PSScriptRoot '../scripts/OneClick-Lifecycle.ps1')
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('oneclick-bridge-'+[guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path (Join-Path $fixture 'scripts') -Force | Out-Null
New-Item -ItemType File -Path (Join-Path $fixture 'scripts/oneclick.py') | Out-Null
$script:events=[Collections.Generic.List[string]]::new()
$script:commands=@()
$script:failProtect=$false
$script:failPython=$false
function Get-TeamBackupTools {return @{Python='Invoke-FakeOneClickPython'}}
function Protect-TeamRun {
    param([string]$Path)
    if($Path -ne (Join-Path $fixture '.local/oneclick')){throw 'Wrong checkpoint directory'}
    if(-not (Test-Path -LiteralPath $Path -PathType Container)){throw 'Directory not created before protection'}
    $script:events.Add('protect')
    if($script:failProtect){throw 'injected ACL failure'}
}
function Invoke-FakeOneClickPython {
    $script:events.Add('python')
    $script:commands+=,@($args)
    $global:LASTEXITCODE=if($script:failPython){7}else{0}
}
function Assert-Argument {param($Arguments,[string]$Name,[string]$Value)
    $index=[array]::IndexOf($Arguments,$Name)
    if($index -lt 0 -or $Arguments[$index+1] -cne $Value){throw "Missing or incorrect argument: $Name"}
}
try {
    foreach($mode in @('deploy','destroy')){
        foreach($apply in @($true,$false)){
            $script:events.Clear();$script:commands=@()
            Invoke-OneClickLifecycle -SourceRoot $fixture -Mode $mode -Profile 'selected-profile' -Apply:$apply -DatabaseSettings 'settings with spaces.json' -DbClientImage 'client@sha256:test'
            if(($script:events -join ',') -ne 'protect,python' -or $script:commands.Count -ne 1){throw 'Python started before private directory protection'}
            $command=$script:commands[0]
            if(($command[0..3] -join '|') -ne ('-X|utf8|'+(Join-Path $fixture 'scripts/oneclick.py')+'|'+$mode)){throw 'Wrong Python coordinator or mode'}
            Assert-Argument $command '--source-root' $fixture
            Assert-Argument $command '--profile' 'selected-profile'
            Assert-Argument $command '--settings' ([IO.Path]::GetFullPath('settings with spaces.json'))
            Assert-Argument $command '--image' 'client@sha256:test'
            Assert-Argument $command '--powershell' ([Diagnostics.Process]::GetCurrentProcess().MainModule.FileName)
            if(($command -contains '--plan-only') -eq $apply){throw 'Preview/apply route was inverted'}
            if(($command -join ' ') -match 'password|TF_VAR'){throw 'Password was placed on the command line'}
            Write-Host "PASS $mode apply=$apply uses protected checkpoint directory and exact CLI arguments"
        }
    }
    $script:failProtect=$true;$script:commands=@();$caught=$false
    try{Invoke-OneClickLifecycle -SourceRoot $fixture -Mode destroy -Apply}catch{$caught=$true}
    if(-not $caught -or $script:commands.Count){throw 'ACL failure allowed coordinator execution'}
    Write-Host 'PASS private directory protection failure prevents Python execution'
    $script:failProtect=$false;$script:failPython=$true;$caught=$false
    try{Invoke-OneClickLifecycle -SourceRoot $fixture -Mode deploy -Apply}catch{$caught=$true}
    if(-not $caught){throw 'Coordinator failure was swallowed'}
    Write-Host 'PASS coordinator failure stops the entrypoint'
    $script:failPython=$false;$script:commands=@()
    Assert-TeamPreservationCheckpoint -SourceRoot $fixture -Profile 'runtime-profile' -Checkpoint ('a'*32) -Settings 'selected-settings.json' -BackupRun ('b'*32) -BackupReceipt 'selected-backup.json'
    $command=$script:commands[0]
    if($command[3] -ne 'verify-destroy'){throw 'Wrong checkpoint verifier command'}
    Assert-Argument $command '--checkpoint' ('a'*32)
    Assert-Argument $command '--profile' 'runtime-profile'
    Assert-Argument $command '--settings' 'selected-settings.json'
    Assert-Argument $command '--backup-run' ('b'*32)
    Assert-Argument $command '--backup-receipt' 'selected-backup.json'
    if($command -contains '--apply'){throw 'Checkpoint verifier must remain read-only'}
    $script:commands=@()
    Assert-TeamPreservationCheckpoint -SourceRoot $fixture -Profile 'runtime-profile' -Checkpoint ('a'*32) -DiscardData
    $command=$script:commands[0]
    if($command[3] -ne 'verify-destroy' -or $command -notcontains '--discard-data' -or $command -contains '--backup-run' -or $command -contains '--backup-receipt' -or $command -contains '--apply'){throw 'Discard verifier lost its data policy or became mutating'}
    Assert-Argument $command '--checkpoint' ('a'*32)
    Assert-Argument $command '--profile' 'runtime-profile'
    foreach($invalid in @(@{Checkpoint='../wrong'},@{Checkpoint=('a'*32);BackupRun=('b'*32);BackupReceipt='backup.json'},@{Checkpoint=('a'*32);BackupReceipt='backup.json'})){
        $script:commands=@();$caught=$false
        try{Assert-TeamPreservationCheckpoint -SourceRoot $fixture -Profile test -DiscardData @invalid}catch{$caught=$true}
        if(-not $caught -or $script:commands.Count){throw 'Invalid discard verification inputs reached the helper'}
    }
    Write-Host 'PASS discard verifier forwards policy and rejects ambiguous backup inputs'
    $script:failPython=$true;$caught=$false
    try{Assert-TeamPreservationCheckpoint -SourceRoot $fixture -Profile test -Checkpoint ('a'*32)}catch{$caught=$true}
    if(-not $caught){throw 'Checkpoint verification failure was swallowed'}
    $caught=$false
    try{Assert-TeamPreservationCheckpoint -SourceRoot $fixture -Profile test -Checkpoint ('a'*32) -DiscardData}catch{$caught=$true}
    if(-not $caught){throw 'Discard checkpoint verification failure was swallowed'}
    Write-Host 'PASS checkpoint verification uses the exact checkpoint and propagates failure'
}finally{
    $resolved=[IO.Path]::GetFullPath($fixture)
    $tempRoot=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')+'\'
    if(-not $resolved.StartsWith($tempRoot,[StringComparison]::OrdinalIgnoreCase) -or (Split-Path -Leaf $resolved) -notlike 'oneclick-bridge-*'){throw 'Unexpected fixture cleanup path'}
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
