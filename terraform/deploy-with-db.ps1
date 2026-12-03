[CmdletBinding()]
param([string]$Profile='eks-seoul', [switch]$Apply, [switch]$PlanOnly, [switch]$RdsOnly, [switch]$MonitoringOnly, [switch]$RebuildInfrastructure,
      [switch]$InfrastructureOnly, [switch]$KeepAppStopped, [string]$RestoreReceipt, [string]$DatabaseSettings, [string]$DbClientImage)
$ErrorActionPreference='Stop'
# DB options belong to the guarded lifecycle, not the base-only deploy entry.
if($PlanOnly -and $Apply){throw 'Choose -PlanOnly or -Apply, not both.'}
$options=@{}+$PSBoundParameters
[void]$options.Remove('PlanOnly')
$options.Apply=[bool]$Apply -and -not $PlanOnly
. (Join-Path $PSScriptRoot 'scripts/Team-Lifecycle.ps1')
Initialize-TeamTools
Invoke-TeamLifecycle -SourceRoot $PSScriptRoot -Mode deploy @options
