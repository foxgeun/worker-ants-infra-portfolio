# AWS 공통 인프라 — Terraform

DB를 삭제한 뒤 App·Auth·MLflow 백업을 함께 복구하려면 [세 DB 자동 복구 안내](../database/docs/three-db-recovery.md)를 참고합니다. `Restore-DB.cmd` / `restore-from-s3.ps1`이 최신 세 DB 종료 백업을 선택합니다. `deploy-all.ps1`·`destroy-all.ps1`의 기본 인프라 범위는 변경하지 않습니다.

> 2026-10-26 계정 이전 준비 브랜치: 새 계정은 `123456789012`이며 최종 전환 전 배스천은 임시 IP `x.x.x.x`을 사용합니다. 기존 `x.x.x.x`은 전환 후에도 유지할 예정입니다. 전환 완료 여부는 [이전 안내](docs/account-migration-20261026.md)를 먼저 확인합니다.
프로젝트의 AWS 기반 인프라 코드입니다. 서울(`ap-northeast-2`)의 두 가용 영역을 사용합니다. 기본 복원은 네트워크·EKS·모니터링 IAM·배스천과 기존 backend DB Secret을 다루며, 기본 삭제는 프로젝트 런타임·데이터 EBS를 정리한 뒤 배스천·EKS·네트워크 세 스택을 삭제합니다. DB 본체·부속 자원·state는 별도로 관리합니다.

## 복원·삭제 실행

현재 삭제 절차는 [기본 인프라 삭제 안내](docs/safe-destroy.md)가 기준입니다. 복원은 01-network → 02-eks → 09-monitoring-storage → 07-management이며, 삭제는 프로젝트 런타임·선택 PVC/EBS 정리 → 07-management → 02-eks → 01-network입니다. DB 본체·부속 자원·08 state는 담당자가 먼저 별도 정리합니다.

```powershell
# infra/terraform 폴더에서 기존 생성 스크립트 실행
.\deploy-all.ps1

# 팀원 PC의 프로필 이름을 지정하여 복원
.\deploy-all.ps1 -Profile my-team-profile

# 현재 DB Secret 복구 사전점검만 실행 (인프라 배포 없음)
.\scripts\Restore-DbSecrets.ps1 -Profile my-team-profile -CheckOnly

# 기본 인프라 삭제 사전 점검·계획만 확인
.\destroy-all.ps1 -PlanOnly

# 사전 점검 → 세 스택 계획 검토 → DELETE 입력 → 순차 삭제
.\destroy-all.ps1

# 팀원마다 AWS CLI 프로필 이름이 다른 경우
.\destroy-all.ps1 -Profile my-team-profile
```

