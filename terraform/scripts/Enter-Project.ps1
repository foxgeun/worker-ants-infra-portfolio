# Dot-source this file: . ./scripts/Enter-Project.ps1 -Profile eks-seoul
[CmdletBinding()]
param([string]$Profile)

$taskProjectRoot = Split-Path -Parent $PSScriptRoot
$taskToolDirectories = @(
    (Join-Path $taskProjectRoot '.tools/terraform'),
    (Join-Path $taskProjectRoot '.tools/aws-cli/Amazon/AWSCLIV2'),
    (Join-Path $taskProjectRoot '.tools/helm/windows-amd64')
)
foreach ($taskDirectory in $taskToolDirectories) {
    if (Test-Path -LiteralPath $taskDirectory) {
        if (($env:PATH -split ';') -notcontains $taskDirectory) {
            $env:PATH = "$taskDirectory;$env:PATH"
        }
    }
}
if ($Profile) { $env:AWS_PROFILE = $Profile }
$env:AWS_DEFAULT_REGION = 'ap-northeast-2'
$env:TF_PLUGIN_CACHE_DIR = Join-Path $taskProjectRoot '.tools/provider-cache'
New-Item -ItemType Directory -Path $env:TF_PLUGIN_CACHE_DIR -Force | Out-Null
Write-Host 'Project tools are available in this PowerShell session. No AWS resources were changed.'
Write-Host "AWS profile: $env:AWS_PROFILE; default region: $env:AWS_DEFAULT_REGION"
