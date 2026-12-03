# 팀 공통 인프라 삭제

`destroy-all.ps1`은 팀 계정 `123456789012`, 서울 `ap-northeast-2`, `worker-ants-dev`만 대상으로 합니다. **DB는 담당자가 별도로 정리**합니다. 실행 중인 RDS나 DB 보안 그룹·ENI가 VPC에 연결되어 있으면 실제 실행은 자동 정리 전에 중단합니다. `-PlanOnly`에서는 이를 `PREVIEW BLOCKERS`로 표시하고 런타임·Terraform 계획을 계속 조회할 수 있습니다. 조건부 미리보기 완료는 삭제 가능 판정이 아닙니다. `08-postgresql-rds` state는 읽거나 적용하거나 제거하지 않습니다.

## 명령어

```powershell
cd <프로젝트 경로>\infra\terraform
.\destroy-all.ps1 -PlanOnly                 # 목록·계획 확인, 실제 정리·삭제 없음
.\destroy-all.ps1                           # 확인 후 DELETE 입력하면 실제 실행
.\destroy-all.ps1 -Profile default          # 수근님 PC의 팀 프로필이 default인 경우
```

`-PlanOnly` 없이 실행하면 사전점검 전용으로 끝나지 않습니다. 실제 정리 대상과 Terraform 삭제 계획을 보여주고, 대문자 `DELETE`를 한 번 입력받은 뒤 실행합니다. `-Apply`를 따로 붙일 필요는 없으며 붙여도 확인은 생략하지 않습니다. `-Apply:$false`는 미리보기입니다.

## 모든 팀원의 Windows PC에서 공통 사용

특정 사용자명·PC 경로로 제한하지 않습니다. 프로필 선택 순서는 `-Profile` → 현재 `AWS_PROFILE` → 등록된 `default` → 유일하게 등록된 프로필입니다. 여러 프로필 중 선택이 모호하면 중단합니다. 존재하지 않는 프로필이나 다른 계정에 자동으로 전환하지 않습니다. `eks-seoul`라는 이름을 새로 만들 필요는 없습니다. 최신 저장소 전체를 받고 각자의 팀 계정 CLI 인증을 사용합니다. AWS 콘솔 로그인과 CLI 인증은 별개이며, 프로필 선택 기능이 IAM 권한을 부여하지는 않습니다.

필요 도구는 Windows PowerShell 5.1/7, AWS CLI, Terraform입니다. Kubernetes 정리 프로그램은 기존 SSM 온라인 배스천의 python3·kubectl을 사용합니다. ExternalDNS가 02 state에 있으면 배스천의 Helm도 필요합니다(현재 배스천 도구 설치 구성에 포함). 팀원 PC에 Python·DB 점검 도구·개인 SSH 키를 요구하지 않습니다. 배스천이 없고 정리 대상이 남았으면 억지로 진행하지 않습니다. 런타임 정리가 끝난 후 기본 스택 삭제가 일부 실패한 경우에는 새 계획으로 재시도할 수 있습니다.

## 실행 순서

