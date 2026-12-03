# 빈 디스크 복구와 배스천 고정 IP 유지

> 2026-10-26 계정 이전 준비 브랜치: 새 계정은 `123456789012`이며 최종 전환 전 배스천은 임시 IP `x.x.x.x`을 사용합니다. 기존 `x.x.x.x`은 전환 후에도 유지할 예정입니다. 전환 완료 여부는 [이전 안내](account-migration-20261026.md)를 먼저 확인합니다.
2026-10-21 개발 환경의 Kafka 디스크 3개, Loki 디스크 1개와 배스천 IP는 재사용하지 않는 방식으로 정리합니다. 기존 Kafka 메시지·처리 위치와 디스크에만 남은 로그는 복원 대상이 아닙니다. S3의 DB 백업·로그, Terraform state, ECR 이미지, SSM Secret은 유지합니다.

2026-10-22 변경: 새로 복구한 배스천 IP `x.x.x.x`은 영구 유지합니다. 이전 IP `54.116.136.234`는 이미 반납했으므로 사용하지 않습니다. 디스크 초기화 정책은 그대로 유지합니다.

## 팀원 적용 방법

저장소의 `main` 브랜치에서 최신 코드를 받은 뒤 기존 배포 명령을 사용합니다. AWS 프로필은 본인 PC에 설정된 팀 계정(`123456789012`) 프로필을 선택합니다.

```powershell
git pull --ff-only origin main
cd infra/terraform
./deploy-all.ps1 -Profile <본인-AWS-프로필>
```

현재 팀의 공유 Terraform state에는 IP 보존 전환까지 적용되어 있습니다. 별도의 `terraform state rm`이나 IP 재할당은 필요 없습니다. `destroy-all.ps1`을 사용하기 전에도 반드시 최신 코드를 받습니다. 업데이트하지 않은 예전 코드는 다음 복구 때 다른 IP를 만들 수 있습니다.

복구 후 접속 정보는 `ubuntu@x.x.x.x`이며 기존 팀 SSH 키를 사용합니다. Grafana의 CloudWatch IAM 역할은 `09-monitoring-storage`에서 관리하고, `07-management`에서는 중복 생성하지 않습니다. `deploy-all.ps1`이 EKS 복구 직후 `09-monitoring-storage`를 적용하여 Loki·Tempo·Grafana 역할이 새 EKS의 OIDC를 신뢰하도록 갱신합니다.

## 복구 순서

1. `infra/terraform`에서 팀 계정으로 로그인하고 `./deploy-all.ps1 -Profile <본인 프로필>`을 실행합니다. 네트워크 → EKS → 모니터링 IAM → 배스천 순서이며 RDS 생성과 데이터 복원은 별도 절차입니다.
2. MobaXterm·VS Code 접속 주소는 `x.x.x.x`을 사용합니다. 아래 명령의 `public_ip`도 같은 값인지 확인합니다.

   ```powershell
   terraform -chdir=stacks/07-management output -json handoff
   ```

3. DB가 필요한 경우 기존 RDS 복원 절차를 완료한 후 새 배스천에서 `infra/scripts/init/run-all.sh`를 실행합니다. `run-all.sh`는 GitHub 기본 브랜치를 다시 내려받으므로 팀원 사용 전 변경사항을 기본 브랜치에 반영해야 합니다.
4. EKS 스택의 EBS CSI 드라이버와 `gp2` StorageClass로 Kafka 10GiB × 3개, Loki 10GiB × 1개를 새로 생성합니다. 기존 PV/PVC 내보내기 파일이나 삭제한 EBS ID를 수동 적용하지 않습니다. S3에 이미 저장된 Loki 로그는 삭제하지 않습니다.
5. Kafka 사용자는 새 클러스터에서 다시 생성하고 `04-kafka.sh`가 현재 비밀번호를 backend Secret으로 동기화합니다. 이전 Kafka 비밀번호를 복원하지 않습니다.

```bash
kubectl get storageclass gp2
kubectl -n kube-system rollout status deployment/ebs-csi-controller --timeout=300s
kubectl -n kafka get kafka,kafkanodepool,pvc
kubectl -n monitoring get pvc
kubectl -n kafka wait --for=condition=Ready kafka/my-kafka-cluster --timeout=600s
```

PVC가 `Bound`이고 Kafka가 `Ready`인지 확인합니다. 기존 디스크 보존 체크포인트를 이용하는 과거 `oneclick.py` 재연결 복구는 삭제된 디스크를 복구하지 못합니다. 이번 초기화는 위의 새 설치 경로를 사용하며, 보존 복구의 누락 디스크 검증은 완화하지 않습니다.

## IP 수명과 데이터 범위

`07-management`는 `data.aws_eip.management`로 공유 설정의 `management_eip_allocation_id`를 조회합니다. `removed` 블록의 `destroy = false`로 기존 관리 항목만 state에서 제거하며 IP는 반납하지 않습니다. `destroy-all.ps1`은 배스천과 IP 연결을 제거하지만 IP 할당은 유지하고, 다음 배포는 같은 IP를 새 배스천에 연결합니다. NAT Gateway의 IP는 기존 삭제 정책을 유지합니다.

코드 변경 후 관리 스택에 일반 `terraform plan`/`apply`를 한 번 적용해야 state 전환이 완료됩니다. `terraform state rm`은 따로 실행하지 않습니다. 두 삭제 경로의 검증기는 이 IP의 반납 계획을 차단합니다. 이 IP를 AWS에서 직접 반납하면 복구 시 조회가 실패하며, 다른 IP를 임의로 생성하지 않습니다. IP는 인프라를 내려도 과금되므로 별도 승인 없이 반납하지 않습니다.

이 절차는 인프라와 빈 작업용 디스크를 다시 만드는 절차입니다. DB 데이터는 S3 백업을 별도로 복원하며 애플리케이션의 배포·정상 동작은 각 단계에서 확인합니다.
