[CmdletBinding()]
param([string]$Profile='eks-seoul', [switch]$Apply, [switch]$RdsOnly, [switch]$WritesStopped, [string]$DatabaseSettings)
$ErrorActionPreference='Stop'
if($RdsOnly -or $WritesStopped -or $DatabaseSettings){
    throw 'This legacy wrapper no longer supports DB operations. DB/PVC cleanup is manual; use destroy-all.ps1 only for the three base stacks after cleanup.'
}
Write-Warning 'Legacy filename: this path does not create a DB backup or delete DB/PVC. Prefer destroy-all.ps1 -PlanOnly for base-stack inspection.'
# Keep the existing preview default for compatibility callers.
if(-not $PSBoundParameters.ContainsKey('Apply')){$PSBoundParameters['Apply']=$false}
& (Join-Path $PSScriptRoot 'destroy-all.ps1') @PSBoundParameters
