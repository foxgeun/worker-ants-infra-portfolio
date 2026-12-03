# 서울 k6 실행기

서울의 전용 EC2에서 k6를 실행합니다. 이 스택은 서비스 VPC와 Terraform 상태가 분리돼 있으며, 인프라 원클릭 복원·종료와 독립적으로 운영합니다. EC2 인바운드는 비워 두고 Session Manager로 관리합니다. CLI 실행 결과는 비공개 S3의 `runs/`에 저장되며 7일 후 만료됩니다.

## 준비

1. 예시 파일을 `backend.hcl`과 `terraform.tfvars`로 복사해 검토한 팀 계정, 상태 버킷, 허가된 CLI 시험 주소(`target_base_url`)를 지정합니다. 기존 버킷·실행기 재사용 시 현재 Terraform 상태와 실제 자원을 먼저 대조합니다.
2. 실행기를 생성할 때만 `runner_enabled = true`를 설정합니다. `terraform init -backend-config=backend.hcl`, `terraform plan -out=k6.tfplan` 순서로 계정·리전·EC2·IAM 연결 대상과 삭제·교체 여부를 확인합니다. 검토한 계획은 운영자가 필요할 때 별도로 적용합니다.
3. 새 실행기에는 CLI와 기본 k6 대시보드가 준비됩니다. 팀 공용 실행 화면을 사용하려면 기존 지표 릴레이 설정과 게시 스크립트를 준비한 뒤 [별도 설치 안내](../../../load-test/control/README.md)를 따릅니다. **공용 화면의 시험 대상은 `https://ktcloudinfra.cloud`로 고정**돼 있으며 해당 주소에 대한 승인이 필요합니다. 공용 화면의 결과는 EC2에서 별도로 내려받습니다.

## SSM 화면 접속

관리자는 이 스택에서 `terraform output -json dashboard_connection`으로 연결 정보만 내보내 `k6-dashboard.json`으로 저장하고, 팀원에게 `Start-K6Dashboard.ps1`과 함께 전달합니다. IAM 연결 대상의 기본값은 빈 목록이므로 지정한 기존 그룹·역할·사용자에만 정책을 연결합니다.

```powershell
.\Start-K6Dashboard.ps1 -ConnectionFile .\k6-dashboard.json -Profile default -LocalPort 15665 -PrintOnly
.\Start-K6Dashboard.ps1 -ConnectionFile .\k6-dashboard.json -Profile default -LocalPort 15665
```

팀원은 AWS CLI와 Session Manager 플러그인을 준비하고 `default`를 자신의 프로필로 바꿉니다. 두 번째 명령을 실행한 창을 열어 둔 채 각자 `http://127.0.0.1:15665/`에 접속합니다. 공용 실행 화면을 따로 설치한 경우 해당 화면이 뜨고, 기본 k6 대시보드는 테스트가 실행되는 동안 열립니다. SSM 접속과 프리셋 선택으로는 부하가 발생하지 않습니다.

기본 k6를 CLI로 실행할 때는 EC2에서 `sudo -u k6 /opt/worker-ants-k6/run.sh catalog smoke`를 사용합니다. 공용 화면이 포트 5665를 사용 중이면 CLI 명령에 `--no-dashboard`를 붙입니다. 실행기 잠금으로 한 번에 한 시험만 실행됩니다.

모니터링 연결은 [k6 지표 수신 안내](../../docs/load-test-infrastructure.md)를 참고합니다. 종료할 때는 `runner_enabled = false` 계획에서 EC2와 관련 IAM 연결의 정리 범위를 검토합니다. 결과 버킷과 결과 데이터는 보관 정책을 따릅니다.