1. 계정·공유 backend·기본 세 state와 현재 VPC 소유권을 확인합니다. 실제 DB 연결은 선행 정리 조건입니다. 미리보기에서는 표시하고, 실제 실행에서는 차단합니다.
2. 읽기 전용으로 자동 정리 목록을 만들고, 기본 세 스택의 Terraform 삭제 계획을 모두 검사합니다. DB/S3/ECR이 섞인 삭제 계획은 차단합니다.
3. `-PlanOnly`이면 여기서 종료합니다. 실제 실행은 `DELETE` 입력 후 state 버전과 정리 대상의 UID·설정·AWS 연결을 재확인합니다.
4. 등록된 프로젝트 Argo Application의 자동 동기화를 해제하고 정상 cascade 삭제합니다. Kafka와 Ingress/LoadBalancer Service를 정리하되 ALB·CSI·Karpenter 컨트롤러는 유지합니다.
5. Kafka의 `dual-role` KafkaNodePool까지 정상 cascade 삭제한 후 Pod의 PVC 사용 종료를 기다립니다. 선택한 PVC·PV와 ExternalDNS를 정리하고, Karpenter NodePool → NodeClaim → `default` EC2NodeClass 순으로 정상 삭제합니다. 마지막 단계에서 컨트롤러가 생성한 IAM instance profile도 정리하도록 기다립니다. AWS의 ALB·노드 종료를 기다립니다.
6. CSI가 이미 삭제한 디스크는 건너뜁니다. Retain 등으로 남은 디스크는 분리 완료·소유 태그·생성 시각·크기·PV/PVC 대응을 재검사한 후 삭제합니다. 노드 루트 디스크는 직접 분리하거나 지우지 않고 인스턴스 종료에 맡깁니다.
7. 선택 클러스터의 컨트롤러 소유 보안 그룹과, 이를 참조하는 기본 스택 보안 그룹의 해당 규칙만 정리합니다. 서비스 ENI가 사라질 때까지 기다립니다.
8. 검토한 CNI 인터페이스는 AWS의 정상 해제를 먼저 기다립니다. 계속 남으면 노드가 종료됐고 인터페이스가 미사용이며 계정·VPC·태그·주소가 그대로인 경우에만 정리합니다. ALB/RDS/NAT/EKS 관리형 ENI나 연결 중인 인터페이스는 직접 삭제하지 않습니다. VPC CNI 태그가 붙은 기본 인터페이스(DeviceIndex 0)는 계정·VPC·연결 노드 소유권을 검증해 직접 정리 대상에서 제외하고 EC2 종료에 맡깁니다.
9. ExternalDNS가 있던 경우, 배스천에서 삭제·부재 확인 후 **해당 Helm 항목만** `removed { lifecycle { destroy = false } }` 저장 계획으로 02 state에서 정리합니다. 다른 자원·출력값·민감도·타입은 보존하고 계획 전후 state 버전을 검사합니다. 이어 02의 일반 refresh 삭제 계획을 새로 만들고 검사합니다.
10. 실제 AWS/Kubernetes 연결과 state를 다시 검사한 뒤 **배스천(07) → EKS(02) → 네트워크(01)** 저장 계획을 적용하고 잔존 자원을 확인합니다.

Private EKS에 로컬 PC가 직접 접근할 필요가 없도록, ExternalDNS가 있는 최초 02 계획은 `-refresh=false`로 **미리보기만** 만듭니다. 이 계획은 적용하지 않습니다. ExternalDNS 정리와 state 갱신 후 다시 만든 일반 계획만 적용하므로 배스천을 먼저 지워 Helm 삭제가 실패하는 순서 문제를 피합니다. 미리보기·취소 시 Helm uninstall이나 state 제거는 실행하지 않습니다. Helm 조회 실패를 ‘이미 없음’으로 간주하지 않으며, values·DNS API 토큰을 SSM 요청/로그에 전달하지 않습니다.

## 자동 정리 범위

- 프로젝트 앱: `ant-backend-app`, `ant-frontend-app`, `ant-ai-worker-app`, `ant-auth-app`, `lgtm-alloy-app`, `lgtm-monitoring-stack`, `lgtm-custom-manifests`, `ant-kubecost`, `lgtm-loki-app`, `lgtm-tempo-app`, `lgtm-promtail-app`.
- 회원 인증 앱은 팀 저장소의 `charts/auth` → `shop`, Alloy는 공식 Grafana Helm `alloy`와 팀 values 저장소 → `monitoring`의 정확한 출처만 허용합니다. 다른 앱·출처·배포 위치는 차단합니다.
- 앱 대상 namespace는 `backend`, `shop`, `ai`, `kafka`, `monitoring`, `kubecost`, `istio-system`입니다.
- Kafka: `kafka/my-kafka-cluster`와 클러스터 라벨이 일치하는 `kafka/dual-role` KafkaNodePool. Karpenter NodePool/NodeClaim은 `default` EC2NodeClass 참조와 provider ID·선택 VPC·클러스터 태그를 대조합니다. EC2NodeClass는 기존 `worker-ants-dev-karpenter-node` 역할을 사용하는 구성만 허용합니다.
- ExternalDNS: state의 루트 `helm_release.external_dns` 1개, `kube-system/external-dns`, 공식 chart 저장소와 잠긴 chart 버전만 허용합니다. Helm revision이 바뀌거나 설치·업데이트 중이면 중단합니다. 기존 `disable_webhooks` 설정에 따라 삭제 hook 동작을 유지합니다.
- 데이터: Kafka `data-my-kafka-cluster-dual-role-0~2`, Loki `monitoring/storage-loki-0`, Kubecost의 `ant-kubecost-prometheus-server`·`ant-kubecost-cost-analyzer` PVC와 소유권이 입증된 해당 EBS.
- Prometheus 개발 지표: `monitoring/prometheus-lgtm-metrics-kube-promethe-prometheus-db-prometheus-lgtm-metrics-kube-promethe-prometheus-0` 1개도 같은 PVC/PV·클러스터·CSI 소유권 검증 후 정리합니다. 다른 이름이나 replica는 자동 허용하지 않습니다. [변경 및 적용 안내](load-test-infrastructure.md)를 참고합니다.
- ALB/NLB는 Kubernetes 소유 객체와 클러스터·stack 태그가 대응해야 합니다. 임의의 VPC 로드밸런서나 보안 그룹을 이름만 보고 삭제하지 않습니다.

