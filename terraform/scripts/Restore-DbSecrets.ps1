# Restore existing DB credentials after EKS creation. No SQL or password writes.
[CmdletBinding()]
param(
    [string]$Profile,
    [switch]$CheckOnly,
    [switch]$Preflight
)
$ErrorActionPreference = 'Stop'
$region = 'ap-northeast-2'
$account = '123456789012'
$clusterName = 'worker-ants-dev'
$dbName = 'worker-ants-dev-postgresql'
$parameter = '/worker-ants/dev/postgresql/credentials'
$workerPath = Join-Path $PSScriptRoot '../../database/scripts/restore_db_secrets_worker.py'
$valuesPath = Join-Path $PSScriptRoot '../../../charts/backend/values.yaml'
if (-not (Test-Path -LiteralPath $workerPath -PathType Leaf)) { throw 'DB Secret restore worker is missing; pull the complete repository.' }
if (-not (Test-Path -LiteralPath $valuesPath -PathType Leaf)) { throw 'Backend image configuration is missing.' }
$values = Get-Content -LiteralPath $valuesPath -Raw
$repository = [regex]::Match($values, '(?m)^  repository: (\S+)\s*$').Groups[1].Value
$tag = [regex]::Match($values, '(?m)^  tag: "([^"\r\n]+)"\s*$').Groups[1].Value
$image = $repository + ':' + $tag
if ($image -notmatch '^123456789012\.dkr\.ecr\.ap-northeast-2\.amazonaws\.com/ant-backend:[A-Za-z0-9_.-]+@sha256:[a-f0-9]{64}$') {
    throw 'DB Secret verification requires the reviewed, digest-pinned team backend image.'
}
$awsCommand = Get-Command aws -ErrorAction SilentlyContinue
if ($awsCommand) { $awsExecutable = $awsCommand.Name } else {
    $parent = [IO.DirectoryInfo]$PSScriptRoot
    $awsExecutable = $null
    while ($parent) {
        $candidate = Join-Path $parent.FullName '.tools/aws-cli/Amazon/AWSCLIV2/aws.exe'
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { $awsExecutable = $candidate; break }
        $parent = $parent.Parent
    }
    if (-not $awsExecutable) { throw 'AWS CLI was not found. Install AWS CLI v2 and authenticate your team profile.' }
}
function Invoke-DbRestoreAws {
    param([string[]]$Arguments)
    $tail = @('--region', $region, '--no-cli-pager', '--output', 'json')
    if ($Profile) { $tail += @('--profile', $Profile) }
    $raw = & $awsExecutable @Arguments @tail 2>$null | Out-String
    if ($LASTEXITCODE -ne 0) { throw 'AWS operation failed. Check team CLI login and required read/SSM permissions; payload withheld.' }
    try { return ($raw | ConvertFrom-Json) } catch { throw 'AWS returned invalid JSON; payload withheld.' }
}
$identity = Invoke-DbRestoreAws -Arguments @('sts', 'get-caller-identity')
if ($identity.Account -ne $account) { throw 'Wrong AWS account. Select the team account 123456789012 before deployment.' }
if ($Preflight) { Write-Output 'PASS: team account, CLI and DB restore sources checked. No AWS changes.'; return }
$cluster = (Invoke-DbRestoreAws -Arguments @('eks', 'describe-cluster', '--name', $clusterName)).cluster
if ($cluster.status -ne 'ACTIVE' -or $cluster.arn -ne "arn:aws:eks:${region}:${account}:cluster/$clusterName") { throw 'Expected team Seoul EKS cluster is not ACTIVE.' }
# RDS discovery uses the operator's existing permissions; the bastion needs no new RDS IAM grants.
$databases = Invoke-DbRestoreAws -Arguments @('rds', 'describe-db-instances')
$rds = @{DBInstances = @($databases.DBInstances | Where-Object { $_.DBInstanceIdentifier -eq $dbName })}
if ($rds.DBInstances.Count -gt 1) { throw 'Unexpected duplicate DB discovery results.' }
$instances = Invoke-DbRestoreAws -Arguments @('ec2', 'describe-instances', '--filters',
    'Name=tag:Name,Values=worker-ants-dev-management', 'Name=instance-state-name,Values=running',
    ('Name=vpc-id,Values=' + $cluster.resourcesVpcConfig.vpcId))
