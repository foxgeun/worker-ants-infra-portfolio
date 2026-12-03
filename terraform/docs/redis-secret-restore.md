# Redis 접속 및 Secret 자동 복구

대상은 서울 `123456789012` 계정의 `worker-ants-dev-redis`이다.
기존 백엔드 캐시를 요청 제한 서비스가 함께 사용한다. 새로운 Redis를 생성하지 않는다.

## Istio 담당자에게 전달할 값

| 항목 | 설정 |
| --- | --- |
| 현재 주소 (2026-11-06 확인) | `worker-ants-dev-redis.sydsdl.0001.apn2.cache.amazonaws.com` |
| 포트 | TCP `6379` |
| 현재 방식 | Redis 7.1, 단일 `cache.t4g.micro`, TLS·AUTH 미사용 |
| Kubernetes Secret | `shop/ratelimit-redis` |
| Secret 키 | `url` |
| `url` 형식 | `호스트:6379` — envoyproxy/ratelimit용, `redis://`와 `/0` 제외 |
| 데이터 | 개발용 임시 캐시. 삭제 후 이전 요청 제한 카운터는 복원하지 않음 |

일반 Redis URI를 요구하는 다른 클라이언트는 `redis://호스트:6379/0` 형식을 사용한다.
이 Secret은 요청 제한 서비스의 `REDIS_URL` 전용이다. 백엔드의 기존 연결 설정은 변경하지 않는다.

```yaml
# shop 네임스페이스에 배포하는 요청 제한 서비스의 containers[].env
- name: REDIS_SOCKET_TYPE
  value: tcp
- name: REDIS_URL
  valueFrom:
    secretKeyRef:
      name: ratelimit-redis
      key: url
```

Secret은 같은 네임스페이스에서만 참조할 수 있다. 담당자가 다른 네임스페이스를 선택하면
복구 대상도 협의해 수정해야 한다. Redis TLS·인증을 켜면 클라이언트 설정도 함께 변경해야 하므로
현재 복구 스크립트는 해당 모드 변경을 발견하면 중단한다.

## 보안 그룹

`stacks/02-eks/elasticache.tf`에서 Redis SG의 TCP 6379 인바운드 출발지를
`module.eks.node_security_group_id`로 제한한다. 외부 IP에 공개하지 않는다.
2026-11-06 기준 Redis SG `sg-0d40cfdda4e314836`, 허용 EKS 노드 SG `sg-04a95dfc55d3e5977`이다.
재생성 시 ID가 바뀌어도 Terraform 참조로 연결된다. 일반 노드 네트워크를 쓰는 Pod 기준이며,
별도 Pod SG/NetworkPolicy를 적용하면 담당자가 그 경로도 확인해야 한다.

## 복구 순서

1. 로컬에서 기존 `infra/terraform/deploy-all.ps1`로 네트워크·EKS·Redis·배스천·DB를 복구한다.
2. 배스천에서 최신 코드와 기존 GitHub 인증을 준비하고 `infra/scripts/init/run-all.sh`를 실행한다.
3. 초기 단계에서 DB Secret → 기존 앱 Secret → Redis Secret을 복구한 뒤 앱 설치를 진행한다.

`deploy-all.ps1`만으로 이 Kubernetes Secret이 생성되는 것은 아니다.
`07-management`는 현재 Redis와 서브넷 그룹을 조회하는 읽기 전용 IAM 정책을 준비하고,
`run-all.sh`의 `01-base-setup.sh`가 `restore_redis_secret.py`를 실행한다.
AWS 계정·EKS·Redis 식별자·VPC·가용 상태를 확인한 다음 현재 주소로 Secret을 만든다.
주소를 SSM에 고정 저장하지 않아 Redis 재생성 후 예전 주소를 사용하는 것을 방지한다.

```bash
cd ~/3rd_project/infra/scripts/init

# 전체 앱 설치 없이 조회만 수행: missing / ready / update-needed
python3 restore_redis_secret.py --check-only

# Secret만 생성하거나 이 스크립트가 관리하는 주소만 갱신
python3 restore_redis_secret.py

# 값 원문 없이 존재 여부 확인
kubectl -n shop get secret ratelimit-redis
```

동일한 값은 유지한다. 이 스크립트의 소유 표식과 Redis ARN이 있는 Secret만 변경하며,
다른 사람이 만든 값과 다르면 덮어쓰지 않고 중단한다. 동시 수정도 감지한다.
Secret 값이 바뀌어도 환경변수로 읽는 실행 중인 Pod에는 즉시 반영되지 않으므로,
이미 실행 중인 요청 제한 서비스가 있다면 담당자가 정상 재배포해야 한다.

## 역할 경계

인프라: Redis·노드 SG 연결, 배스천 조회 권한, Secret 복구 및 접속 확인.
Istio: 요청 제한 Deployment/Service, 위 Secret 참조, EnvoyFilter·IP 식별·제한값 설정.
이 변경은 요청 제한 정책이나 서비스 배포를 실행하지 않는다.
