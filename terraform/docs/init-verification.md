# 인프라 복구 후 최종 검증

`run-all.sh`의 마지막 `06-verify-apps.sh`에서 필수 ArgoCD Application 10개를 확인합니다. 각 앱의 상태가 **Healthy이면서 Synced**여야 검증을 통과합니다.

## 이번 변경

- 실제 리소스 이름인 `ant-kubecost`, `lgtm-monitoring-stack`을 확인합니다. YAML 파일 이름과 Application 이름은 다릅니다.
- 회원 앱 `ant-auth-app`과 추가 모니터링 리소스 `lgtm-custom-manifests`도 검증에 포함합니다.
- 같은 네임스페이스에 다른 Running/Completed Pod가 있다는 이유로 통과시키지 않습니다.
- 앱 누락·API 조회 실패·OutOfSync·Degraded가 계속되면 종료 코드 1을 반환합니다. `run-all.sh`도 중단되어 최종 완료 문구가 출력되지 않습니다.
- 일시적으로 준비 중인 앱은 기본 5분 안에 회복하면 통과합니다. 5분은 앱당 시간이 아닌 전체 검증 단계의 대기 시간입니다.
- AWS 인증 도구나 조회 명령이 멈추는 경우에도 프로세스 제한 시간을 적용합니다. 강제 종료 정리에 최대 1초가 추가될 수 있습니다. 배스천의 GNU coreutils `timeout` 명령을 사용하며, 없으면 검증을 시작하지 않습니다.

이 검증은 `kubectl get application`만 실행합니다. 앱을 재시작하거나 동기화·배포·삭제하지 않습니다. Airflow는 기존과 같이 별도 담당자의 검증 대상입니다. 이 검증의 성공은 실제 회원가입·주문·부하테스트나 전체 DR 복원 성공을 의미하지 않습니다.

## 실패 후 확인

출력에 표시된 앱의 ArgoCD Sync/Health와 해당 Pod 상태를 담당자와 확인합니다. 원인을 해결한 뒤 배스천에서 최종 검증만 다시 실행할 수 있습니다.

```bash
cd ~/3rd_project
bash infra/scripts/init/06-verify-apps.sh
```

긴 노드 준비 시간이 필요한 경우 대기 시간만 조정할 수 있습니다. 정상 판정 조건은 바뀌지 않습니다.

```bash
INIT_VERIFY_TIMEOUT_SECONDS=600 bash infra/scripts/init/06-verify-apps.sh
```

`INIT_VERIFY_TIMEOUT_SECONDS`는 1~3600초(기본 300초), `INIT_VERIFY_POLL_SECONDS`는 1~60초(기본 5초)입니다. 최종 검증 실패만으로 `run-all.sh` 전체를 다시 실행할 필요는 없습니다. 전체 스크립트에는 설치·동기화·일부 재시작 단계가 포함됩니다.

## 온도샵 공개 주소와 Alloy 복구

서울 배스천의 `run-all.sh` Step 5.5에서 새 ALB의 인증서와 HTTPS 상품 응답을 확인합니다. AWS Load Balancer Controller는 Ingress의 TLS 호스트를 기준으로 서울 ACM에 보존된 `ondoshop.site` 인증서를 찾습니다. 도메인 전용 Cloudflare 토큰으로 루트 CNAME을 확인하고, 누락됐거나 이전 서울 공유 ALB를 가리키면 갱신합니다. 도쿄 또는 다른 서비스로 연결된 경우에는 기존 레코드를 보존하고 오류를 표시합니다. 마지막에 Cloudflare를 거친 공개 상품 응답을 확인합니다.

DNS 변경 없이 복구 상태만 조회할 수 있습니다.

```bash
cd ~/3rd_project
python3 infra/scripts/init/restore_ondo_domain.py --check-only
```

Alloy는 Argo CD가 Helm values의 CPU 요청 `35m`와 상한 `500m`을 복원합니다. `kubectl -n monitoring rollout status daemonset/lgtm-alloy-app`으로 배치 상태를 확인할 수 있습니다.

## 기존 복구·삭제 범위

- `deploy-all.ps1`: 네트워크 → EKS → 모니터링 IAM → 배스천 → 기존 DB Secret 연결 순서입니다. 삭제된 RDS를 새로 만들거나 DB 데이터를 복원하는 작업은 별도입니다.
- `run-all.sh`: 기반 도구와 DB·런타임·Redis Secret 복구가 먼저 실행되며, 실패 시 앱 설치를 계속하지 않습니다. Step 3에서 CNI 수집 설정과 Grafana의 CNI·k6 대시보드를 등록합니다. 실제 k6 부하 실행은 별도입니다.
- `destroy-all.ps1`: 기본 인프라와 검토된 런타임 리소스를 정리하는 진입점입니다. RDS·S3·ECR 및 보존된 배스천 고정 IP는 별도 보존/삭제 절차를 따릅니다. 실행 전 DB 처리와 동시 작업 여부를 확인해야 합니다.

Step 6의 상태 검증은 조회만 수행합니다.