**위 PVC·EBS의 현재 데이터는 삭제됩니다. 자동 백업을 새로 만들지는 않습니다.** 기존 S3 백업과 ECR 이미지는 보존하지만 현재 디스크 내용이 모두 백업됐다는 뜻은 아닙니다. 이 범위 밖 PVC·스토리지·외부 인스턴스 또는 ApplicationSet 등 재생성 소유자가 있으면 먼저 담당자가 확인해야 합니다.

## 보존 범위와 오류 처리

DB 본체·부속 자원·DB 로그·08 state, S3 백업·Loki/Tempo 데이터, ECR 이미지와 저장소는 변경하지 않습니다. S3 버킷과 Terraform state 저장소도 삭제하지 않으며, 기본 세 스택의 state 내용은 Terraform 적용에 따라 정상 갱신합니다. 배스천 고정 EIP `x.x.x.x` 할당은 기존 정책대로 유지하며 NAT용 EIP는 네트워크 스택에서 삭제합니다. 별도 보존 자원 비용은 남을 수 있습니다.

강제 detach, finalizer 제거, 임의 EC2 terminate, DB 삭제, S3/ECR purge, IAM 권한 확대는 실행하지 않습니다. Kubernetes resourceVersion 충돌만 동일 UID·설정을 재조회하며 최대 5회 재시도합니다. Application의 일시적인 refresh 표시는 허용하지만 실제 설정·UID 변경은 중단합니다. 컨트롤러·권한·PDB·소유권·새로 생긴 연결 때문에 정상 정리가 실패하면 기본 Terraform 삭제를 시작하지 않습니다. 일부 런타임 자원은 이미 정리됐을 수 있으므로 자동 복구됐다고 판단하면 안 됩니다. SSM 시간 초과에는 명령 ID를 표시하며 해당 명령이 끝나기 전 다른 삭제를 시작하지 않습니다. 팀의 복원·배포·삭제를 동시에 실행하지 않습니다.

로컬 실행 프로필에는 기존 조회/state/Terraform 권한 외에 선택한 데이터 디스크의 `ec2:DeleteVolume`, 검증된 미사용 CNI의 `ec2:DeleteNetworkInterface`, 컨트롤러 SG의 `ec2:DeleteSecurityGroup`, 해당 참조 규칙의 `ec2:RevokeSecurityGroupIngress/Egress`, `ec2:DescribeSecurityGroupRules`, `elasticloadbalancing:DescribeTags`, SSM SendCommand/ListCommandInvocations/GetCommandInvocation이 필요합니다. 배스천은 대상 EKS 조회와 정리 범위의 Kubernetes get/patch/delete 및 Helm release 조회·삭제 권한이 필요합니다. AWS 삭제는 로컬 선택 프로필로 수행하며 관리자 자격증명을 배스천에 전달하지 않습니다. 스크립트가 IAM/RBAC 권한을 추가하지 않습니다.

