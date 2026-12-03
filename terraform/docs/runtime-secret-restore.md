# run-all.sh 애플리케이션 Secret 자동 복구

인프라 복구 후 배스천에서 기존처럼 `infra/scripts/init/run-all.sh`를 실행한다.
`GITHUB_TOKEN`은 저장소를 내려받는 기존 용도로만 필요하며, 이번 보관 대상에 포함하지 않는다.
DB가 먼저 복구되어 있어야 한다. 기존 DB Secret 검증을 통과하면 다음 값을 앱 설치 전에 복구한다.

요청 제한용 `shop/ratelimit-redis`는 아래 SSM 보관 대상과 별도로 현재 AWS Redis 주소에서 생성한다.
실행 순서·보안 그룹·참조 방법은 [Redis Secret 복구](redis-secret-restore.md)를 참고한다.

| 대상 | 복구 방식 |
| --- | --- |
| `ai/kma-secret` → `API_KEY` | 보관된 기상청 API 키 |
| `monitoring/alertmanager-slack-webhook` → `url` | 보관된 Slack Webhook |
| `shop/frontend-secrets` → `SESSION_SECRET` | 보관된 세션 서명 키, 매 실행마다 재생성하지 않음 |
| `shop/ondo-auth-signing-key` → `signing.pem` | 이전 시 보관한 회원 인증 서명 키, 값이 다른 기존 키는 덮어쓰지 않음 |
| `kube-system/cloudflare-api-token` → `api-token` | 승인받아 보관한 DNS 연결 토큰, ExternalDNS가 Secret으로 참조 |
| `backend/backend-user` → `password`, `sasl.jaas.config` | 04 단계에서 현재 Kafka/User Operator가 생성한 값 복사 |

보관 위치는 서울 팀 계정 `123456789012`의 SSM Parameter Store
`/worker-ants/dev/runtime-secrets`이다. Standard `SecureString`으로 암호화하고,
Terraform 리소스로 관리하지 않아 인프라 삭제 시에도 남는다. 값은 Git, 로그,
명령 인수, 평문 파일에 기록하지 않는다. 배스천 Terraform에는 이 파라미터의
`ssm:GetParameter` 권한만 추가한다. 기본 `alias/aws/ssm`을 사용하며,
별도 고객 관리 KMS 키로 바꾸면 해당 키의 복호화 권한도 별도로 설계해야 한다.

## 실행 및 확인

```bash
cd ~/3rd_project/infra/scripts/init
./run-all.sh

# 전체 설치 없이 Secret만 점검 / 복구
python3 restore_runtime_secrets.py --check-only
python3 restore_runtime_secrets.py

# Kafka와 KafkaUser가 Ready인 뒤 현재 비밀번호 연결
python3 restore_runtime_secrets.py --kafka --check-only
python3 restore_runtime_secrets.py --kafka
```

기존 정상 값은 유지하고 누락된 값만 채운다. 기존 값과 보관 값이 다르면 덮어쓰지 않고
중단한다. 공개 예시 세션 키 `REPLACE_ME_WITH_RANDOM_32BYTE_STRING`만 예외적으로
보관된 실제 키로 교체한다. 이 경우 프런트엔드 재배포 후 다시 로그인해야 할 수 있다.
Kubernetes Secret의 환경변수 변경은 실행 중인 컨테이너에 즉시 반영되지 않는다.
수동 복구로 기존 값을 바꿨다면 해당 Deployment의 정상 재배포도 확인한다.

Kafka 비밀번호는 SSM에 보관하지 않는다. 클러스터/User의 최신 세대 Ready와 Secret
소유자를 확인하고 현재 값을 backend에 동기화한다. 이전 클러스터의 비밀번호가
남아 있으면 현재 값으로 교체한다. 정상 Kafka 접속을 위해 필요한 의도된 동작이다.

## 최초 보관 / 기존 환경 전환

운영자가 현재 KMA·Slack Secret을 등록한 뒤 **최초 한 번만**, 해당 파라미터
생성 권한이 있는 AWS 자격증명으로 배스천에서 실행한다.

```bash
python3 restore_runtime_secrets.py --enroll
python3 restore_runtime_secrets.py
```

`--enroll`은 기존 파라미터를 덮어쓰지 않는다. 처음 보관할 때 세션 키가 없거나
공개 예시값이면 32바이트 난수 키를 생성해 암호화 보관한다. API 키를 새로 발급하거나
Slack 알림을 보내지는 않는다. 보관된 키의 변경은 별도 운영 작업이다.

회원 인증 키와 Cloudflare 토큰은 이번 계정 이전에서 기존 값을 별도로 검증해 SSM 보관본에
추가했다. 일반 `--enroll`은 기존 세 가지 항목만 최초 보관하므로 이 두 값을 새로
추가하는 기능으로 사용하지 않는다. 보관본에 해당 키가 있어야 자동 복원되며,
없을 때 임의로 새 키를 생성하면 기존 로그인 토큰 검증에 영향을 준다.

프런트엔드 기본 Kustomize의 예시 Secret 생성은 제거했다. 기존 ArgoCD 관리 환경에서는
이 변경이 동기화되기 **전에** 다음 보호를 적용해 Secret이 prune으로 삭제되지 않게 한다.
자동 복구 도구도 생성/복구한 Secret에 같은 보호를 적용한다.

```bash
kubectl annotate secret frontend-secrets -n shop \
  argocd.argoproj.io/sync-options=Prune=false --overwrite
```

Git 변경 동기화 후 기존 Secret에 남은 ArgoCD 추적 표시를 제거하면 prune 대기 표시도 해제된다.

```bash
kubectl annotate secret frontend-secrets -n shop argocd.argoproj.io/tracking-id-
```

`auth-live` 오버레이의 별도 `frontend-auth-secrets`는 이번 기본 배포 대상이 아니다.
RDS 관리자/앱 Secret 복구는 기존 [DB Secret 문서](db-secret-restore.md)를 따른다.
SSM 보관본을 삭제하면 자동 복구할 수 없으므로 비용 정리 시에도 이 파라미터는 유지한다.

검증 범위: 오프라인 실패·충돌·재실행 테스트, 현재 배스천에서 보관본 복호화 및
Secret 일치 확인. 실제 인프라를 삭제한 뒤 다시 만드는 전체 훈련은 별도이다.

별도 `auth-live` 오버레이는 `frontend/overlays/auth-live`로 이동해 기본 `frontend/k8s`와 폴더를 분리했다. [인증 설정 준비 절차](../../../frontend/)에 따라 실제 주소를 준비하면 순환 참조 없이 렌더링할 수 있다. 기본 ArgoCD 배포 경로는 `frontend/k8s`로 유지한다.
