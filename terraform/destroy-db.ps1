[CmdletBinding()]
param([string]$Profile, [switch]$PlanOnly, [switch]$Apply)
$ErrorActionPreference = 'Stop'
if ($PlanOnly -and $Apply) { throw 'Choose -PlanOnly or -Apply, not both.' }
$preview = $PlanOnly -or ($PSBoundParameters.ContainsKey('Apply') -and -not $Apply)
. (Join-Path $PSScriptRoot 'scripts/Safe-Destroy.ps1')
. (Join-Path $PSScriptRoot 'scripts/Db-OnlyDestroy.ps1')
Invoke-DbOnlyDestroy -Root $PSScriptRoot -Profile $Profile -Preview:$preview
