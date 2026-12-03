# 기본 인프라 생성 및 보존된 모니터링 IAM 갱신: Network -> EKS -> Monitoring -> Bastion.
# 기존 RDS 자격증명만 EKS에 다시 연결합니다. DB 생성/시작/SQL 변경은 하지 않습니다.
[CmdletBinding()]
param([string]$Profile)
$ErrorActionPreference = 'Stop'
# Recreated EKS has a new OIDC issuer. The owning monitoring stack must refresh
# Loki/Tempo/Grafana trust before workloads reconnect; management must not own duplicates.
$stacks = @('01-network', '02-eks', '09-monitoring-storage', '07-management')
$restore = Join-Path $PSScriptRoot 'scripts/Restore-DbSecrets.ps1'
if (-not (Test-Path -LiteralPath $restore -PathType Leaf)) { throw 'DB Secret restore script is missing; pull the complete repository.' }
$monitoring = Join-Path $PSScriptRoot 'scripts/Monitoring-Storage.ps1'
if (-not (Test-Path -LiteralPath $monitoring -PathType Leaf)) { throw 'Monitoring verification script is missing; pull the complete repository.' }
. $monitoring
Get-Command terraform -ErrorAction Stop | Out-Null
foreach ($stack in $stacks) {
    $directory = Join-Path $PSScriptRoot ('stacks/' + $stack)
    if (-not (Test-Path -LiteralPath (Join-Path $directory 'backend.hcl') -PathType Leaf)) {
        throw "Missing backend.hcl for $stack. Prepare the team's backend configuration first."
    }
}
& $restore -Profile $Profile -Preflight
$originalProfile = $env:AWS_PROFILE
try {
if ($Profile) { $env:AWS_PROFILE = $Profile }
Write-Host 'Infrastructure deployment: Network -> EKS -> monitoring IAM -> Bastion -> existing DB Secrets' -ForegroundColor Cyan
foreach ($stack in $stacks) {
    Push-Location -LiteralPath (Join-Path $PSScriptRoot ('stacks/' + $stack))
    try {
        Write-Host "Deploying $stack" -ForegroundColor Green
        terraform init -reconfigure '-backend-config=backend.hcl'
        if ($LASTEXITCODE -ne 0) { throw "Terraform init failed in $stack; remaining operations stopped." }
        if ($stack -eq '09-monitoring-storage') { $monitoringIssuer=(Get-TeamMonitoringCluster).identity.oidc.issuer }
        terraform apply -auto-approve
        if ($LASTEXITCODE -ne 0) { throw "Terraform apply failed in $stack; remaining operations stopped." }
        if ($stack -eq '09-monitoring-storage') {
            Assert-TeamMonitoringConnection -ExpectedIssuer $monitoringIssuer
            Write-Host 'Loki/Tempo/Grafana roles verified against the current EKS OIDC issuer.'
        }
    } finally {
        Pop-Location
    }
}
& $restore -Profile $Profile
Write-Host 'Base infrastructure and monitoring IAM completed. Existing DB Secrets checked/restored; DB startup, schema and workload recovery remain separate.' -ForegroundColor Cyan
} finally {
    $env:AWS_PROFILE = $originalProfile
}
