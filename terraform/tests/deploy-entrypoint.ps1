$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot '../scripts/Test-DeployAll.ps1')
& (Join-Path $PSScriptRoot 'compatibility-entrypoints.ps1') -Mode deploy
