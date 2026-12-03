# 부하 테스트 인프라 변경 공유 (2026-10-27)

대상은 계정 `123456789012`, 서울 `ap-northeast-2`, EKS `worker-ants-dev`입니다. 로컬 검증을 마친 뒤 팀 공유를 위해 GitHub에 반영하는 변경입니다. AWS CLI/Terraform으로 직접 적용하지 않았으며, `main` 반영 후 기존 ArgoCD 자동 동기화가 모니터링 설정을 적용할 수 있습니다. 실제 배포 성공 여부는 아래 절차로 별도 확인합니다.

## 팀원에게 공유할 내용

> 부하 테스트 준비를 위해 인프라 복원 시 Grafana의 CloudWatch 권한도 현재 EKS에 연결됐는지 검증하도록 보완했습니다. Prometheus에는 암호화 gp3 10Gi 저장소와 내부 k6 지표 수신 기능을 추가했고, Kafka Exporter로 소비 지연을 수집하도록 설정했습니다. 기존 브로커·토픽·인증, DB 접속·스키마, Istio 경로는 변경하지 않았습니다. 적용 시 Prometheus 재시작과 새 디스크 비용이 발생할 수 있어 모니터링·Kafka 담당자와 적용 시간을 맞춰야 합니다.

| 변경 | 관리 위치 | 영향 |
|---|---|---|
| Grafana OIDC 검증·handoff | Terraform 09 / Monitoring-Storage.ps1 | 기존 CloudWatchReadOnlyAccess 유지. 잘못된 역할 연결이면 후속 복원을 중단 |
| Prometheus 저장·수신 | 기존 Helm values / ArgoCD | EBS gp3 10Gi 1개, 5일 또는 8GB 한도 중 먼저 도달한 조건으로 오래된 블록 정리 |
| Consumer lag | 기존 Strimzi Kafka YAML | Exporter Pod 1개 추가. 요청 CPU 100m/메모리 64Mi, 제한 500m/128Mi |
| 개발 지표 폐기 | 기존 destroy-all 사전 정리 | 정확한 Prometheus PVC 1개와 소유권이 확인된 EBS만 추가 |

평소 사용하는 `deploy-all.ps1`도 09 스택 적용 직후 세 역할을 검증하고, 실패하면 배스천·DB Secret 단계로 진행하지 않습니다. 파일 형태의 `monitoring-handoff.json`이 필요하면 아래 `-MonitoringOnly -Apply` 절차를 사용합니다.

8GB는 파일시스템 전체의 강제 용량 제한이 아닙니다. WAL·head 등에 여유 공간이 필요하므로 부하 테스트 중 메모리/디스크 사용량을 확인합니다. PVC가 유지되는 일반 Pod 재시작에서는 지표를 유지하지만 전체 삭제에서는 지표도 폐기합니다. **현재 emptyDir 지표는 새 PVC로 자동 이전되지 않습니다.** 필요한 기존 결과를 먼저 내보내고 적용합니다. Prometheus 1개와 단일 AZ EBS이므로 모니터링의 다중 AZ 장애 복구를 보장하는 구성은 아닙니다.

## 적용 순서 — 코드 공유·팀 일정 조율 후 실행

1. 현재 환경을 다른 팀원이 수정·복원·삭제 중인지 확인합니다. 기존 실행 환경에 모니터링 변경만 적용하려고 `run-all.sh` 전체를 다시 실행하지 않습니다.
2. 인프라 담당자가 `infra/terraform`에서 다음 **미리보기**를 실행합니다. `my-team-profile`은 본인의 AWS CLI 프로필입니다.

   ```powershell
   .\deploy-with-db.ps1 -Profile my-team-profile -MonitoringOnly -PlanOnly
   ```

   계정·리전 및 09 스택만 포함되는지 확인하고, 실제 반영 일정이 정해지면 같은 명령의 `-PlanOnly`를 `-Apply`로 바꿉니다. `.local/lifecycle/monitoring-handoff.json`의 Grafana ServiceAccount·역할과 검증 시각을 확인합니다. 이 단계는 Helm/앱을 배포하지 않습니다.
3. 검토한 코드가 팀 `main`에 반영되면 기존 ArgoCD의 자동 동기화가 모니터링 변경을 적용할 수 있습니다. merge/push 전에 시간을 맞춥니다. `lgtm-custom-manifests`가 `monitoring-gp3` StorageClass를, `lgtm-monitoring-stack`이 Prometheus PVC/receiver와 Grafana annotation을 적용합니다. EBS CSI add-on이 정상이어야 합니다.
4. Kafka 담당자는 최신 저장소 루트에서 `kubectl apply -f infra/kafka/kafka-cluster.yaml`로 Exporter를 추가합니다. 새 환경은 기존 `04-kafka.sh`가 이 파일과 기존 PodMonitor를 적용합니다. 별도 토픽·계정 생성이나 중복 PodMonitor 추가는 필요 없습니다.
5. 아래 준비 확인을 통과한 뒤 k6 테스트를 시작합니다. AWS 역할 연결 성공만으로 실제 CloudWatch 조회나 Kafka lag 수집까지 성공했다고 판단하지 않습니다.

