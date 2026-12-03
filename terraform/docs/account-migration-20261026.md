# AWS 계정 이전 작업 안내 — 2026-10-26

서비스와 DB를 새 계정으로 이전하고 공개 도메인의 회원가입·로그인·상품 조회·로그아웃을 검증했다. 기존 계정은 되돌림 검토를 위해 남겨 두며, 기존 앱과 배포·DNS 자동화는 중지 상태로 유지한다. 예외로 legacy `frontend-temp-auth`는 임시 저장소 보존을 위해 유지한다. **기존 계정 자원은 삭제하지 않았으므로 요금이 계속 발생한다.**

| 항목 | 이전 계정 | 새 계정 |
| --- | --- | --- |
| AWS 계정 | `425389088724` | `123456789012` |
| 리전·EKS | 서울 / `worker-ants-dev` | 동일 |
| 배스천 | 기존 인스턴스는 보존, 관리 시 SSM 사용 | 기존 IP `x.x.x.x` 이전; 할당 ID `eipalloc-0babdf065b59e7043` |
| Terraform state | 이전 계정 S3 | `worker-ants-dev-123456789012-tfstate` |
| DB 백업 | 이전 계정 S3 | `worker-ants-dev-123456789012-db-backups` |

## 팀원이 알아야 할 변경

