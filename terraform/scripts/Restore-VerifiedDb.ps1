# Private child entrypoint. The retained admin password arrives only through its
# process environment; the parent never prints it or puts it in command arguments.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$SourceRoot,[Parameter(Mandatory)][string]$Profile,
      [Parameter(Mandatory)][string]$Receipt,[string]$DatabaseSettings,[switch]$Apply,[switch]$WritesStopped)
$ErrorActionPreference='Stop'
# PS5.1 child processes may not autoload the script-based Get-FileHash function.
# Load the current host's module explicitly; never borrow a PS7 module via PATH.
Import-Module (Join-Path $PSHOME 'Modules/Microsoft.PowerShell.Utility/Microsoft.PowerShell.Utility.psd1') -Force -ErrorAction Stop
if(-not $Apply -or -not $WritesStopped -or -not $env:TF_VAR_db_password){throw 'Use the verified S3 recovery entrypoint; no database operation started.'}
. (Join-Path $PSScriptRoot 'Team-Lifecycle.ps1')
Invoke-TeamLifecycle -SourceRoot $SourceRoot -Mode deploy -Profile $Profile -Apply -RdsOnly `
    -RestoreReceipt $Receipt -DatabaseSettings $DatabaseSettings -KeepAppStopped -RequireNewDatabase