- 생성은 네트워크 → EKS → 모니터링 IAM → 배스천 → 기존 DB Secret 연결 순서입니다. [팀원 실행 및 DB Secret 자동 복구 안내](docs/db-secret-restore.md)를 따릅니다. 기존 비밀번호와 데이터를 유지하며 DB 시작·생성·SQL 초기화·앱 배포는 별도입니다.
- `DELETE` 확인 후 프로젝트 Argo 앱·Kafka·Ingress/LoadBalancer·선택 PVC/EBS·Karpenter 노드·컨트롤러 SG 연결을 정상 절차로 정리하고 배스천 → EKS → 네트워크를 삭제합니다. DB 본체·부속 자원과 08 state는 건드리지 않습니다. DB가 VPC를 사용 중이거나 소유권이 불명확하거나 컨트롤러 정리가 실패하면 중단합니다. 강제 detach/finalizer 제거는 하지 않습니다.
- 삭제 프로필은 `-Profile` → `AWS_PROFILE` → 등록된 `default` → 등록된 프로필이 하나뿐이면 그 이름 순서입니다. `eks-seoul` 이름을 새로 만들 필요는 없습니다. 특정 PC·작성자 전용이 아니며 필요한 팀 계정 권한이 있는 모든 팀원이 사용할 수 있습니다. 선택이 모호하거나 지정한 이름이 없으면 안내 후 중단하고, 실제 팀 계정 `123456789012`인지 별도로 확인합니다. [팀원 공통 사용 및 프로필 확인 방법](docs/safe-destroy.md#모든-팀원의-windows-pc에서-공통-사용)을 참고합니다.
- `Delete-Seoul.cmd`도 동일한 기본 인프라 삭제를 호출합니다. `-Apply:$false`는 `-PlanOnly`와 같은 미리보기이고, `-Apply`를 붙여도 `DELETE` 확인을 생략하지 않습니다.
- ECR 이미지·모든 S3 데이터(state·백업·모니터링)·배스천 고정 EIP는 보존합니다. 선택한 Kafka·Loki·Kubecost PVC/EBS의 현재 데이터는 삭제하며 자동 백업은 만들지 않습니다. [정확한 자동 정리 범위와 비용 잔존 안내](docs/safe-destroy.md)를 확인합니다.
- 삭제는 스크립트 위치를 기준으로 실행합니다. PowerShell 5.1/7, AWS CLI, Terraform과 공유 backend 설정이 필요합니다. 개인 프로필·키·DB 암호는 Git에 넣지 않습니다.
- 배스천이 있으면 SSM으로 읽기 전용 Kubernetes 조회를 실행합니다. 필요한 SSM/EKS 조회 권한이 없거나 배스천이 오프라인이면 삭제를 막습니다. 권한은 이 스크립트가 추가하지 않습니다.
- 과거 `destroy-with-db-backup.ps1` 및 DB 포함 자동 삭제 문서는 현재 기본 삭제 경로가 아닙니다. DB의 별도 작업은 담당자가 범위를 확인한 뒤 진행합니다.

DB 본체·부속 자원·DB state 관리 항목과 프로젝트 PVC 데이터용 미연결 EBS를 함께 정리하려면 [DB 전용 정리 안내](docs/db-destroy.md)의 `destroy-db.ps1`을 사용합니다. `-PlanOnly`는 DB 계획과 EBS 목록·용량만 확인하며, 실제 삭제는 `DELETE DB` 확인이 필요합니다. DB 데이터·RDS 자동 백업·DB 로그와 목록에 표시된 Kafka/모니터링 등 PVC EBS 데이터는 삭제됩니다. DB가 이미 없어도 미연결 EBS를 정리할 수 있습니다. 사용 중인 디스크는 강제 detach하지 않으며, 무료 PVC/PV 객체 자체는 삭제하지 않습니다. S3 백업·ECR 이미지·빈 DB state 파일·노드 루트 디스크는 보존합니다. 기본 `destroy-all.ps1`의 범위와 동작은 그대로입니다.

## 포함 범위

| 경로 | 역할 |
|---|---|
| `bootstrap/` | Terraform state용 S3, 선택적으로 기존 운영자가 사용할 EKS 접근 IAM 역할 |
| `modules/network/` | VPC·서브넷·NAT·라우팅의 공통 모듈 |
| `stacks/01-network/` | 2개 AZ의 public/app/data 서브넷, NAT 2개, S3 Gateway endpoint |
| `stacks/02-eks/` | EKS, AZ별 기본 시스템 노드 1대씩, EKS 접근 설정·기본 add-on·EBS CSI, Karpenter의 AWS 측 IAM/SQS/EventBridge 기반 |
| `stacks/05-edge/` | 별도 선택 구성(기본 원클릭 복원에서 제외): Terraform ALB·target group·CloudFront·정적 S3·ACM·기존 Route53 zone의 레코드 |
| `stacks/07-management/` | 선택 구성: 운영자 접속용 EC2, 제한된 SSH·EKS API 접근, 도구 설치 |
| `stacks/08-postgresql-rds/` | 삭제 가능한 개발용 PostgreSQL RDS, private data subnet·EKS node SG 연결 |
| `stacks/09-monitoring-storage/` | Loki·Tempo 전용 비공개 S3·14일 만료·ServiceAccount별 IRSA. [EKS 복원 후 자동 갱신·삭제 시 보존](stacks/09-monitoring-storage/README.md) |
| `stacks/11-container-registry/` | EKS와 분리해 보존하는 기존 ECR 저장소 3개. 기존 환경은 상태 이전을 먼저 완료해야 함 |
| `scripts/` | 로컬 도구 준비와 배포 없는 검증 |

숫자는 기존 스택 식별자를 유지합니다. 빠진 번호가 오류는 아닙니다.

초기 공통 패키지에서 별도로 다뤘던 범위:

- Kafka 전용 노드, Strimzi·Kafka·토픽·사용자 설정. 기존 `../kafka`는 이 패키지의 적용 대상이 아닙니다.
- Aurora는 포함하지 않습니다. 개발 PostgreSQL과 DB Secret·백업/복원 연결은 `08-postgresql-rds`, `../database`에 추가했습니다. EKS 스택의 `worker-ants-dev-redis`는 삭제 가능한 임시 캐시이며, 다른 캐시는 별도 데이터 정책이 필요합니다.
- 백엔드/AI/프런트 앱, 앱별 ECR·Pod Identity·Secret을 묶은 서비스 스택, 모델 학습 자동화.
- Helm·Kubernetes workload·Karpenter controller/NodePool, Istio·KEDA·모니터링 설치.
- AWS 로그인 정보·개인 키·DB 암호·state·plan·로컬 복구 기록. 공유 설정 10개 파일의 팀 계정·리소스 식별자·EKS 접근 principal·SSH 공개키는 공통 구성으로 포함합니다.

`data` 서브넷 자체는 네트워크 구획이며, DB 인스턴스는 `08-postgresql-rds`에서 만듭니다. EBS CSI와 Karpenter IAM은 공통 기반입니다. 파일 변경만으로 AWS 배포가 실행되지는 않습니다.

## 담당자 간 연결

인프라 담당자는 VPC·서브넷·EKS·IAM 기반을 관리합니다. Kafka와 백엔드 담당자는 각자의 workload 및 추가 용량 요구를 정합니다. EKS에는 기본 시스템 노드 2대만 포함되므로 Kafka 3개 브로커나 전체 모니터링 도구의 용량이 확보됐다는 뜻은 아닙니다.

Karpenter controller를 맡은 담당자에게 `02-eks`의 `handoff` 출력에서 역할 이름·큐·클러스터·서브넷 정보를 전달합니다. AWS 기반과 Helm/controller 설정을 두 곳에서 중복 생성하지 않습니다.

### 현재 운영 ALB와 별도 `05-edge` 구분

현재 서비스는 **Ingress 기반 ALB**를 사용합니다. 아래의 "TargetGroupBinding 연결 필요"는 **별도 `05-edge`를 선택해 적용하는 경우**에 대한 설명이며, 현재 서비스 ALB의 연결이 미완료라는 뜻이 아닙니다.

| 구분 | 현재 운영 중인 Ingress 기반 ALB | 별도 선택 구성 `05-edge` |
|---|---|---|
| 설정·관리 주체 | Kubernetes Ingress와 AWS Load Balancer Controller. Ingress Group은 `worker-ants-shared-alb` | Terraform이 ALB·target group·CloudFront·정적 S3·ACM·Route53 레코드를 구성 |
| ALB → 앱 연결 | 도메인별 Ingress 규칙으로 Istio ingress gateway 또는 백엔드 target group에 전달 | Terraform이 만든 외부 target group에 Istio ingress를 연결하는 플랫폼 담당자의 `TargetGroupBinding` 작업이 추가로 필요 |
| ALB 구간 | 조회 시 HTTP 80 리스너 사용. `ondoshop.site`·`www.ondoshop.site` → Istio gateway, `backend.local` → 백엔드 | CloudFront → ALB HTTPS 443, ALB → Istio HTTP 8080, 준비 상태 점검 15021 |
| 기본 원클릭 복원 | `deploy-all.ps1`은 01-network → 02-eks → 09-monitoring-storage → 07-management를 복원. Ingress·Istio·앱 설치와 트래픽 검증은 별도 단계 | 기본 원클릭 복원에 포함되지 않음. 입력·담당자 간 연결·DNS/인증서가 확정된 뒤 별도 검토 |

**2026-10-28 조회 결과:** 서비스 ALB `k8s-workerantsshareda-db44102586`은 Active였고, Istio gateway와 백엔드 target group의 대상은 각각 2개씩 Healthy였습니다. 이는 ALB 대상 등록·헬스체크 확인 결과이며, 모든 서비스 기능이나 브라우저 HTTPS 구간의 검증 완료를 의미하지 않습니다. ALB 이름·DNS·대상 수는 복원이나 스케일링으로 바뀔 수 있으므로 재생성 후에는 현재 Ingress 규칙과 target health를 다시 확인합니다.

현재 서비스의 Ingress 설정은 [frontend Ingress](../../frontend/k8s/frontend-ingress.yaml)와 [서비스 배포 안내](../../frontend/)를 따릅니다. 현재 ALB 구간의 HTTP 설정과 `05-edge`의 HTTPS 설계를 혼동하지 않습니다. 브라우저 HTTPS·DNS/CDN·인증서 종단은 실제 운영 설정을 별도로 확인해야 합니다.

`05-edge`를 새로 선택하는 경우에는 [별도 HTTPS edge 안내](stacks/05-edge/README.md)를 따릅니다. 이 스택만 적용하고 아직 `TargetGroupBinding`과 준비된 Istio 대상을 연결하지 않았다면 ALB가 503을 반환할 수 있습니다. 도메인·hosted zone도 외부에서 준비해야 합니다. 현재 서비스 ALB를 이 스택으로 자동 인수하거나 두 관리 방식을 혼합하지 않습니다.

## 사전 준비

- Terraform `1.15.9` 기준으로 검증하며, AWS 공급자와 외부 모듈 버전은 lock/code에 고정합니다.
- 개인별로 승인된 AWS 로그인과 대상 계정을 사용합니다. 저장소에 AWS 자격 증명을 넣지 않습니다.
- 팀 서울 기본 복원은 Git에 포함된 4개 스택의 설정 8개를 사용합니다. DB 생성·삭제용 `08-postgresql-rds` 설정 2개도 포함합니다. 해당 파일에는 암호·액세스 키·세션 토큰·개인 키를 추가하지 않습니다.
- 다른 스택이나 다른 환경을 새로 구성할 때는 `terraform.tfvars.example`, `backend.hcl.example`을 참고하여 로컬 설정을 준비합니다. DB 암호·개인별 백업 설정과 state·plan은 계속 Git 제외 대상입니다.
- 예제 계정 `123456789012`, 문서용 IP·도메인·AMI·SHA256은 실제 값으로 교체해야 합니다.
- 모든 스택의 `project_name`, `environment`, state bucket/key를 일치시킵니다. 예제 프로젝트는 `infra-project/dev`입니다.
- EKS 버전/add-on 버전, 인스턴스 용량과 비용을 대상 계정·리전에서 확인합니다.

팀 서울 환경은 포함된 backend 설정으로 공유 S3 state에 연결합니다. state 파일 자체는 Git에 포함하지 않습니다. 다른 환경에 적용하려면 먼저 담당자에게 올바른 backend와 state 소유권을 확인해야 합니다. 빈 state로 기존 인프라에 적용하거나 과거 plan을 재사용하지 않습니다.

## 배포 없는 검증

아래는 `infra/terraform` 폴더에서 실행합니다. 실제 AWS 생성·수정은 하지 않습니다. `init -backend=false`도 공급자/모듈 다운로드에는 인터넷이 필요합니다.

```powershell
./scripts/Test-Local.ps1 -Initialize
```

Terraform이 PATH에 없으면 `-TerraformExecutable 'terraform 실행 파일 경로'`를 지정합니다. 검증은 format, validate, AWS mock 테스트와 EKS 변수 제한 테스트를 실행합니다. 클라우드 연결·인증·실제 부하를 확인하는 테스트는 아닙니다.

## 수동 배포 순서

`bootstrap → 01-network → 02-eks` 순서로 검토합니다. `05-edge`와 `07-management`는 입력과 필요성이 확정된 뒤 선택합니다. 아래는 새 환경의 일반 절차이며 현재 운영 환경 복구 명령이 아닙니다.

1. `bootstrap`은 처음에 로컬 state로 계획·적용합니다. 만든 state 버킷으로 옮길 때 `backend.tf.example`, `backend.hcl.example`을 검토하여 `terraform init -migrate-state`를 실행합니다. 초기 state부터 안전하게 보관합니다.
2. 각 스택의 실제 tfvars/backend 파일을 준비하고 초기화합니다.
3. 저장한 plan의 계정·리전·추가/삭제 대상을 검토한 후 해당 plan을 수동 적용합니다.

```powershell
terraform '-chdir=stacks/01-network' init '-backend-config=backend.hcl' '-lockfile=readonly'
terraform '-chdir=stacks/01-network' plan '-out=network.tfplan'
# 검토한 계획에 대해서만 실행합니다.
terraform '-chdir=stacks/01-network' apply network.tfplan
```

EKS 운영자 역할은 기존 IAM principal을 명시적으로 지정할 때만 bootstrap에서 생성합니다. 그 출력 ARN을 `02-eks`의 `admin_role_arns`에 넣습니다. 사용자 비밀번호와 IAM 사용자 자체는 이 패키지가 관리하지 않습니다.

NAT·EKS·EC2·ALB 등의 시간 요금과 보존 저장소 비용은 별도 발생합니다. 검증 명령은 배포 명령과 구분하고 실제 apply/destroy는 담당자가 계획을 확인한 뒤 실행합니다.
