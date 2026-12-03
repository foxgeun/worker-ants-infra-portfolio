# Loaded after Team-Lifecycle.ps1. Loading this file performs no operations.
function Invoke-OneClickLifecycle {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$SourceRoot,
          [Parameter(Mandatory)][ValidateSet('deploy','destroy')][string]$Mode,
          [string]$Profile='eks-seoul',[switch]$Apply,[string]$DatabaseSettings,[string]$DbClientImage)
    $ErrorActionPreference='Stop'
    $PSNativeCommandUseErrorActionPreference=$false
    $SourceRoot=[IO.Path]::GetFullPath($SourceRoot)
    $helper=Join-Path $SourceRoot 'scripts/oneclick.py'
    if(-not (Test-Path -LiteralPath $helper -PathType Leaf)){throw 'Missing one-click preservation coordinator; use the complete repository.'}
    $tools=Get-TeamBackupTools
    $privateDirectory=Join-Path $SourceRoot '.local/oneclick'
    New-Item -ItemType Directory -Path $privateDirectory -Force | Out-Null
    Protect-TeamRun -Path $privateDirectory
    $powerShell=[Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    $arguments=@('-X','utf8',$helper,$Mode,'--source-root',$SourceRoot,'--profile',$Profile,'--powershell',$powerShell)
    if($DatabaseSettings){$arguments+=@('--settings',[IO.Path]::GetFullPath($DatabaseSettings))}
    if($DbClientImage){$arguments+=@('--image',$DbClientImage)}
    if(-not $Apply){$arguments+='--plan-only'}
    & $tools.Python @arguments | Out-Host
    if($LASTEXITCODE -ne 0){throw 'One-click preservation did not complete. Inspect the reported checkpoint and phase before retrying; workload readiness was not claimed.'}
}
