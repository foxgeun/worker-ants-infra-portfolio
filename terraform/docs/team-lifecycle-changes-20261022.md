# 팀 전달: 복원·삭제 실행 경로 정리 (2026-10-28 갱신)

## 전달할 내용

로컬과 GitHub의 복원·삭제 실행 경로를 맞추고, 현재 스크립트와 다른 옛 안내를 정리했습니다. 최신 `main`을 받은 뒤 `infra/terraform`에서 실행해 주세요.

- 기본 복원은 네트워크 → EKS → 모니터링 IAM → 배스천 → 기존 backend DB Secret 순서입니다. 모니터링 권한은 새 EKS에 다시 연결합니다.
- `deploy-all.ps1`은 `-Profile`만 받으며 바로 적용합니다. DB 생성·백업 데이터 복원·앱 설치는 별도 단계입니다.
- `destroy-all.ps1`은 기본 인프라만 삭제합니다. DB는 `destroy-db.ps1`의 별도 대상이며, 프로젝트 PVC/EBS는 `destroy-all.ps1`이 검증 후 정리합니다. 두 명령 모두 자동 백업을 만들지 않습니다.
- 배스천 고정 IP `x.x.x.x`, S3·ECR 보존 정책은 유지합니다. Kafka·Loki 디스크는 합의한 빈 디스크 재생성 정책을 유지합니다.
- 10월 28일 요청: 배스천 SSH(TCP 22)를 `0.0.0.0/0`으로 허용하도록 공유 Terraform 설정을 변경했습니다. 최신 코드로 삭제 후 복원해도 같은 규칙을 생성하며 기존 개인 키가 필요합니다. RDS·EKS API 접근 범위는 변경하지 않습니다.
- DB 보조 복원 명령의 옵션 전달 오류를 고쳤습니다. `deploy-with-db.ps1`은 기본 미리보기이며 `-Apply`로 적용합니다.
- 개인 로컬 삭제 버튼의 잘못된 `-WritesStopped` 전달과 옛 백업 안내를 제거했습니다. 로컬 옛 작업 폴더는 지우지 않고 실행 경로만 최신 체크아웃으로 변경했습니다.
- 10월 27일 수정: DB 삭제가 사용 중인 PVC 때문에 막히지 않도록 범위를 분리했습니다. 노드 기본 ENI 오인 차단을 수정하고 Auth·Alloy 앱의 정확한 출처를 정리 목록에 추가했습니다. 실행 중 DB가 있어도 조건부 미리보기를 보여 주지만 실제 기본 인프라 삭제는 계속 차단합니다.
- ExternalDNS를 정상 제거한 후 Terraform 상태에 반영할 때 발생한 공급자 잠금 오류를 수정했습니다. 임시 폴더의 잠금 파일만 갱신하고 원래 공급자 버전을 유지합니다.

복원·삭제를 여러 PC에서 동시에 실행하지 말아 주세요. 삭제 전 최신 DB 백업 검증, 실제 삭제 대상 확인이 필요합니다. 실행 순서는 [운영 안내](db-lifecycle.md), 기본 복원은 [복원 안내](infrastructure-restore.md), 삭제 차단 원인은 [삭제 안내](safe-destroy.md)를 참고합니다.

## 코드 받기와 실행 준비

```powershell
git pull --ff-only origin main
cd infra/terraform
$teamProfile = '본인-PC의-팀-프로필명'
aws sts get-caller-identity --profile $teamProfile --region ap-northeast-2
```

저장소 루트의 `main`에서 받고 Account가 `123456789012`인지 확인합니다. 팀원별 AWS CLI 로그인·작업 권한, PowerShell·Terraform·AWS CLI·Python, 기존 배스천 SSH 키와 개인별 DB 백업 설정이 필요합니다. 다른 팀원의 로컬 프로필 이름이나 키 경로를 그대로 복사하지 않습니다. DB 설정 위치는 `infra/database/.local/rds-backup/settings.json`이며 [예제와 준비 절차](../../database/docs/backup-restore.md)를 따릅니다.

## 복원과 삭제 순서

복원은 다음 순서로 진행합니다. 첫 명령은 실제 AWS 자원을 생성합니다.

```powershell
.\deploy-all.ps1 -Profile $teamProfile
# 기본 인프라 준비 후, 목록에서 검증된 백업을 선택합니다.
.\restore-from-s3.ps1 -Profile $teamProfile -Interactive -RdsOnly
```

그다음 회원 DB 계정·Secret과 필요한 Prometheus Operator CRD를 확인한 뒤 배스천에서 `run-all.sh`를 실행합니다. 인프라 명령 성공만으로 앱 배포가 끝나는 것은 아닙니다. [상세 순서](db-lifecycle.md)를 확인합니다.

삭제는 **DB 쓰기 중단 → 최신 app/auth 백업·S3 검증 → DB 삭제 → 기본 인프라 삭제** 순서입니다. 아래 미리보기 뒤 실제 삭제 명령은 각각 `DELETE DB`, `DELETE` 확인을 요구합니다.

```powershell
.\destroy-db.ps1 -Profile $teamProfile -PlanOnly
# 최신 백업 검증과 대상 검토 후에만 실행
.\destroy-db.ps1 -Profile $teamProfile
.\destroy-all.ps1 -Profile $teamProfile -PlanOnly
.\destroy-all.ps1 -Profile $teamProfile
```

**이 삭제 명령들은 새 DB 백업을 자동 생성하지 않습니다.** S3 백업의 기존 7일 만료 규칙은 계속 적용됩니다. 현재 백업의 존재와 복원 검증을 확인하고 삭제합니다.

10월 27일에는 우진 PC에서 실제 백업·복원 검증과 DB/기본 인프라 삭제를 완료했습니다. Karpenter 자동 노드 교체·Argo 설정 변경으로 재검토가 필요했고, 마지막 로컬 임시 파일 잠금은 별도로 정리했습니다. [중단 시 처리](safe-destroy.md)를 먼저 확인하며, 한 번 실행으로 항상 완료된다고 보장하지 않습니다. 수근 PC의 인증·도구·키와 전체 복원은 별도 검증 대상입니다.
