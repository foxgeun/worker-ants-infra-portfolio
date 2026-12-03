[CmdletBinding()]
param([ValidateSet('deploy','destroy')][string]$Mode)
$ErrorActionPreference='Stop'
if($Mode -eq 'deploy'){
    & (Join-Path $PSScriptRoot 'deploy-entrypoint.ps1')
}else{
    & (Join-Path $PSScriptRoot 'compatibility-entrypoints.ps1') -Mode destroy
    & (Join-Path $PSScriptRoot 'destroy-entrypoint.ps1')
}
