# Stdout belongs exclusively to the AWS credential_process JSON response.
param([Parameter(Mandatory)][string]$SettingsPath)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$PSNativeCommandUseErrorActionPreference = $false
$credentialLock = $null
try {
    $settings = Get-Content -Raw -LiteralPath $SettingsPath | ConvertFrom-Json
    foreach ($entry in @(Get-ChildItem Env: | Where-Object Name -like 'AWS_*')) {
        Remove-Item -LiteralPath "Env:$($entry.Name)" -ErrorAction Stop
    }
    $env:AWS_CONFIG_FILE = $settings.SourceConfig
    $env:AWS_SHARED_CREDENTIALS_FILE = $settings.SourceCredentials
    $env:AWS_REGION = 'ap-northeast-2'
    $env:AWS_DEFAULT_REGION = 'ap-northeast-2'
    $env:AWS_PAGER = ''
    $env:AWS_CLI_AUTO_PROMPT = 'off'
    $env:AWS_RETRY_MODE = 'standard'
    $env:AWS_MAX_ATTEMPTS = '5'
    $deadline = [DateTime]::UtcNow.AddSeconds(60)
    while ($null -eq $credentialLock) {
        try {
            $credentialLock = [IO.File]::Open($settings.LockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        }
        catch [IO.IOException] {
            if ([DateTime]::UtcNow -ge $deadline) { throw 'Credential lock timeout.' }
            Start-Sleep -Milliseconds 250
        }
    }
    $json = @(& $settings.AwsExecutable configure export-credentials --profile $settings.SourceProfile --format process 2>$null) -join "`n"
    if ($LASTEXITCODE -ne 0) { throw 'Credential export failed.' }
    $credentials = $json | ConvertFrom-Json
    if ($credentials.Version -ne 1 -or -not $credentials.AccessKeyId -or -not $credentials.SecretAccessKey) {
        throw 'Invalid credential response.'
    }
    [Console]::Out.WriteLine($json)
}
catch {
    [Console]::Error.WriteLine('AWS credential refresh failed. Renew the source AWS login and retry deployment.')
    exit 1
}
finally {
    if ($credentialLock) { $credentialLock.Dispose() }
    $credentials = $null
    $json = $null
}