$hosts = @($instances.Reservations | ForEach-Object { $_.Instances } | Where-Object { $_ })
if ($hosts.Count -ne 1) { throw 'Require exactly one running team bastion in the EKS VPC.' }
$bastion = $hosts[0].InstanceId
# First boot may still be installing AWS CLI/kubectl. Bound all waits and report failures.
$online = $false
for ($attempt = 0; $attempt -lt 40; $attempt++) {
    $info = Invoke-DbRestoreAws -Arguments @('ssm', 'describe-instance-information', '--filters', "Key=InstanceIds,Values=$bastion")
    if (@($info.InstanceInformationList | Where-Object { $_.PingStatus -eq 'Online' }).Count -eq 1) { $online = $true; break }
    Start-Sleep -Seconds 10
}
if (-not $online) { throw 'Bastion SSM is not online. Retry Restore-DbSecrets.ps1 after first boot completes.' }
$config = @{
    account_id = $account; region = $region; cluster = $clusterName; identifier = $dbName
    parameter = $parameter; endpoint = $cluster.endpoint; ca_data = $cluster.certificateAuthority.data
    image = $image; check_only = [bool]$CheckOnly; rds = $rds
}
$utf8 = New-Object Text.UTF8Encoding($false)
$source64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $workerPath)))
$config64 = [Convert]::ToBase64String($utf8.GetBytes(($config | ConvertTo-Json -Depth 20 -Compress)))
# Only PUBLIC code/config enter SSM command history. The worker reads SecureString in memory.
$launcher = "import base64,io,sys;sys.stdin=io.StringIO(base64.b64decode('$config64').decode());exec(compile(base64.b64decode('$source64'),'restore_db_secrets_worker.py','exec'))"
$ready = 'for i in $(seq 1 60); do command -v aws >/dev/null 2>&1 && command -v kubectl >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 && break; sleep 5; done'
$command = $ready + "`npython3 -c `"$launcher`""
$temporary = Join-Path ([IO.Path]::GetTempPath()) ('db-secret-public-command-' + [Guid]::NewGuid().ToString('N') + '.json')
try {
    $request = @{
        DocumentName = 'AWS-RunShellScript'; InstanceIds = @($bastion)
        Comment = 'Restore existing DB Secrets; no password or data writes'
        TimeoutSeconds = 600
        Parameters = @{commands = @($command); executionTimeout = @('900')}
    }
    [IO.File]::WriteAllText($temporary, ($request | ConvertTo-Json -Depth 30 -Compress), $utf8)
    $sent = Invoke-DbRestoreAws -Arguments @('ssm', 'send-command', '--cli-input-json', ('file://' + $temporary))
    $id = $sent.Command.CommandId
    if ($id -notmatch '^[a-f0-9-]{36}$') { throw 'SSM did not return a valid command ID.' }
    # list-command-invocations avoids eventual-consistency InvocationDoesNotExist errors.
    for ($attempt = 0; $attempt -lt 180; $attempt++) {
        $result = Invoke-DbRestoreAws -Arguments @('ssm', 'list-command-invocations', '--command-id', $id, '--instance-id', $bastion, '--details')
        $invocations = @($result.CommandInvocations)
        if ($invocations.Count -eq 1) {
            $invocation = $invocations[0]
            if ($invocation.Status -eq 'Success') {
                $publicReport = $invocation.CommandPlugins[0].Output.Trim()
                # Worker output is a sanitized metadata-only JSON object; do not dump raw failure output.
                try { $report = $publicReport | ConvertFrom-Json } catch { throw "Invalid DB restore report. SSM command: $id" }
                if ($report.status -notin @('ok', 'skipped', 'checked')) { throw "DB Secret restore did not report success. SSM command: $id" }
                Write-Output ($report | ConvertTo-Json -Depth 12)
                return
            }
            if ($invocation.Status -in @('Failed', 'Cancelled', 'TimedOut', 'Cancelling')) {
                throw "DB Secret restore stopped safely. No password reset was attempted. Inspect sanitized SSM command result: $id"
            }
        }
        Start-Sleep -Seconds 5
    }
    throw "Timed out waiting for DB Secret restore. Check command $id before retrying."
} finally {
    if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Force }
}