```bash
# 배스천에서 대상 계정/클러스터부터 확인
kubectl config current-context
kubectl get storageclass monitoring-gp3
kubectl -n monitoring get prometheus,pvc,pods
kubectl -n kafka rollout status deployment/my-kafka-cluster-kafka-exporter --timeout=180s
kubectl -n monitoring get podmonitor kafka-cluster-metrics
```

확인 기준: 새 PVC `Bound`, Prometheus/Grafana Ready, Exporter Available, Prometheus Targets의 exporter scrape `UP`. Grafana에서는 CloudWatch 데이터 소스로 `AWS/RDS`의 CPUUtilization·DatabaseConnections를 실제 DB 식별자로 조회합니다. Consumer가 실제 메시지를 처리·커밋한 뒤 `sum by (consumergroup, topic) (kafka_consumergroup_lag)`를 확인합니다. 빈 결과는 지연 0이라는 뜻이 아닙니다.

## 로컬 k6 → 내부 Prometheus 연결

9090 포트를 인터넷에 개방하지 않습니다. 먼저 배스천 터미널에서 다음 명령을 유지합니다.

```bash
kubectl -n monitoring port-forward --address 127.0.0.1 svc/lgtm-metrics-kube-promethe-prometheus 9090:9090
```

로컬 PC의 별도 터미널에서 본인 SSH 키와 현재 배스천 IP를 넣고 터널을 유지합니다.

```powershell
ssh -i "<본인 키 경로>" -N -L 19090:127.0.0.1:9090 ubuntu@<현재 배스천 IP>
```

다른 로컬 PowerShell에서 **팀이 검증한 k6 시나리오**를 실행합니다. 아래 파일 경로는 실제 파일로 교체합니다.

```powershell
$env:K6_PROMETHEUS_RW_SERVER_URL='http://127.0.0.1:19090/api/v1/write'
$env:K6_PROMETHEUS_RW_TREND_STATS='p(95),p(99),avg,max'
k6 run -o experimental-prometheus-rw --tag testid=loadtest-20261027-01 "<k6 시나리오.js>"
```

Grafana/Prometheus에 해당 testid의 k6 지표가 도착하는지 소량 테스트로 먼저 확인합니다. 주문 201은 결제 완료와 다르므로 성공률·결제 완료 시간·consumer lag를 함께 봅니다. 주문/Kafka 전송 실패 처리와 결제 멱등성 수정은 백엔드 담당자 범위입니다. ALB·Istio의 실제 TLS 종료 위치와 서비스 URL은 라우팅 담당자와 확인합니다.

## 삭제 및 원상복구 시 주의

정확한 삭제 허용 PVC는 `monitoring/prometheus-lgtm-metrics-kube-promethe-prometheus-db-prometheus-lgtm-metrics-kube-promethe-prometheus-0`입니다. 이름만 일치한다고 EBS를 지우지 않고 PVC/PV UID, 클러스터·CSI 태그, 연결 상태를 기존 규칙으로 검증합니다. 이름/replica가 바뀌거나 태그가 누락되면 자동 삭제는 중단합니다. 미리보기에서 실제 EBS 소유권까지 확인해야 합니다.

전체 인프라 삭제는 [기존 삭제 순서](db-lifecycle.md#삭제-순서)를 따릅니다. Prometheus 지표는 백업 없이 폐기되고, RDS·S3 보존 규칙은 기존대로입니다. EKS만 직접 지우거나 Terraform으로만 내리면 Kubernetes가 만든 EBS가 남을 수 있습니다. 새 환경에서는 빈 PVC를 생성합니다.

## 근거

- [k6 Prometheus remote write](https://grafana.com/docs/k6/latest/results-output/real-time/prometheus-remote-write/)
- [Strimzi 0.45.0 Kafka Exporter](https://strimzi.io/docs/operators/0.45.0/deploying.html#assembly-metrics-config-files-str)
- [고정 Helm 차트 91.4.1](https://github.com/prometheus-community/helm-charts/tree/kube-prometheus-stack-91.4.1/charts/kube-prometheus-stack)

실제 운영 검증은 적용 후 별도로 수행합니다. 로컬 mock/렌더링 테스트는 AWS·EKS 연결 성공을 대신하지 않습니다.
