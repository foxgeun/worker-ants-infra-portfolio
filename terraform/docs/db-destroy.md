# RDS 전용 삭제

`destroy-db.ps1`은 계정 `123456789012`, 서울 `ap-northeast-2`의 `worker-ants-dev-postgresql`과 DB 전용 부속 자원만 정리합니다. **Kafka·Loki·Prometheus·Kubecost의 PVC/EBS는 조회하거나 삭제하지 않습니다.** 디스크 사용 여부와 RDS 삭제를 분리했습니다.

## 미리보기와 실제 실행

최신 코드의 `infra/terraform`에서 본인 CLI 프로필을 지정합니다.

```powershell
# 읽기 전용 사전점검과 Terraform 삭제 계획. 실제 삭제 없음
./destroy-db.ps1 -Profile my-team-profile -PlanOnly

# 별도 승인된 삭제 시간에만 실행. DELETE DB 확인 필요
./destroy-db.ps1 -Profile my-team-profile
```

`-Apply:$false`도 미리보기입니다. `-Apply`를 붙여도 확인을 생략하지 않으며 `-PlanOnly`와 함께 사용할 수 없습니다. 프로필은 명시적 `-Profile` → `AWS_PROFILE` → 등록된 `default` → 유일한 프로필 순서로 선택합니다. 다른 계정·모호한 프로필은 차단합니다.

**실제 실행하면 app/auth 등 RDS의 모든 데이터, RDS 자동 백업과 DB 로그가 삭제됩니다. 새 백업이나 최종 스냅샷을 만들지 않습니다.** 삭제 전 팀원과 쓰기 중단 시점을 맞추고, 현재 DB의 필요한 데이터를 별도로 백업·검증해야 합니다. 오래된 S3 백업의 존재만으로 최신 데이터 보존을 보장하지 않습니다.

## 정확한 범위

| Terraform 주소 | 대상 |
|---|---|
| `aws_db_instance.this` | PostgreSQL RDS 본체 |
| `aws_db_subnet_group.this` | DB 서브넷 그룹 |
| `aws_db_parameter_group.this` | PostgreSQL 17 파라미터 그룹 |
| `aws_security_group.this` | DB 전용 보안 그룹 |
| `aws_vpc_security_group_ingress_rule.application` | EKS → DB 5432 규칙 |
| `aws_cloudwatch_log_group.postgresql` | DB 로그 그룹 |
| `terraform_data.network_contract` | DB state의 네트워크 계약 |

공유 `08-postgresql-rds` state와 실제 자원의 고유 ID·소유 태그·ARN·VPC를 대조합니다. 다른 DB가 공유하는 부속 자원, 삭제 보호, state 불일치, 잘못된 삭제 정책은 계속 차단합니다. 삭제 보호를 자동으로 해제하지 않습니다.

PVC/EBS·기본 인프라·S3 백업·Terraform state 파일·ECR·Secrets Manager·Kubernetes Secret·기존 수동 스냅샷은 이 명령의 대상이 아닙니다. **DB가 없어도 남은 EBS를 지우는 명령으로 사용할 수 없습니다.** 프로젝트 디스크 정리는 [기본 인프라 삭제](safe-destroy.md)의 소유권 검증 절차가 담당합니다.

## 처리 순서

1. CLI 계정과 DB backend의 버킷/key/리전·암호화·잠금을 검증합니다.
2. DB state와 실제 RDS·부속 자원의 일치 및 공유 여부를 검사합니다. DB가 없고 DB 관리 state도 비어 있으면 종료합니다.
3. ACL 제한 임시 폴더에서 기존 provider 잠금과 동일 backend를 사용해 `terraform plan -destroy`를 생성합니다. 생성용 DB 암호나 EKS 접속은 필요하지 않습니다.
4. DB 주소의 삭제/no-op만 허용합니다. `-PlanOnly`이면 확인 입력과 apply 없이 종료합니다.
5. 실제 실행은 `DELETE DB` 확인 후 state와 자원을 재검사하고 저장 계획을 적용합니다. 이후 DB 관리 state와 실제 부속 자원의 부재를 확인합니다. 기본 인프라와 PVC/EBS는 건드리지 않습니다.

부분 실패 시 현재 자원과 state를 먼저 확인하고 새 미리보기를 생성합니다. state 파일을 지우거나 `state rm`으로 실제 자원을 숨기지 않습니다.

## 전체 인프라를 내릴 때

최신 백업 검증 → RDS 삭제 → DB ENI 정리 확인 → `destroy-all.ps1 -PlanOnly` 재검토 → 승인된 기본 인프라 삭제 순서입니다. `destroy-all.ps1`이 앱/GitOps와 프로젝트 PVC/EBS를 정리한 후 배스천 → EKS → 네트워크를 내립니다. DB가 실행 중일 때도 인프라 미리보기는 조건을 표시하지만 실제 삭제는 차단합니다.

## 검증과 권한

Windows PowerShell 5.1/7, 프로젝트 요구 버전 Terraform·AWS CLI를 사용합니다. DB state 조회·쓰기·잠금 및 DB 부속 자원의 조회·삭제 권한이 필요합니다. 이 명령에 PVC용 `ec2:DeleteVolume` 권한은 필요하지 않습니다. 미리보기는 실제 삭제 권한이나 최종 삭제 성공을 보장하지 않습니다.

```powershell
./tests\db-destroy.ps1
```

회귀 테스트는 AWS/Terraform 경계를 가짜 도구로 대체합니다. 사용 중이거나 미연결인 PVC가 있어도 DB 미리보기·삭제가 독립적으로 동작하고 EBS API를 호출하지 않는지, 기존 계정/state/백업 정책 보호가 유지되는지 검증합니다.
