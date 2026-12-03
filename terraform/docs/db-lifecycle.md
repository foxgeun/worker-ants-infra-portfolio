# 인프라·DB 복원과 삭제 운영 순서

> 2026-10-27 갱신: 계정 이전은 완료됐으며 대상 계정은 `123456789012`, 보존 배스천 IP는 `x.x.x.x`입니다. 오늘 DB·기본 인프라 삭제를 완료했고 S3·ECR·고정 IP는 보존했습니다. 이후 실제 운영 상태는 AWS에서 다시 확인합니다.
팀 계정 `123456789012`, 서울 `ap-northeast-2`, `worker-ants-dev`의 실행 안내입니다. 예전 원클릭 안내를 대체합니다. **기본 인프라, DB·데이터, EKS 앱 설치는 별도 단계입니다.**

## 명령별 범위

최신 `main`의 `infra/terraform`에서 실행합니다. 아래 `my-team-profile`은 본인 PC의 실제 팀 계정 프로필로 바꿉니다.

| 명령 | 실제 동작 / 확인 방식 |
|---|---|
| `./deploy-all.ps1 -Profile my-team-profile` | 01 → 02 → 09 → 07 → 기존 backend DB Secret. 즉시 적용, RDS 생성·데이터 복원 제외 |
| `./restore-from-s3.ps1 -Profile my-team-profile -Interactive -RdsOnly` | 준비된 인프라에서 백업을 선택해 삭제된 RDS 복구. 기본은 사전 확인, 실제 복구는 RESTORE 확인 |
| `./restore-from-s3.ps1 -Profile my-team-profile -Interactive` | 내부 검증형 실행기로 기본 인프라부터 복구한 뒤 새 RDS·선택 백업 복원. 기존 DB가 있으면 중단 |
| `./scripts/Restore-DbSecrets.ps1 -Profile my-team-profile` | 기존 RDS의 backend 접속 설정만 EKS에 등록·보완. DB 생성·암호 변경·데이터 복원 없음 |
| `./destroy-db.ps1 -Profile my-team-profile -PlanOnly` | RDS·DB 부속 자원만 삭제 계획 확인. PVC/EBS 제외 |
| `./destroy-db.ps1 -Profile my-team-profile` | 위 범위 실제 삭제, DELETE DB 확인. 자동 백업·최종 스냅샷 없음 |
| `./destroy-all.ps1 -Profile my-team-profile -PlanOnly` | 런타임 정리 및 배스천 → EKS → 네트워크 삭제 계획. 실행 중 DB는 선행 조건으로 표시 |
| `./destroy-all.ps1 -Profile my-team-profile` | 기본 세 스택 삭제, DELETE 확인. DB·S3·ECR·보존 EIP는 제외 |

`run-all.sh`는 Linux 배스천의 별도 설치 절차입니다. RDS 복원 명령이 아닙니다. `Restore-Seoul.cmd`는 S3 선택 복구, `Restore-DB.cmd`는 DB 단계만, `Delete-Seoul.cmd`는 기본 인프라 삭제를 호출합니다. CMD 복구 버튼의 기본 프로필은 `eks-seoul`이므로 다른 이름이면 위 PowerShell 명령에 `-Profile`을 지정합니다.

## 복원 순서

1. 최신 Git 코드를 받고 CLI의 계정·리전·권한을 확인합니다. 다른 팀원이 같은 환경을 복원·삭제 중이면 동시에 실행하지 않습니다.
2. `deploy-all.ps1`로 기본 인프라를 복원합니다. 보존 EIP `x.x.x.x`과 배스천 SSM, EKS 노드 준비를 확인합니다.
3. RDS가 삭제된 경우 `restore-from-s3.ps1 -Interactive -RdsOnly`로 검증한 S3 백업을 선택합니다. 앱·배치·GitOps의 DB 쓰기를 중단하고, 데이터·계정·접속 설정을 준비합니다. **이미 있는 DB나 중지된 DB에 재복원을 실행하지 않습니다.**
4. 회원용 `auth`의 데이터·계정·Secret도 [회원 DB 인수인계](../../database/docs/auth-rds-handoff.md)에 따라 확인합니다. backend Secret 두 개의 복구가 모든 서비스의 DB 준비 완료를 뜻하지 않습니다.
5. 팀원과 배포 시점을 맞춘 뒤 배스천에서 `run-all.sh`를 실행합니다. DB·SSM 자격증명이 준비되어야 init이 통과합니다. 새 EKS에서 Karpenter 설치가 사용하는 ServiceMonitor 등 Prometheus Operator CRD의 선행 준비도 확인합니다([계정 이전의 확인 사항](account-migration-20261026.md)). Kafka·Loki·Prometheus는 빈 디스크로 재생성하며 기존 Kafka 메시지와 Prometheus 지표를 되살리지 않습니다. [부하 테스트 인프라 변경](load-test-infrastructure.md)도 확인합니다.
6. PVC Bound, Kafka Ready, 앱의 실제 DB 접속과 서비스 응답을 확인합니다.

`run-all.sh`는 `~/3rd_project`를 삭제한 뒤 Git에서 다시 받습니다. 그 폴더의 미커밋 파일을 먼저 보관하고, 필요한 `GITHUB_TOKEN`을 안전하게 준비합니다. 성공한 앞 단계를 자동으로 되돌리지 않으므로 실패한 단계와 현재 상태를 확인합니다.

