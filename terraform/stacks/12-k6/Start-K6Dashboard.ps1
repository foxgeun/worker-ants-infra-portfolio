[CmdletBinding(DefaultParameterSetName = 'Instance')]
param(
    [Parameter(Mandatory = $true, ParameterSetName = 'Instance')]
    [ValidatePattern('^i-([0-9a-f]{8}|[0-9a-f]{17})$')]
    [string]$InstanceId,
    [Parameter(Mandatory = $true, ParameterSetName = 'File')]
    [string]$ConnectionFile,
    [string]$Profile,
    [Parameter(ParameterSetName = 'Instance')]
    [string]$AccountId,
    [Parameter(ParameterSetName = 'Instance')]
    [string]$DocumentName = 'worker-ants-dev-k6-dashboard',
    [Parameter(ParameterSetName = 'Instance')]
    [ValidateSet('ap-northeast-2')]
    [string]$Region = 'ap-northeast-2',
    [ValidateRange(1, 65535)]
    [int]$LocalPort = 5665,
    [switch]$PrintOnly,
    [switch]$CheckOnly
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($PrintOnly -and $CheckOnly) { throw 'Choose PrintOnly (offline) or CheckOnly (STS check), not both.' }
if ($PSCmdlet.ParameterSetName -eq 'File') {
    try { $connection = [IO.File]::ReadAllText((Resolve-Path -LiteralPath $ConnectionFile).Path) | ConvertFrom-Json }
    catch { throw 'Cannot read a valid connection JSON file. Request a fresh credential-free export from the administrator.' }
    $fields = @('schema_version', 'account_id', 'region', 'instance_id', 'document_name', 'remote_port')
    if (-not $connection) { throw 'Connection metadata is empty; the k6 runner may not be provisioned.' }
    foreach ($field in $fields) {
        if (-not $connection.PSObject.Properties[$field]) { throw 'Connection metadata is incomplete. Request a fresh export.' }
    }
    foreach ($field in $connection.PSObject.Properties.Name) {
        if ($field -notin $fields) { throw 'Connection file contains unsupported fields. Do not include credentials.' }
    }
    foreach ($field in @('account_id', 'region', 'instance_id', 'document_name')) {
        if ($connection.$field -isnot [string] -or [string]::IsNullOrWhiteSpace($connection.$field)) { throw 'Connection fields must contain non-empty strings.' }
    }
    if (($connection.schema_version -isnot [int] -and $connection.schema_version -isnot [long]) -or ($connection.remote_port -isnot [int] -and $connection.remote_port -isnot [long]) -or $connection.schema_version -ne 1 -or $connection.remote_port -ne 5665) { throw 'Unsupported connection schema or remote port. Only numeric schema 1 and dashboard port 5665 are allowed.' }
    $InstanceId = [string]$connection.instance_id
    $AccountId = [string]$connection.account_id
    $Region = [string]$connection.region
    $DocumentName = [string]$connection.document_name
}
if ($InstanceId -notmatch '\Ai-([0-9a-f]{8}|[0-9a-f]{17})\z' -or $Region -ne 'ap-northeast-2') { throw 'Use a valid Seoul k6 runner instance ID.' }
if ($DocumentName -notmatch '\A[A-Za-z0-9_.-]+-k6-dashboard\z' -or $DocumentName.Length -gt 128) { throw 'Use the custom fixed-port k6 dashboard document from the administrator export.' }
if ($AccountId -and $AccountId -notmatch '\A[0-9]{12}\z') { throw 'Use a twelve-digit AWS account ID.' }
$parameters = [ordered]@{
    localPortNumber = @([string]$LocalPort)
}
$plan = [pscustomobject]@{
    Target = $InstanceId
    Region = $Region
    Profile = $Profile
    AccountId = $AccountId
    DocumentName = $DocumentName
    RemotePort = 5665
    Parameters = $parameters
    DashboardUrl = "http://127.0.0.1:$LocalPort"
}
if ($PrintOnly) {
    # Intentionally no AWS, Terraform, credential lookup or tunnel in this mode.
    $plan | ConvertTo-Json -Depth 5
    return
}
if (-not $AccountId) { throw 'Use ConnectionFile or specify AccountId before connecting. PrintOnly can be used without AWS access.' }
$awsCommand = Get-Command aws -ErrorAction SilentlyContinue
if (-not $awsCommand) { throw 'Install AWS CLI and make aws available on PATH.' }
if (-not (Get-Command session-manager-plugin -ErrorAction SilentlyContinue)) {
    throw 'Install the AWS Session Manager plugin and make session-manager-plugin available on PATH.'
}
$commonArguments = @('--region', $Region)
if (-not [string]::IsNullOrWhiteSpace($Profile)) { $commonArguments += @('--profile', $Profile) }
$identityArguments = @('sts', 'get-caller-identity', '--query', 'Account', '--output', 'text') + $commonArguments
$actualAccount = (& $awsCommand @identityArguments | Out-String).Trim()
if ($LASTEXITCODE -ne 0) { throw 'AWS identity check failed. Renew the selected CLI credentials; no SSM session was opened.' }
if ($actualAccount -ne $AccountId) { throw 'AWS profile belongs to a different account. Select a profile/role for the exported k6 account; no SSM session was opened.' }
if ($CheckOnly) {
    Write-Output 'PASS: CLI, plugin and AWS account checked. SSM permissions/reachability are not verified; no session or test started.'
    return
}
$parameterFile = Join-Path ([IO.Path]::GetTempPath()) ('k6-dashboard-' + [guid]::NewGuid().ToString('N') + '.json')
try {
    # JSON file avoids PowerShell 5/7 native argument quoting differences.
    [IO.File]::WriteAllText($parameterFile, ($parameters | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding($false)))
    $sessionArguments = @('ssm', 'start-session', '--target', $InstanceId,
        '--region', $Region, '--document-name', $plan.DocumentName,
        '--parameters', ('file://' + $parameterFile))
    if (-not [string]::IsNullOrWhiteSpace($Profile)) { $sessionArguments += @('--profile', $Profile) }
    Write-Host ('Opening SSM tunnel. Browse ' + $plan.DashboardUrl)
    Write-Host 'Keep this terminal open. This command does not start k6 or send service requests.'
    Write-Host 'If TEAM CONTROL is installed, authorized teammates can start/stop tests on that page.'
    & $awsCommand @sessionArguments
    if ($LASTEXITCODE -ne 0) { throw "SSM port forwarding failed (exit $LASTEXITCODE). Check the selected AWS credentials, Session Manager permissions and runner availability." }
}
finally {
    if (Test-Path -LiteralPath $parameterFile) { Remove-Item -LiteralPath $parameterFile -Force }
}
