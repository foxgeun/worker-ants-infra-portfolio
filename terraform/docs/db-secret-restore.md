# 인프라 복원 후 DB Secret 자동 연결

대상은 팀 계정 `123456789012`, 서울 `ap-northeast-2`, EKS `worker-ants-dev`, 기존 RDS `worker-ants-dev-postgresql`입니다. 현재 관리자 `postgres`와 앱 계정 `worker_ants_app`의 비밀번호를 그대로 사용합니다.

## 수근님 Windows에서 실행

저장소 최상위에서 Git을 최신화한 뒤 `infra/terraform` 폴더로 이동합니다. PowerShell 5.1/7, AWS CLI v2, Terraform, 팀 계정 로그인 및 기존 공유 backend 설정이 필요합니다. 개인 PC의 Python, SSH 개인키, 다른 사람의 암호화 로컬 파일은 필요하지 않습니다.

```powershell
git pull --ff-only
cd infra/terraform

# 본인 PC의 실제 프로필 이름 사용. 로그인 방식은 팀 계정 설정에 맞게 진행합니다.
aws login --profile my-team-profile
aws sts get-caller-identity --profile my-team-profile

# 생성 없이 계정·실행 파일·복구 소스 확인
.\scripts\Restore-DbSecrets.ps1 -Profile my-team-profile -Preflight

# 이미 복원된 인프라에서 DB 연결 설정 점검만 실행
.\scripts\Restore-DbSecrets.ps1 -Profile my-team-profile -CheckOnly

# 기본 인프라 생성 후 기존 DB Secret 자동 복구
.\deploy-all.ps1 -Profile my-team-profile
```

이미 `AWS_PROFILE`을 본인 팀 프로필로 설정했거나 기본 CLI 인증이 팀 계정이면 기존처럼 `.\deploy-all.ps1`만 실행합니다. 명시한 프로필은 Terraform에도 전달되고 실행 후 기존 환경변수로 돌아갑니다. `-CheckOnly`는 Kubernetes 자원을 생성·수정·삭제하지 않습니다. 기존 실행 중인 백엔드 Pod가 있으면 읽기 전용 DB 로그인까지 검사합니다. 없으면 인증 확인을 보류했다고 표시합니다.

Secret 복구만 다시 시도할 때는 `.\scripts\Restore-DbSecrets.ps1 -Profile my-team-profile`을 실행합니다. 이 명령은 Terraform을 적용하지 않습니다.

## 배스천에서 run-all.sh 실행

`run-all.sh` → `01-base-setup.sh`에서 AWS CLI·kubectl 준비 및 EKS 연결 후 **DB Secret 자동 복구 → 기존 Secret 필수 항목 검사 → Argo CD·앱 설치** 순서로 진행합니다. `01-base-setup.sh`를 직접 실행해도 같은 복구 단계를 거칩니다. Python 표준 라이브러리만 사용하며 추가 pip 패키지는 필요하지 않습니다.

- 이미 사용 가능한 RDS와 SSM SecureString에 보관된 두 계정이 필요합니다. RDS를 새로 만들었다면 데이터·DB 계정 준비를 먼저 끝냅니다. **같은 팀 계정·서울 리전·DB 이름으로 재생성되어 리소스 ID만 달라졌다면, 보관된 기존 두 비밀번호로 현재 DB에 TLS 로그인이 모두 성공한 뒤 Secret을 복구합니다.** ID만 다르다는 이유로 설치를 중단하거나 비밀번호를 새로 만들지 않습니다.
- 관리/앱 Secret 두 개가 없으면 복구하고, 일부 항목만 빠졌으면 기존 값이 일치할 때 빠진 항목만 채웁니다. 비밀번호를 새로 생성하거나 기존 값과 충돌하는 Secret을 덮어쓰지 않습니다.
- **Linux init은 RDS가 `available`이고 두 DB 계정의 TLS 로그인이 성공해야 다음 설치로 진행합니다.** DB 없음·중지·조회 권한 부족·SSM 누락·자격증명 불일치·로그인 실패 시 오류를 표시하고 중단합니다. DB를 자동으로 생성하거나 켜지는 않습니다.
- `07-management/db-secret-restore.tf`가 배스천 역할에 해당 RDS의 `rds:DescribeDBInstances` 및 해당 보관 Parameter의 `ssm:GetParameter` 권한을 정의합니다. 새 배스천에는 `deploy-all.ps1`에서 적용됩니다. 기존 배스천은 이 스택의 계획을 검토·적용하거나 기존 동등 권한을 확인해야 합니다. 이 정책은 다른 기존 정책의 권한을 제한하지 않습니다.
- 현재 보관 Parameter는 `alias/aws/ssm` 키를 사용합니다. 고객 관리 KMS 키로 변경하면 해당 키의 복호화 권한도 별도로 준비해야 합니다.

