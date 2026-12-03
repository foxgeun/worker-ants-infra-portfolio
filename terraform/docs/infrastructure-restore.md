# 기본 인프라 복원

> 2026-10-27 갱신: 계정 이전은 완료됐으며 보존 배스천 IP는 `x.x.x.x`입니다. 기본 인프라는 오늘 삭제됐고 다음 복원에서 같은 IP를 다시 연결합니다. 이후 실제 상태는 AWS에서 확인합니다([이전 기록](account-migration-20261026.md)).
대상은 팀 계정 `123456789012`, 서울 `ap-northeast-2`, `worker-ants-dev`입니다. 현재 `deploy-all.ps1`의 실제 동작을 설명합니다. 전체 복원·삭제 순서는 [운영 순서](db-lifecycle.md)를 따릅니다.

## 실행

저장소의 `main` 브랜치에서 최신 코드를 받고 `infra/terraform`으로 이동합니다. 개인 AWS 로그인·키는 Git에 포함되지 않습니다.

```powershell
git pull --ff-only origin main
cd infra/terraform
$teamProfile = '본인-PC의-팀-프로필명'
aws sts get-caller-identity --profile $teamProfile --region ap-northeast-2
.\deploy-all.ps1 -Profile $teamProfile
```

`Account`가 `123456789012`인지 확인합니다. 프로필을 생략하면 현재 AWS CLI 인증 설정을 사용합니다. 프로필 이름이 리전을 결정하는 것은 아닙니다.

**이 명령은 미리보기가 아닙니다. 각 스택에서 `terraform apply -auto-approve`를 실행하므로 별도의 yes 입력 없이 AWS 자원을 변경합니다.** 현재 기본 명령은 `-Profile`만 받습니다. 과거 `-PlanOnly`, `-Apply`, `-RebuildInfrastructure`, `-RdsOnly`를 여기에 붙이지 않습니다.

## 처리 범위

`계정·복구 파일 확인 → 01-network → 02-eks → 09-monitoring-storage → 07-management → 기존 DB Secret 연결`

| 단계 | 작업 |
|---|---|
| 01 | VPC·서브넷·NAT·라우팅 |
| 02 | EKS·시스템 노드·add-on·EBS CSI·Karpenter AWS 권한 및 스택에 정의된 Redis |
| 09 | 보존한 Loki·Tempo·Grafana IAM 역할을 새 EKS OIDC에 연결. 기존 저장소 구성도 Terraform으로 확인 |
| 07 | 배스천·SSM·접속 권한, 보존된 고정 IP 연결 |
| DB Secret | 기존 RDS와 SSM 접속 정보를 확인해 `backend/rds-postgresql-admin`, `backend/rds-postgresql-app` 등록·보완 |

**RDS 생성·시작, DB 데이터 복원, 회원용 auth 설정 전체, Kafka/Loki 설치와 PVC 생성, 앱 배포는 이 명령의 완료 범위가 아닙니다.** RDS가 없으면 Windows DB Secret 단계는 건너뜁니다. 잘못된 자격증명이나 충돌하는 Secret을 임의로 덮어쓰지 않습니다. [DB Secret 상세](db-secret-restore.md)를 참고합니다.

## 필요한 준비

- PowerShell 5.1/7, Terraform, AWS CLI 및 팀 계정의 실행 권한.
- 최신 코드에 포함된 01·02·09·07의 `backend.hcl`, `terraform.tfvars.json`, 공급자 lock 파일. 기존 공유 state 버킷 `worker-ants-dev-123456789012-tfstate`가 남아 있어야 합니다.
- 보존된 `bastion-eks-access-role`·`bastion-eks-profile`, ECR 이미지, 필요한 SSM Parameter. 새 계정을 처음 구성하는 bootstrap 명령이 아닙니다.
- 배스천 EIP `x.x.x.x` / 공유 설정의 `management_eip_allocation_id`. AWS에서 직접 반납하면 조회가 실패합니다. 일반 복구가 다른 IP를 대신 할당하지 않습니다.
- 동일한 환경의 복원·삭제·Terraform 실행은 팀에서 한 명씩 진행합니다. 전역 `TF_DATA_DIR`·대상 변경용 `TF_VAR_*` 등 별도 환경 설정은 실행 전 확인합니다.

## 확인과 실패 처리

모든 backend 파일과 계정 사전 확인 후, 각 스택의 `init -reconfigure`와 `apply`를 순서대로 실행합니다. init/apply가 실패하면 다음 단계와 최종 Secret 등록은 실행하지 않습니다. **이미 적용된 앞 단계 자원을 자동으로 롤백하지 않습니다.**

기본 명령은 `Team-Lifecycle.ps1`의 저장 계획·교체 차단 검증기를 사용하지 않습니다. 변경 계획을 먼저 검토하려면 필요한 스택에서 직접 `terraform plan`을 수행합니다. 새 VPC/EKS 출력이 아직 없으면 후속 스택 계획은 만들 수 없습니다. 기존 계획 파일을 다음 복구에 재사용하지 않습니다.

```powershell
terraform '-chdir=stacks/07-management' output -json handoff
# 기본 인프라 적용 후, 기존 RDS의 Secret 연결만 재시도
.\scripts\Restore-DbSecrets.ps1 -Profile $teamProfile
```

`public_ip`는 `x.x.x.x`이며 SSH 사용자는 `ubuntu`입니다. 배스천 첫 부팅·SSM·노드 준비가 늦어 Secret 단계가 실패했다면 해당 준비 상태를 확인하고 Secret 단계만 재시도합니다. 스크립트 종료가 앱 정상 동작까지 증명하지는 않습니다.

## 배포 없는 검증

```powershell
.\tests\deploy-entrypoint.ps1
.\tests\deploy-retained-ip.ps1
.\scripts\Test-RestoreDbSecrets.ps1
```

외부 AWS·Terraform 호출을 모의 실행해 순서, 각 단계 실패 시 중단, 프로필 복원 등을 검사합니다. 실제 클라우드 재생성 시험은 별도입니다.
