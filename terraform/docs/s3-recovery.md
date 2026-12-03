# S3 백업으로 삭제된 DB 복구

이 문서는 남아 있는 백업을 직접 고르는 복구 경로입니다. 기본 `destroy-all.ps1`은 DB·백업 S3를 삭제하지 않고, `deploy-all.ps1`은 RDS나 PVC를 복구하지 않습니다. 전체 순서는 [운영 안내](db-lifecycle.md)를 따릅니다. 백업 버킷의 만료 규칙은 계속 적용되므로 사용할 복구본이 실제로 남아 있는지 확인합니다.

현재 사용하는 DB를 추가로 만들거나 덮어쓰는 버튼이 아닙니다. 팀 서울 환경의 `worker-ants-dev-postgresql`이 **삭제된 뒤** 같은 식별자의 새 RDS에 보관 데이터를 되살립니다. 중지된 DB는 `start`로 켭니다. `available`, `stopped`, `creating`, `deleting` 등 어떤 상태든 기존 DB가 조회되면 이 절차는 시작하지 않습니다.

## 준비

- 팀 계정 `123456789012`, 서울 `ap-northeast-2`로 인증된 AWS CLI와 기존 조회·배포·S3 읽기 권한.
- Windows PowerShell 5.1, PATH의 Python 3.11 이상·AWS CLI·Terraform, Windows OpenSSH.
- 각 스택의 실제 `backend.hcl`, `terraform.tfvars.json`, 의존성 잠금 파일. 기존 state S3와 보존 IAM·배스천 고정 IP가 있어야 합니다. 다른 계정으로의 이사 절차가 아닙니다.
- `infra/database/.local/rds-backup/settings.json`에 기존 승인된 개인키 경로와 검증 이미지 digest. `-DatabaseSettings`로 별도 경로를 지정할 수 있습니다.
- S3 `worker-ants-dev-123456789012-db-backups`에 남아 있는 검증 백업. 기존 7일 만료 정책은 계속 적용되므로 장기간 꺼 둘 때 복구본 보존 기간을 따로 계획합니다. 코드가 보관 기간을 연장하지 않습니다.
- 앱·마이그레이션·배치·GitOps 재시작을 팀에서 중단합니다. `-WritesStopped`는 이를 확인하는 값이며 앱을 정지시키는 명령이 아닙니다.

## 버튼과 명령

`infra/terraform/Restore-Seoul.cmd`를 실행하면 S3 완료 기록을 나열합니다. 번호로 백업을 선택하고 기본값인 사전 확인 또는 복구 실행을 선택합니다. 표시 시각은 S3 게시 시각이며 실제 백업 시각은 다운로드 검증 후 표시합니다. 목록에 보이는 것만으로 검증 성공을 뜻하지 않습니다. 가장 최신 백업을 자동 선택하거나 실패 시 다른 백업으로 넘어가지 않습니다.

`Restore-DB.cmd`는 네트워크·EKS·배스천을 이미 준비한 경우 DB 단계만 실행합니다. 두 버튼 모두 실행을 선택하면 `RESTORE` 확인과 새 관리자 암호 숨김 입력이 필요합니다.

PowerShell에서 같은 동작을 실행할 수 있습니다. 아래 키는 목록에서 확인한 실제 키로 대체합니다.

```powershell
# S3 기록 조회: DB 생성·SQL 없음
python ../database/scripts/rds_recovery.py list --profile eks-seoul
$key = 'postgresql/YYYY/MM/DD/<32자리 실행번호>/complete.json'

# 기본값: DB 부재 확인 + S3 다운로드/체크섬 검증만
.\restore-from-s3.ps1 -ArchiveKey $key

# 기존 기본 인프라 복원 절차 → 새 RDS → 선택한 데이터 복구
.\restore-from-s3.ps1 -ArchiveKey $key -Apply -WritesStopped

# 기본 인프라가 준비된 경우 DB 단계만
.\restore-from-s3.ps1 -ArchiveKey $key -Apply -WritesStopped -RdsOnly
```

사전 확인은 Terraform plan이나 SQL 복원 시험이 아닙니다. 실제 실행은 내부 `Invoke-TeamLifecycle -RebuildInfrastructure`를 먼저 호출하고, 최신 state 출력으로 `-RdsOnly` 계획을 새로 만듭니다. 이 옵션을 기본 `deploy-all.ps1`에 붙이는 것이 아닙니다. `-RdsOnly`를 지정한 S3 복구는 인프라 단계를 생략합니다. 기본 인프라에는 기존 Loki/Tempo S3 역할 갱신이 포함되고 Kafka 자동 설치는 꺼집니다. [기본 인프라 복원 범위](infrastructure-restore.md)를 따릅니다.

## 검증과 중단 조건

1. 정확한 계정에서 대상 DB가 없는지 확인하고, 선택한 S3 완료 기록·패키지·영수증의 해시와 프로젝트 식별자를 검증합니다.
2. 실제 실행 전 기존 키·검증 이미지 입력을 검사합니다. 기본 인프라를 복원한 뒤 DB 부재와 같은 S3 백업을 다시 확인합니다. 원격 복구본 누락·변경 시 DB 생성을 막습니다.
3. DB 계획에는 해당 PostgreSQL의 `create`만 허용합니다. 기존 DB의 `update`, `no-op`, 교체 계획은 복구로 진행하지 않습니다.
4. 새 DB와 관리자 Secret을 확인하고, 원본과 다른 RDS 고유 ID 및 빈 대상만 허용하는 기존 복원기를 실행합니다. 다른 DB 접속 세션이나 기존 객체가 있으면 SQL을 거부합니다.
5. 덤프 복원 후 테이블 행 수·데이터 해시·시퀀스·스키마를 비교합니다. 이후 [검토된 주문·결제 마이그레이션](../../database/docs/backup-restore.md)으로 `app` DB를 `e42d1c9b7a10`까지 확인·적용하고 최소 권한 계정을 준비합니다. 주문 버전에서는 재고 초기화 없이 결제 마이그레이션만 실행합니다. 마이그레이션 실패 시 계정 준비도 중단합니다. 이미 최신 결제 스키마이면 데이터 변경 없이 다음 단계로 진행하며, 앱을 자동 배포·재시작하지 않습니다.

백업이 여러 단계에서 검사되어도 다른 PC·관리자의 동시 작업을 전역으로 잠그지는 않습니다. 생성 후 실패하면 앞 단계의 AWS 자원이 남을 수 있습니다. 자동 삭제나 자동 덮어쓰기 재시도는 하지 않습니다. 현재 상태와 비공개 실행 로그를 확인합니다.

DB가 이미 생성된 부분 실패에서는 이 버튼을 반복 실행하지 않습니다. [기존 DB 재연결/복원 재시도](db-lifecycle.md#복원-실행)로 넘어갑니다. 데이터 복원이 끝났고 마이그레이션·계정 준비 단계에서 실패했다면 원인을 해결한 뒤 `rds_connect.py --handoff <현재-handoff.json> --apply --keep-app-stopped`로 재개하며, 데이터 복원 receipt를 다시 전달하지 않습니다. 앱·배치·GitOps 중단 상태를 유지해야 합니다. 기존 관리자 Secret이 새 대상과 다르면 별도로 확인·동기화해야 합니다.

다운로드 파일은 `infra/terraform/.local/s3-recovery/`에 사용자 제한 ACL로 보관됩니다. 완료 기록은 `infra/database/.local/rds-restore/runs/*/completion.json`에 남습니다. `.local`, 덤프, 비밀번호, 개인키, state, plan은 Git에 올리지 않습니다.