전체 앱 설치 없이 DB Secret만 점검하거나 복구하려면 **최신 코드가 있는 Linux 배스천**에서 실행합니다.

```bash
cd ~/3rd_project
# Secret/검증 Pod를 생성하거나 수정하지 않는 점검
python3 infra/database/scripts/restore_db_secrets_local.py --check-only

# DB 로그인 확인 후 필요한 Secret만 복구
python3 infra/database/scripts/restore_db_secrets_local.py
```

`--check-only`는 실행 중인 검증 가능한 백엔드 Pod가 없으면 로그인 검증을 보류합니다. 이 결과는 앱 배포 준비 완료를 뜻하지 않습니다. 일반 복구는 기존 Ready 노드에 임시 Pod를 실행해 로그인까지 검사합니다. Git의 백엔드 이미지 digest가 ECR에 남아 있어야 하며 DB 네트워크 연결도 준비되어야 합니다. 이 단계는 회원용 `auth` Secret, Kafka, 기상청·Slack Secret을 복구하지 않습니다.

## Windows 복구의 처리 순서와 보존 범위

1. AWS 계정과 복구 파일을 검사한 뒤 네트워크(01) → EKS(02) → 모니터링 IAM(09) → 배스천(07)을 생성합니다.
2. 운영자 권한으로 현재 RDS 정보를 조회하고, 같은 VPC의 배스천이 SSM Online 상태가 될 때까지 제한된 시간 동안 기다립니다.
3. 배스천이 `/worker-ants/dev/postgresql/credentials`를 `SecureString`으로 복호화합니다. 비밀번호는 프로세스 메모리에만 두고 SSM 실행 인자·명령 이력·Git·Terraform state·로컬 평문 파일에 넣지 않습니다.
4. 계정·리전·클러스터·VPC·DB 리소스 ID를 확인합니다. DB가 사용 가능하면 TLS 인증서와 호스트 이름을 검증하며 두 계정으로 읽기 전용 로그인을 시험합니다. 보관 정보가 이전 DB의 리소스 ID라면 현재 DB의 두 계정 인증에 성공해야만 Secret을 씁니다. 백엔드 Pod가 없으면 기존 Ready 노드에 짧게 검증 Pod를 실행하고 자신이 만든 Pod만 정리합니다.
5. `backend/rds-postgresql-admin`, `backend/rds-postgresql-app` 중 없는 Secret을 현재 주소·기존 계정/비밀번호·공개 RDS CA로 복구합니다. 인증서만 남은 불완전한 Secret은 기존 필드를 보존하고 없는 연결 필드만 추가합니다. 두 Secret의 기존 연결 값이 모두 일치하는지 검사하며, 기존 값과 충돌하면 덮어쓰지 않고 중단합니다. 수정 시 resourceVersion을 검사해 동시에 바뀐 값을 덮어쓰지 않습니다.

DB 시작·생성·비밀번호 변경·사용자 권한 부여·테이블 초기화·데이터 복원·백엔드 배포·Kafka Secret 복구는 이 절차에 포함하지 않습니다. 검증 SQL은 읽기 전용이며 스키마와 데이터를 바꾸지 않습니다. Windows 복구에서 중지된 DB의 리소스 ID가 보관 정보와 같으면 켜지 않고 Secret 연결만 복구하며 실제 로그인 검사는 보류로 표시합니다. **중지된 DB가 재생성되어 ID가 다르면 검증할 수 없으므로 Secret을 쓰지 않습니다.** DB가 없으면 Windows 복구는 건너뛰고 Linux init은 중단합니다.

### 재생성 시 검증 결과 읽기

- `credential_binding: current_instance`: 보관 정보의 리소스 ID가 현재 DB와 일치합니다. 실제 로그인 결과는 별도 `authentication` 항목을 확인합니다.
- `credential_binding: previous_instance_verified`: 이전 DB의 보관 정보를 사용했지만 현재 DB에서 두 계정의 기존 비밀번호가 모두 검증됐습니다. Secret 복구를 진행할 수 있습니다.
- `credential_binding: previous_instance_unverified`: 점검 모드에서 로그인 검증이 보류됐습니다. DB 연결 준비 완료를 뜻하지 않으며 Secret을 수정하지 않습니다.