## 삭제 순서

1. 팀의 앱·DB 쓰기·배치·GitOps 재생성을 멈춥니다. DB를 계속 복구할 계획이라면 **먼저 최신 백업과 S3 보관·검증 결과를 확인**합니다. [백업 절차](../../database/docs/backup-restore.md)를 사용합니다.
2. `destroy-db.ps1 -PlanOnly`로 RDS와 DB 부속 자원만 검토합니다. PVC/EBS는 이 명령에서 조회·삭제하지 않아 디스크가 사용 중이어도 DB 계획을 볼 수 있습니다.
3. 현재 데이터 백업·검증과 팀 승인이 끝난 경우에만 `destroy-db.ps1`의 `DELETE DB` 확인으로 RDS를 정리합니다. DB ENI가 사라지는 것도 확인합니다.
4. `destroy-all.ps1 -PlanOnly`로 다시 점검합니다. 실제 실행은 `DELETE` 확인 후 GitOps 앱·Kafka·프로젝트 PVC/EBS·로드밸런서·동적 노드를 정상 정리하고 배스천 → EKS → 네트워크를 내립니다. 기본 네트워크 인터페이스는 노드 종료에 맡깁니다. DB가 남아 있으면 미리보기는 차단 조건을 표시하며 실제 실행은 중단합니다.
5. 남은 EC2·NAT·로드밸런서·EBS와 보존 자원을 확인합니다. S3·ECR·백업·고정 EIP 비용은 남을 수 있습니다.

**두 삭제 명령은 DB 백업을 자동 생성하지 않습니다.** S3 백업·Terraform state·ECR·모니터링 S3와 고정 EIP는 보존하지만, 백업 버킷의 기존 만료 규칙은 계속 적용됩니다. 백업이 존재한다는 가정만으로 삭제하지 않습니다. 자세한 차단 조건은 [기본 삭제](safe-destroy.md), [DB·디스크 삭제](db-destroy.md)를 따릅니다.

## DB 포함 보조 명령과 재시도

`deploy-with-db.ps1`은 기존 검증형 DB 실행기에 직접 연결됩니다. 기본은 계획만이며 실제 변경에는 `-Apply`가 필요합니다. 기본 `deploy-all.ps1`과 옵션·완료 범위가 다릅니다. 빈 인프라에서는 우선 기본 복원 또는 S3 복구 경로를 사용합니다.

```powershell
# 기본 인프라가 준비된 상태에서 DB 계획 확인
.\deploy-with-db.ps1 -Profile my-team-profile -RdsOnly -PlanOnly
# EKS 재생성 후 모니터링 권한만 재검토
.\deploy-with-db.ps1 -Profile my-team-profile -MonitoringOnly -PlanOnly
```

`-RestoreReceipt`, `-DatabaseSettings`, `-DbClientImage`, `-KeepAppStopped`는 이 보조 명령의 DB 입력입니다. `-RebuildInfrastructure`는 별도의 검증형 기본 복원 범위이며 DB 옵션과 함께 사용하지 않습니다. `-PlanOnly`와 `-Apply`를 동시에 지정하면 중단합니다.

### 복원 실행

DB가 생성된 뒤 S3 복구가 일부 실패했다면 같은 복구 버튼을 무작정 반복하지 않습니다. 현재 RDS 고유 ID, 최신 handoff, 복원 완료 여부를 먼저 확인합니다. **데이터 복원은 성공했고 계정 준비만 실패했다면** `infra/database`에서 다음 단계만 재시도합니다.

```powershell
python scripts/rds_connect.py --profile my-team-profile --handoff <현재-handoff.json> --apply --keep-app-stopped
```

이 경우 receipt를 다시 전달하지 않습니다. 아직 빈 DB라서 데이터 복원이 필요한 경우의 절차는 [S3 복구](s3-recovery.md)와 [DB 백업·복원](../../database/docs/backup-restore.md)을 따릅니다. 사용자 역할·비밀번호·회원 스키마는 백업 파일과 별도로 확인합니다.

`destroy-with-db-backup.ps1`은 이름과 달리 현재 DB 백업·삭제 기능이 없는 호환 명령입니다. 기본은 기본 인프라 삭제 미리보기이며 DB 관련 옵션은 오류로 중단합니다. 팀 공통 안내에서는 `destroy-db.ps1`과 `destroy-all.ps1`을 구분해 사용합니다.

## 팀원이 준비할 값

본인의 AWS 로그인·권한, 최신 코드·도구, 필요한 SSH 개인 키와 DB 백업 설정 파일이 필요합니다. Git pull이 AWS 권한이나 개인 키를 만들어 주지 않습니다. DB 복구용 설정은 `infra/database/scripts/rds-backup/settings.example.json`을 참고해 `infra/database/.local/rds-backup/settings.json`에 준비하며 비밀번호·개인 키·state·plan은 Git에 올리지 않습니다.

여기서 설명한 것은 명령의 코드상 범위입니다. 모의 시험 통과와 실제 팀원 PC·AWS 환경의 전체 복원 성공은 구분합니다.
