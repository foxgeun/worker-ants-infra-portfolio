$ErrorActionPreference='Stop'
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('restore-entrypoint-'+[guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path (Join-Path $fixture 'scripts') -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $PSScriptRoot '../restore-from-s3.ps1') -Destination $fixture
'function Initialize-TeamTools {}' | Set-Content -LiteralPath (Join-Path $fixture 'scripts/Team-Lifecycle.ps1')
@'
function Resolve-RecoveryProfile([string]$Profile) {if($Profile){return $Profile}else{return 'fixture'}}
function Invoke-TeamS3Recovery {
    param([string]$SourceRoot,[string]$Profile,[string]$ArchiveKey,[string]$DatabaseSettings,
          [switch]$Apply,[switch]$WritesStopped,[switch]$RdsOnly)
    if(-not $SourceRoot){throw 'SourceRoot is empty when launched with PowerShell -File.'}
    @{source=$SourceRoot;profile=$Profile;key=$ArchiveKey;apply=[bool]$Apply} | ConvertTo-Json |
        Set-Content -LiteralPath $env:RESTORE_ENTRYPOINT_TRACE -Encoding UTF8
}
'@ | Set-Content -LiteralPath (Join-Path $fixture 'scripts/Database-Recovery.ps1')
$before=$env:RESTORE_ENTRYPOINT_TRACE
try {
    $env:RESTORE_ENTRYPOINT_TRACE=Join-Path $fixture 'trace.json'
    $shell=(Get-Process -Id $PID).Path
    & $shell -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $fixture 'restore-from-s3.ps1') -ArchiveKey 'test-backup'
    if($LASTEXITCODE -ne 0){throw 'S3 recovery entry point failed under -File.'}
    $trace=Get-Content -Raw -LiteralPath $env:RESTORE_ENTRYPOINT_TRACE | ConvertFrom-Json
    if([IO.Path]::GetFullPath($trace.source) -ne $fixture -or $trace.apply -or $trace.key -ne 'test-backup'){
        throw 'S3 entry point did not default to its own checkout in preview mode.'
    }
    Write-Host 'PASS S3 -File entry point defaults to its own checkout without AWS calls'
    $alternate=Join-Path $fixture 'custom source'
    & $shell -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $fixture 'restore-from-s3.ps1') -SourceRoot $alternate -ArchiveKey 'test-backup'
    if($LASTEXITCODE -ne 0){throw 'S3 custom root failed.'}
    $trace=Get-Content -Raw -LiteralPath $env:RESTORE_ENTRYPOINT_TRACE | ConvertFrom-Json
    if($trace.source -ne $alternate){throw 'Explicit S3 source root was lost.'}
    Write-Host 'PASS S3 entry point preserves an explicit source root'
} finally {
    $env:RESTORE_ENTRYPOINT_TRACE=$before
    $resolved=[IO.Path]::GetFullPath($fixture)
    $tempRoot=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')+'\'
    if(-not $resolved.StartsWith($tempRoot,[StringComparison]::OrdinalIgnoreCase) -or
       (Split-Path -Leaf $resolved) -notlike 'restore-entrypoint-*'){throw 'Unexpected cleanup path.'}
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
