# Loki·Tempo S3 / Grafana CloudWatch IRSA

[팀 요청서](https://app.notion.com/p/S3-IRSA-3f8ca30e37928079adc0d01d1783ec81)에 맞춰 서울 개발 EKS의 로그·트레이스 저장소를 구성합니다.

| 항목 | Loki | Tempo |
|---|---|---|
| S3 이름 | `worker-ants-loki-data-dev-123456789012` | `worker-ants-tempo-data-dev-123456789012` |
| IAM 역할 이름 | `worker-ants-dev-loki-s3` | `worker-ants-dev-tempo-s3` |
| Namespace | `monitoring` | `monitoring` |
| ServiceAccount | `lgtm-loki` | `lgtm-tempo` |

버킷은 퍼블릭 접근을 모두 차단하고 ACL을 비활성화합니다. SSE-S3(AES256) 암호화와 HTTPS 전용 정책을 적용합니다. 객체는 생성 후 14일에 만료 대상이 되며 AWS의 비동기 Lifecycle 처리로 삭제됩니다. 정확히 336시간째 삭제된다는 뜻은 아닙니다. 미완료 multipart 업로드는 7일 후 정리합니다. 새 버킷은 버전 관리를 활성화하지 않습니다.

각 역할은 자기 버킷의 `ListBucket`, 객체의 `GetObject/PutObject/DeleteObject`만 허용합니다. 현재 EKS OIDC와 정확한 ServiceAccount `sub`, `aud=sts.amazonaws.com` 조건을 모두 요구합니다. EC2 노드 IAM 역할에는 정책을 연결하지 않습니다.

Grafana는 별도 `worker-ants-dev-grafana-cloudwatch` 역할과 `monitoring/lgtm-metrics-grafana` ServiceAccount를 사용합니다. 기존 AWS 관리형 `CloudWatchReadOnlyAccess` 정책을 유지하며 현재 EKS OIDC와 STS audience를 동일하게 검증합니다. Grafana용 S3 버킷은 생성하지 않습니다.

## 적용

`01-network`, `02-eks`가 먼저 있어야 합니다. 기존 OIDC 공급자와 양쪽 App 라우팅 테이블에 연결된 S3 Gateway Endpoint를 조회·검증합니다. 이 스택은 네트워크와 Endpoint를 중복 관리하지 않습니다. S3 경로는 서울 리전 Endpoint를 이용하며, STS 등 다른 서비스의 네트워크 경로·NAT 비용까지 없애지는 않습니다. 이 구성만으로 금융권 규제 준수가 입증되는 것은 아닙니다.

팀 저장소의 `backend.hcl`과 `terraform.tfvars.json`을 사용합니다. 예제 파일로 덮어쓰거나 추가 `terraform.tfvars`를 만들지 않습니다. 인증정보는 각자 AWS CLI 프로필로 준비하고, credential_process 처리는 기존 공통 실행기를 사용합니다.

```powershell
# infra/terraform에서 실행. 본인의 프로필 이름으로 바꿉니다.
.\deploy-with-db.ps1 -Profile my-team-profile -MonitoringOnly -PlanOnly
# 현재 계정·리전 및 이 스택의 S3 2개/역할 3개 범위인지 검토 후:
.\deploy-with-db.ps1 -Profile my-team-profile -MonitoringOnly -Apply
```

S3 버킷 이름은 전역에서 유일해야 합니다. 다른 계정이 이름을 사용 중이면 생성이 실패합니다. 기존 버킷을 임의로 가져오거나 덮어쓰지 않습니다.

## 모니터링 담당자에게 전달

`loki_bucket_name`, `tempo_bucket_name`, `loki_role_arn`, `tempo_role_arn`, `grafana_cloudwatch_role_arn` 출력을 전달합니다. `handoff.workloads`의 기존 S3 정보는 유지하고, `handoff.grafana`에 Grafana의 ServiceAccount·역할·annotation을 별도로 제공합니다. 아래 조각은 ServiceAccount 메타데이터 예시이며 chart마다 values 경로는 다릅니다.

```yaml
metadata:
  name: lgtm-loki # Tempo는 lgtm-tempo
  namespace: monitoring
  annotations:
    eks.amazonaws.com/role-arn: <해당 워크로드 Role ARN>
    eks.amazonaws.com/sts-regional-endpoints: "true"
```

파드가 해당 ServiceAccount를 사용하도록 설정하고, 기존 파드는 재생성한 뒤 STS 역할 및 S3 접근을 확인합니다. AWS 리소스 생성만으로 실행 중인 Loki/Tempo가 S3에 연결되는 것은 아닙니다. Helm 배포와 버킷·region 설정은 모니터링 담당자의 작업입니다. 장기 Access Key는 필요 없습니다.

14일 S3 삭제 정책은 Loki·Tempo 내부 retention 설정과 별개입니다. 담당자는 내부 보관기간을 14일 이하로 맞추고 조회 가능 기간을 확인해야 합니다. 버킷에 데이터가 있으면 저장·요청 비용이 발생합니다.

## 복원·삭제

기본 인프라 복원은 `02-eks` 적용 직후 이 스택의 **새 plan을 생성해 적용**합니다. EKS 재생성으로 바뀐 OIDC를 조회하고 Loki·Tempo·Grafana 역할의 정확한 ServiceAccount와 STS audience 조건까지 AWS에서 확인합니다. 실패하면 후속 적용을 중단합니다. `-RdsOnly`에는 포함하지 않습니다.

이 스택의 JSON 입력은 `account_id="123456789012"`, `project_name="worker-ants"`, `environment="dev"`이며 `state_bucket` 입력은 필요 없습니다. backend 버킷은 `worker-ants-dev-123456789012-tfstate`, key는 `stacks/09-monitoring-storage/terraform.tfstate`입니다. 다른 스택과 마찬가지로 잘못되거나 누락된 설정은 적용 시작 전에 중단합니다.

이미 EKS가 복원됐거나 이 단계만 재시도할 때는 `infra/terraform`에서 다음 명령을 사용합니다. DB 설정·암호 입력이나 DB 생성은 실행하지 않습니다.

```powershell
.\deploy-with-db.ps1 -Profile my-team-profile -MonitoringOnly -PlanOnly # 미리보기
.\deploy-with-db.ps1 -Profile my-team-profile -MonitoringOnly -Apply    # 적용 + 신뢰 관계 검증
```

검증 후 전달 정보는 `.local/lifecycle/monitoring-handoff.json`에 기록됩니다. 현재 OIDC와 검증 시각을 함께 저장합니다. 이 확인은 IAM 연결 검증이며 실제 파드 입출력, Grafana CloudWatch 조회와 Loki·Tempo 로그/트레이스 검증을 대체하지 않습니다. 공통 실행기의 빈 환경 사전 계획 제한은 [복원 사용법](../../docs/db-lifecycle.md)을 따릅니다. Prometheus·Kafka Exporter 적용은 [부하 테스트 인프라 안내](../../docs/load-test-infrastructure.md)를 확인합니다.

`destroy-all.ps1`에는 포함하지 않습니다. EKS와 네트워크 삭제가 이 스택의 버킷·로그를 삭제하지는 않습니다.

`force_destroy=false`이므로 데이터가 남은 버킷은 Terraform destroy가 강제로 비우지 않습니다. 삭제가 필요하면 보관 데이터와 버킷 삭제 범위를 따로 검토합니다. 일반 인프라 삭제 후에도 이 버킷에 남은 데이터는 비용이 발생할 수 있으며, 설정한 수명 주기에 따라 만료됩니다.

## 검증

```powershell
terraform init -backend=false '-lockfile=readonly'
terraform validate
terraform test
```

모의 테스트는 공개 차단·14일 만료·역할별 권한 격리, Grafana handoff와 OIDC audience/계정/Endpoint 누락 시 차단을 검증합니다. 복원 검증 테스트는 `infra/terraform/tests/monitoring-connection.ps1`에서 AWS 호출을 모의 처리합니다. 실제 파드의 S3 읽기·쓰기와 CloudWatch 조회는 배포 후 별도로 확인합니다.
