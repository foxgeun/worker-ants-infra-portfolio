# Workspace-local Windows x64 tools. Run once on each teammate's computer.
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
if ($env:OS -ne 'Windows_NT' -or $env:PROCESSOR_ARCHITECTURE -ne 'AMD64') {
    throw 'This installer supports Windows x64. Use official native installers on other platforms.'
}
$taskProjectRoot = Split-Path -Parent $PSScriptRoot
$taskDownloadDir = Join-Path $taskProjectRoot '.tools/downloads'
$taskTerraformDir = Join-Path $taskProjectRoot '.tools/terraform'
New-Item -ItemType Directory -Path $taskDownloadDir, $taskTerraformDir -Force | Out-Null

$taskVersion = '1.15.9'
$taskZipName = "terraform_${taskVersion}_windows_amd64.zip"
$taskZip = Join-Path $taskDownloadDir $taskZipName
$taskExpectedHash = 'B0FCD57E2ABD19FC6D8E64B86A22F5F3FB734B0407385553CDCFFC64677F18B6'
Invoke-WebRequest -Uri "https://releases.hashicorp.com/terraform/$taskVersion/$taskZipName" -OutFile $taskZip
if ((Get-FileHash -LiteralPath $taskZip -Algorithm SHA256).Hash -ne $taskExpectedHash) {
    throw 'Terraform archive checksum does not match the reviewed 1.15.9 release.'
}
Expand-Archive -LiteralPath $taskZip -DestinationPath $taskTerraformDir -Force
& (Join-Path $taskTerraformDir 'terraform.exe') version
if ($LASTEXITCODE -ne 0) { throw 'Terraform could not start.' }

$taskAwsExe = Join-Path $taskProjectRoot '.tools/aws-cli/Amazon/AWSCLIV2/aws.exe'
if (-not (Test-Path -LiteralPath $taskAwsExe)) {
    $taskMsi = Join-Path $taskDownloadDir 'AWSCLIV2.msi'
    Invoke-WebRequest -Uri 'https://awscli.amazonaws.com/AWSCLIV2.msi' -OutFile $taskMsi
    $taskSignature = Get-AuthenticodeSignature -LiteralPath $taskMsi
    if ($taskSignature.Status -ne 'Valid' -or $taskSignature.SignerCertificate.Subject -notmatch 'Amazon Web Services') {
        throw 'AWS CLI MSI does not have a valid Amazon Web Services signature.'
    }
    $taskTarget = Join-Path $taskProjectRoot '.tools/aws-cli'
    $taskLog = Join-Path $taskDownloadDir 'awscli-extract.log'
    # Administrative image extraction; does not install system-wide or edit the registry PATH.
    $taskArguments = @('/a', ('"' + $taskMsi + '"'), '/qn', '/norestart',
        ('TARGETDIR="' + $taskTarget + '"'), '/L*v', ('"' + $taskLog + '"'))
    $taskProcess = Start-Process -FilePath msiexec.exe -ArgumentList $taskArguments -WindowStyle Hidden -Wait -PassThru
    if ($taskProcess.ExitCode -ne 0) { throw "AWS CLI extraction failed ($($taskProcess.ExitCode)). See $taskLog" }
}
& $taskAwsExe --version
if ($LASTEXITCODE -ne 0) { throw 'AWS CLI could not start.' }
Write-Host 'Ready. Dot-source scripts/Enter-Project.ps1 in each new terminal session.'