### 2026-10-27 실제 실행에서 확인한 재시도 조건

- Karpenter가 점검 도중 노드를 교체하면 기존 계획에 없는 인스턴스가 감지되어 중단합니다. 새 NodeClaim·인스턴스의 클러스터/VPC 소유권과 교체 종료를 확인하고 새 계획을 만듭니다. 당시에는 운영자가 기존 `default` NodePool의 자동 교체 예산을 임시로 `nodes: "0"`으로 조정한 뒤 재점검했습니다. 스크립트가 이 설정을 자동 변경하지 않습니다. 삭제를 중단하고 서비스를 유지한다면 저장해 둔 기존 예산으로 복구해야 합니다.
- Argo CD가 자동 동기화 제거 후 빈 `syncPolicy`를 정리하면 현재의 엄격한 설정 비교가 중단될 수 있습니다. 실제 UID·출처·설정 변경 여부를 확인하고, 기존 SSM 작업이 종료된 뒤 남은 자원만 새 계획으로 재검토합니다. 비교 검사를 끄거나 finalizer를 제거하지 않습니다.
- 모든 스택의 삭제 검증이 통과한 뒤 Windows 임시 폴더의 공급자 실행 파일 잠금으로 종료 코드가 실패할 수 있습니다. 이 경우 로그의 `Base deletion verified`만으로 판단하지 말고 AWS 자원과 state를 확인합니다. Terraform 프로세스가 종료된 뒤 이번 실행에 해당하는 정확한 임시 폴더만 경계를 확인해 정리합니다. 이 로컬 파일 오류 때문에 인프라를 재생성하지 않습니다.

## 담당자에게 전달할 변경

2026-10-27 수정: RDS 삭제와 PVC/EBS 정리를 분리했고, 노드 기본 ENI 오인 차단을 수정했습니다. Auth·Alloy 앱을 정확한 출처 검증을 거쳐 자동 정리 목록에 포함합니다. DB가 살아 있어도 조건부 미리보기를 볼 수 있지만 실제 인프라 삭제의 DB 의존성 검사는 유지합니다. 백업 생성은 여전히 별도이며 S3/ECR/고정 IP 보존 정책은 같습니다.

같은 날 실제 삭제에서 확인한 ExternalDNS 상태 정리 오류도 수정했습니다. 전체 EKS 구성과 최소 상태 정리 구성의 공급자 요구 조건이 달라 `init -lockfile=readonly`가 실패했습니다. 이제 모든 공급자를 원본 잠금 파일의 버전으로 고정하고, 접근 제한된 임시 폴더의 잠금 파일만 초기화 과정에서 갱신합니다. 버전·출처가 바뀌면 상태 변경 전에 중단하며 원본 잠금 파일은 수정하지 않습니다. ExternalDNS 부재 확인, 해당 리소스 1개만 `forget`, 나머지 state·출력 보존 검사는 유지합니다.

노션의 원클릭·Kafka·ALB 기록을 작성한 **수근님**, Karpenter 담당 **인태님**, 모니터링 기록을 작성한 **진성님**에게 자동 정리 순서와 데이터 폐기 범위를 설명합니다. 다른 담당자의 애플리케이션 코드를 수정하거나 GitOps 원본 파일을 지우지는 않습니다.

## 모의 검증

```powershell
.\tests\destroy-entrypoint.ps1
python -m unittest discover -s tests -p test_base_runtime_cleanup.py -v
```

검증은 AWS/Terraform/kubectl 경계만 가짜 도구로 대체합니다. 실제 정리·삭제는 실행하지 않습니다. 테스트 통과가 팀원 PC의 실제 IAM 권한이나 AWS 삭제 성공을 대신 보장하지는 않습니다.

컨트롤러 삭제 방식은 [Karpenter 종료 절차](https://karpenter.sh/docs/concepts/disruption/), [Kubernetes reclaim policy](https://kubernetes.io/docs/concepts/storage/storage-classes/), [AWS Load Balancer Controller 태그](https://kubernetes-sigs.github.io/aws-load-balancer-controller/latest/guide/ingress/annotations/)를 따릅니다.
