# Offline child-process contract: real host hashing, fake lifecycle, synthetic input.
$ErrorActionPreference='Stop'
$root=Join-Path $env:TEMP ('verified-db-child-'+[guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path (Join-Path $root 'scripts') -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $PSScriptRoot '../scripts/Restore-VerifiedDb.ps1') -Destination (Join-Path $root 'scripts/Restore-VerifiedDb.ps1')
$receipt=Join-Path $root 'receipt.json'
[IO.File]::WriteAllText($receipt,'synthetic-receipt')
$expected=(Get-FileHash -LiteralPath $receipt -Algorithm SHA256).Hash
@'
function Invoke-TeamLifecycle {
    param([string]$SourceRoot,[string]$Mode,[string]$Profile,[switch]$Apply,[switch]$RdsOnly,
          [string]$RestoreReceipt,[string]$DatabaseSettings,[switch]$KeepAppStopped,[switch]$RequireNewDatabase)
    if($SourceRoot -cne $env:FIXTURE_ROOT -or $Profile -cne 'fixture' -or $Mode -cne 'deploy' -or
       -not $Apply -or -not $RdsOnly -or -not $KeepAppStopped -or -not $RequireNewDatabase -or
       $RestoreReceipt -cne (Join-Path $SourceRoot 'receipt.json') -or
       $DatabaseSettings -cne (Join-Path $SourceRoot 'settings.json')) {throw 'Lost child lifecycle guard/argument'}
    $hash=(Get-FileHash -LiteralPath $RestoreReceipt -Algorithm SHA256).Hash
    [IO.File]::WriteAllText((Join-Path $SourceRoot 'called.txt'),$hash)
}
'@ | Set-Content -LiteralPath (Join-Path $root 'scripts/Team-Lifecycle.ps1') -Encoding UTF8
@'
param([string]$Root,[string]$Scenario)
$ErrorActionPreference='Stop'
$env:FIXTURE_ROOT=$Root
$env:TF_VAR_db_password='synthetic-password-not-a-real-credential'
Import-Module (Join-Path $PSHOME 'Modules/Microsoft.PowerShell.Management/Microsoft.PowerShell.Management.psd1') -Force
Import-Module (Join-Path $PSHOME 'Modules/Microsoft.PowerShell.Utility/Microsoft.PowerShell.Utility.psd1') -Force
$PSModuleAutoLoadingPreference='None'
Remove-Module Microsoft.PowerShell.Utility -Force
if(Get-Command Get-FileHash -ErrorAction SilentlyContinue){throw 'Regression requires unavailable Get-FileHash'}
$invoke=@{SourceRoot=$Root;Profile='fixture';Receipt=(Join-Path $Root 'receipt.json');DatabaseSettings=(Join-Path $Root 'settings.json');Apply=$true;WritesStopped=$true}
if($Scenario -eq 'no-apply'){$invoke.Apply=$false}
if($Scenario -eq 'writers-active'){$invoke.WritesStopped=$false}
if($Scenario -eq 'no-password'){$env:TF_VAR_db_password=$null}
try {
    & (Join-Path $Root 'scripts/Restore-VerifiedDb.ps1') @invoke
    if($Scenario -ne 'success'){throw 'Missing prerequisite was accepted'}
    exit 0
} catch {
    if($Scenario -ne 'success' -and $_.Exception.Message -like 'Use the verified S3 recovery entrypoint*' -and
       -not [IO.File]::Exists((Join-Path $Root 'called.txt'))){exit 0}
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
'@ | Set-Content -LiteralPath (Join-Path $root 'bootstrap.ps1') -Encoding UTF8
try {
    $engine=(Get-Process -Id $PID).Path
    foreach($case in @('success','no-apply','writers-active','no-password')) {
        $marker=Join-Path $root 'called.txt'
        if(Test-Path -LiteralPath $marker){Remove-Item -LiteralPath $marker -Force}
        $out=Join-Path $root ($case+'.out');$err=Join-Path $root ($case+'.err')
        $process=Start-Process -FilePath $engine -ArgumentList @('-NoLogo','-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',('"'+(Join-Path $root 'bootstrap.ps1')+'"'),'-Root',('"'+$root+'"'),'-Scenario',$case) -WindowStyle Hidden -Wait -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
        if($process.ExitCode -ne 0){throw ("Child test failed: $case; "+[IO.File]::ReadAllText($err))}
        if($case -eq 'success' -and [IO.File]::ReadAllText($marker) -cne $expected){throw 'Host SHA256 mismatch'}
        if($case -ne 'success' -and (Test-Path -LiteralPath $marker)){throw 'Blocked child invoked lifecycle'}
        Write-Host "PASS verified child $case ($($PSVersionTable.PSVersion))"
    }
} finally {
    $resolved=[IO.Path]::GetFullPath($root)
    $tempRoot=[IO.Path]::GetFullPath($env:TEMP).TrimEnd('\','/')+[IO.Path]::DirectorySeparatorChar
    if(-not $resolved.StartsWith($tempRoot,[StringComparison]::OrdinalIgnoreCase) -or (Split-Path -Leaf $resolved) -notlike 'verified-db-child-*'){throw 'Unsafe test cleanup path'}
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