- IAM 로그인은 새 계정 전용 URL을 사용한다. 프로젝트 ID 7개는 동일하며 개별 임시 비밀번호로 처음 접속할 때 변경한다. 기존 `woojin`, `sugeun`, `intae` 비밀번호는 변경하지 않는다. 비밀번호 파일은 Git에 포함하지 않는다.
- 본인 PC의 AWS CLI 프로필은 새 계정으로 인증해야 한다. `-Profile`로 이름을 지정할 수 있다. `aws sts get-caller-identity`의 Account가 `123456789012`인지 확인한다. Python 도구의 기본 프로필은 `eks-seoul`이다.
- 네트워크·EKS·RDS·Redis·IAM·S3·ECR은 새 계정 자원을 사용한다. 이전 계정의 Terraform state를 새 자원의 state로 재사용하지 않는다.
- ECR 이미지는 실제 운영 중인 digest를 그대로 복사한다. GitHub Actions는 새 계정 전용 OIDC 역할로 임시 인증하며, 해당 저장소의 `main`에서 이미지 게시만 허용한다.
- 이 저장소의 OIDC 인증에는 조직 ID `318458415`와 저장소 ID `1375417074`가 포함된다. AWS 신뢰 정책도 해당 고유 ID와 `main`을 정확히 지정한다. 이름만 지정하는 이전 형식이면 AWS 인증 단계가 실패한다. [GitHub 공식 안내](https://docs.github.com/en/actions/reference/security/oidc#immutable-subject-claims)
- DB는 `app`과 `auth`를 모두 이전한다. 사용자 비밀번호와 인증 서명 키를 보존하고, 새 RDS 주소·리소스 ID에 맞춰 접속 Secret을 구성한다. DB는 비공개, TLS 적용, 자동 백업 7일을 유지한다.
- Argo CD와 `run-all.sh`의 기본 추적 브랜치는 최종 전환 후 `main`이다. 현재 checkout에 수정이 있으면 복구 전에 정리한다. `SKIP_CI_TRIGGER=true`로 이미 검증된 이미지의 재빌드를 생략할 수 있다.
- ExternalDNS는 새 계정만 실행한다. `ondoshop.site`와 `www.ondoshop.site`를 새 ALB로 연결하며, `%{record_type}.` TXT 접두어로 루트 도메인도 관리한다. 이전 계정 컨트롤러를 다시 켜지 않는다.
- Cloudflare 토큰은 승인 후 암호화 SSM에 보관하며 `run-all.sh`가 Kubernetes Secret을 복구한다. ExternalDNS Helm 설치는 이 후속 Secret 복구를 기다리며 인프라 배포가 막히지 않도록 readiness 대기를 하지 않는다. 실제 정상 상태는 앱 설치 뒤 따로 확인한다.
- 새 계정에서 Spot을 처음 사용할 때 필요한 `AWSServiceRoleForEC2Spot`은 보존용 bootstrap에서 생성한다. 프로젝트 삭제 시에는 유지한다.
- 배스천 고정 IP의 할당 ID는 계정 이전 후 달라진다. `07-management/terraform.tfvars.json`의 `management_eip_allocation_id`를 기준으로 유지하며, 일반 삭제는 이 IP를 반납하지 않는다.
- DB Secret 검증 Pod가 첫 번째 노드의 Pod 수 제한 때문에 실패하던 문제를 수정했다. 기존 Ready 노드 안에서 스케줄러가 여유 있는 노드를 고르며, 검증용 노드를 새로 만들지 않는다.

## 검증 결과와 접속 변경

- 새 RDS: `worker-ants-dev-postgresql.crcgq46uk0c3.ap-northeast-2.rds.amazonaws.com`, DB `app` / `auth`, 포트 `5432`.
- 서비스 DB 계정과 비밀번호, 프런트엔드 세션 키, JWT 서명 키를 유지했다. 비밀번호·GitHub·Cloudflare 토큰은 Git에 저장하지 않는다.
- 원래 `auth` DB는 테이블이 없는 상태였다. 기존 인증 서비스 마이그레이션 `c91d2a6f7e30`을 빈 `auth`에만 적용해 `users`·`refresh_sessions`를 만들고, 서비스 계정의 DML 권한을 검증했다. `app` DB에 회원 스키마를 합치지 않았다.
- 실제 HTTPS 회원가입 → 잘못된 비밀번호 거부 → 로그인 → 세션 → 상품 조회 → 갱신 → 로그아웃을 확인했다. RDS 저장을 확인한 뒤 검증용 회원만 삭제했다.
- `app`·`auth`는 새 계정 S3에 묶음 백업하고 다운로드·복원 검증을 완료했다. 이전 계정 백업은 별도로 보존한다.
- 기존 배스천 키로 `ubuntu@x.x.x.x`에 접속한다. 서버가 교체되어 SSH 호스트 키는 달라지므로 새 서버 지문 확인 후 기존 항목을 갱신한다.
- SSM으로 사전 확인하고 SSH로 재검증한 새 배스천 ED25519 지문은 `SHA256:vLPeYvw/sVO9K6pGqAFGkYuKKoomXTLRivmzF9EpaEM`이다. 이후 인스턴스를 다시 생성하면 지문도 다시 확인해야 한다.
- `deploy-all.ps1`은 기반 인프라와 기존 DB Secret을 담당한다. DB 데이터 복원과 앱 초기화는 별도 단계이며, 이 명령만으로 전체 복구가 끝나지는 않는다.
- 완전히 새 EKS에서 `run-all.sh`를 실행하기 전에는 Prometheus Operator CRD를 준비해야 한다. 현재 Karpenter 설치가 ServiceMonitor를 사용하므로, 이번 이전에서도 해당 CRD를 먼저 설치했다. 기존 RDS를 유지한 채 EKS만 재생성했다면 회원용 Secret도 `auth_database.py --apply`로 준비한다.

## 데이터 전환 순서

1. 사전 백업을 임시 PostgreSQL에 복원해 무결성을 검증한다. 새 RDS는 비워 둔다.
2. 기존 서비스 쓰기와 배포 자동화를 잠시 멈추고, 처리 중인 주문·결제 Kafka 메시지를 완료한다.
3. 최신 `app`·`auth` 백업을 한 번 더 생성하고 **새 빈 RDS에 한 번만 복원**한다. 기존 백업의 계정·해시 기록은 변경하지 않는다.
4. 데이터·접속 권한·앱 응답을 검증하고 도메인·고정 IP·GitOps를 새 계정으로 전환한다.
5. 새 계정에서 쓰기가 발생한 뒤 되돌릴 때는 데이터 차이를 먼저 조정해야 한다. DNS만 이전 계정으로 되돌리지 않는다.

Kafka의 과거 기록과 임시 로그는 기존 합의대로 빈 디스크에서 재생성할 수 있다. 미처리 주문·결제는 이 정책에 포함하지 않는다. 기존 계정의 실제 삭제와 요금 정리는 전환 검증 후 별도로 진행한다.
