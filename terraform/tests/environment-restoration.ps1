$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../scripts/Team-Lifecycle.ps1')
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('team-environment-'+[guid]::NewGuid().ToString('N'))
$names=@('AWS_CONFIG_FILE','AWS_SHARED_CREDENTIALS_FILE','AWS_PROFILE','AWS_REGION','AWS_DEFAULT_REGION','AWS_ACCESS_KEY_ID','AWS_SECRET_ACCESS_KEY','AWS_SESSION_TOKEN','AWS_WEB_IDENTITY_TOKEN_FILE','AWS_ROLE_ARN','AWS_ENDPOINT_URL','AWS_IGNORE_CONFIGURED_ENDPOINT_URLS','AWS_PAGER','TF_VAR_db_password')
$saved=@{}
foreach($name in $names){$saved[$name]=[Environment]::GetEnvironmentVariable($name,'Process');Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue}
New-Item -ItemType Directory -Path "$fixture/stacks/09-monitoring-storage" -Force | Out-Null
'{"account_id":"123456789012","project_name":"worker-ants","environment":"dev"}' | Set-Content "$fixture/stacks/09-monitoring-storage/terraform.tfvars.json"
"bucket = `"worker-ants-dev-123456789012-tfstate`"`nkey = `"stacks/09-monitoring-storage/terraform.tfstate`"`nregion = `"ap-northeast-2`"" | Set-Content "$fixture/stacks/09-monitoring-storage/backend.hcl"
function Protect-TeamRun {}
function terraform {throw 'Unexpected Terraform call'}
function aws {
    if(($args -join ' ') -ne 'sts get-caller-identity --output json --no-cli-pager'){throw 'Unexpected AWS call'}
    if($env:AWS_PROFILE -ne 'test-profile'){throw 'Selected profile was lost'}
    foreach($name in @('AWS_CONFIG_FILE','AWS_SHARED_CREDENTIALS_FILE')){
        if((Test-Path "Env:$name") -and [Environment]::GetEnvironmentVariable($name,'Process') -eq ''){throw 'Empty AWS path still shadows the default config'}
    }
    if(Test-Path Env:AWS_ACCESS_KEY_ID){throw 'Ambient access key was not removed'}
    $global:LASTEXITCODE=0
    if($script:wrongAccount){return '{"Account":"000000000000"}'}
    return '{"Account":"123456789012"}'
}
function Invoke-TeamMonitoringStorage {
    $script:reached++
    if($script:fail){throw 'Injected operation failure'}
}
try {
    $script:reached=0
    $script:wrongAccount=$false
    foreach($fail in @($true,$false)){
        $script:fail=$fail
        $caught=$false
        try{Invoke-TeamLifecycle -SourceRoot $fixture -Mode deploy -Profile test-profile -MonitoringOnly}catch{
            if($_.Exception.Message -ne 'Injected operation failure'){throw};$caught=$true
        }
        if($caught -ne $fail){throw 'Operation result mismatch'}
        foreach($name in $names){if(Test-Path "Env:$name"){throw "Originally absent environment variable was left behind: $name"}}
    }
    if($script:reached -ne 2){throw 'Retry did not reach the operation'}
    Write-Host 'PASS failed operation followed by retry leaves absent environment variables absent'
    # Reproduce the empty variables left by the old code on PowerShell 7.5+.
    [Environment]::SetEnvironmentVariable('AWS_CONFIG_FILE','','Process')
    [Environment]::SetEnvironmentVariable('AWS_SHARED_CREDENTIALS_FILE','','Process')
    Invoke-TeamLifecycle -SourceRoot $fixture -Mode deploy -Profile test-profile -MonitoringOnly
    foreach($name in @('AWS_CONFIG_FILE','AWS_SHARED_CREDENTIALS_FILE')){if(Test-Path "Env:$name"){throw 'Empty config path returned after repair'}}
    Write-Host 'PASS existing empty AWS paths are repaired before authentication'
    $env:AWS_CONFIG_FILE=Join-Path $fixture 'custom config'
    $env:AWS_SHARED_CREDENTIALS_FILE=Join-Path $fixture 'custom credentials'
    $env:AWS_PROFILE='original-profile'
    $env:AWS_ACCESS_KEY_ID='offline-test-key'
    Invoke-TeamLifecycle -SourceRoot $fixture -Mode deploy -Profile test-profile -MonitoringOnly
    if($env:AWS_CONFIG_FILE -ne (Join-Path $fixture 'custom config') -or $env:AWS_SHARED_CREDENTIALS_FILE -ne (Join-Path $fixture 'custom credentials') -or $env:AWS_PROFILE -ne 'original-profile' -or $env:AWS_ACCESS_KEY_ID -ne 'offline-test-key'){throw 'Custom environment was not restored'}
    Write-Host 'PASS nonempty custom AWS paths and original credentials are restored'
    $script:wrongAccount=$true
    $beforeCount=$script:reached
    $caught=$false
    try{Invoke-TeamLifecycle -SourceRoot $fixture -Mode deploy -Profile test-profile -MonitoringOnly}catch{
        if($_.Exception.Message -ne 'Wrong AWS account.'){throw};$caught=$true
    }
    if(-not $caught -or $script:reached -ne $beforeCount){throw 'Wrong-account operation was not blocked'}
    if($env:AWS_PROFILE -ne 'original-profile'){throw 'Authentication failure corrupted the environment'}
    Write-Host 'PASS wrong account is blocked and environment restored'
}finally{
    foreach($name in $names){if($null -eq $saved[$name]){Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue}else{[Environment]::SetEnvironmentVariable($name,$saved[$name],'Process')}}
    $resolved=[IO.Path]::GetFullPath($fixture)
    $tempRoot=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')+'\'
    if(-not $resolved.StartsWith($tempRoot,[StringComparison]::OrdinalIgnoreCase) -or (Split-Path -Leaf $resolved) -notlike 'team-environment-*'){throw 'Unexpected fixture cleanup path'}
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
