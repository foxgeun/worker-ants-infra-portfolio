[CmdletBinding()]
param([string]$Profile, [switch]$PlanOnly, [switch]$Apply)
$ErrorActionPreference = 'Stop'
# This PC's team profile; runtime cleanup -> Bastion -> EKS -> Network. DB/state stay manual.
if ($PlanOnly -and $Apply) { throw 'Choose -PlanOnly or -Apply, not both.' }
$preview = $PlanOnly -or ($PSBoundParameters.ContainsKey('Apply') -and -not $Apply)
. (Join-Path $PSScriptRoot 'scripts/Safe-Destroy.ps1')
. (Join-Path $PSScriptRoot 'scripts/Base-RuntimeCleanup.ps1')
Invoke-SafeDestroy -Root $PSScriptRoot -Profile $Profile -Preview:$preview