자동 복구는 SecureString을 읽기만 하며 보관된 ID나 비밀번호를 바꾸지 않습니다. 이전 ID가 남아 있어도 실행할 때마다 현재 DB에서 두 비밀번호를 검증하므로 배스천에 `ssm:PutParameter` 권한을 추가할 필요가 없습니다. 운영자가 보관 ID를 현재 값으로 갱신할 때도 두 계정 인증부터 확인하고, 비밀번호와 다른 필드는 유지해야 합니다. DB 계정이 없거나 비밀번호가 실제로 다르면 자동 생성·초기화로 해결하지 않고 DB 담당자에게 확인합니다.

## 중단될 때 확인할 사항

- 다른 계정/리전, 다른 VPC, 누락된 SecureString, 비밀번호 불일치, 인증 실패는 자동 비밀번호 재설정으로 해결하지 않습니다. 재생성된 RDS의 다른 리소스 ID는 위의 기존 비밀번호 검증 절차로 처리합니다. 검증이 실패하면 DB 담당자가 실제 DB와 자격증명을 먼저 확인해야 합니다.
- 새 EKS의 노드 보안 그룹과 DB 보안 그룹 사이 통신이 막힌 경우에도 DB 비밀번호를 바꾸지 않습니다. DB 네트워크 연결 작업을 별도로 점검합니다.
- 배스천 SSM, EKS 접근, `ssm:GetParameter` 및 KMS 복호화 권한이 필요합니다. Windows 복구는 RDS 정보를 운영자 PC에서 조회하며, Linux init은 위 Terraform 조회 정책을 사용합니다. 기존 팀 운영자 프로필은 STS/EKS/RDS/EC2 조회와 SSM 명령 실행·결과 조회 권한이 필요합니다.
- 배스천 첫 부팅 또는 노드 준비가 늦으면 복구 단계가 실패할 수 있습니다. 기본 인프라가 이미 생성되었더라도 DB Secret 단계 실패를 전체 성공으로 표시하지 않습니다. 준비 상태 확인 후 Secret 복구만 재실행합니다.
- 앱의 마이그레이션 initContainer가 있으면 검토 전 중단합니다. 앱 배포와 DB 마이그레이션은 담당자 절차를 따릅니다.
- 향후 비밀번호를 변경하면 이 SecureString도 보안 절차로 갱신해야 합니다. 자동으로 오래된 값으로 되돌리거나 다른 DB에 적용하지 않습니다.

## 암호화 보관

두 계정 정보를 **Standard SecureString 한 개**에 보관합니다. `alias/aws/ssm`으로 암호화하며, 등록 당시 RDS의 내부 리소스 ID를 기록합니다. 재생성 후 ID가 다르면 현재 DB의 두 계정 로그인으로 사용 가능 여부를 다시 검증합니다. 공개 CA는 저장하지 않고 AWS 공개 trust store에서 가져옵니다. Parameter는 기본 Terraform 스택과 분리되어 기본 인프라 삭제 후에도 남습니다. 삭제 스크립트의 동작은 이 변경에서 수정하지 않습니다.

2026-10-19에 두 계정의 기존 비밀번호로 실제 DB 읽기 전용 인증이 되는지 확인하고 등록했습니다. 앱 Secret에는 인증서 필드만 남은 상태도 확인되어, 빠진 연결 필드 복구를 포함합니다. 검증 결과는 PR에 기록하며 실제 전체 인프라 삭제/재생성이나 수근님 PC 직접 실행 여부와 구분합니다. 이 문서와 코드에 비밀번호를 추가하지 않습니다.

## 배포 없는 모의 시험

```powershell
.\scripts\Test-DeployAll.ps1
.\scripts\Test-RestoreDbSecrets.ps1
python ..\database\scripts\test_restore_db_secrets_worker.py
python ..\database\scripts\test_restore_db_secrets_local.py
python ..\database\scripts\test_init_db_secret_flow.py
```

시험의 AWS·Kubernetes·DB는 가짜 클라이언트입니다. 마지막 시험에는 Linux Bash 또는 Windows Git Bash가 필요합니다. 테스트용 Python은 개발/CI 검증에 필요하며 Windows 복원 명령을 실행하는 팀원 PC에는 필요하지 않습니다. Linux init은 배스천의 Python 3을 사용합니다.
