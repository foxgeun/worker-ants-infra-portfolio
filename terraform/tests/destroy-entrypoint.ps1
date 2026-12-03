$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot 'safe-destroy.ps1')
& (Join-Path $PSScriptRoot 'private-helm-cleanup.ps1')
& (Join-Path $PSScriptRoot 'cni-cleanup.ps1')
