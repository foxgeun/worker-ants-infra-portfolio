# ECR 이미지 저장소 보존 스택

`ant-backend`, `ant-frontend`, `ant-ai`를 EKS와 별도 상태로 관리합니다.
대상은 팀 계정 `425389088724`, 서울 `ap-northeast-2`입니다.
저장소 이름, URL, 태그 가변성, 스캔 설정은 유지합니다. 이미지 정리 정책을 추가하지 않습니다.

## 현재 단계

이 변경은 **이전 준비 코드**입니다. 코드 작성·모의 검증만으로 원격 상태의 소유권이 옮겨지지 않습니다.
`02-eks`의 기존 ECR 상태를 이전하고 아래 완료 조건을 확인하기 전에는 원클릭 복원·삭제에 적용하지 않습니다.
기존 작업 폴더와 버튼은 그대로 유지하며, 별도 검토 브랜치에서 먼저 확인합니다.

- `11-container-registry`: 기존 저장소 3개의 관리자가 됩니다.
- `02-eks`: 기존 저장소를 조회하고 기존 `ecr_repository_urls` 출력을 제공합니다.
- `removed { lifecycle { destroy = false } }`: 옛 상태를 읽더라도 저장소 삭제를 계획하지 않습니다.
- 원클릭 스크립트는 ECR `forget`을 허용하지 않습니다. 이전은 독립된 작업으로 완료해야 합니다.
- `11`은 일반 `deploy-all.ps1` / `destroy-all.ps1`의 실행 목록에 넣지 않습니다.
- `force_delete=false`와 `prevent_destroy=true`는 Terraform 보호 장치입니다. 콘솔/API 직접 삭제를 금지하는 IAM 정책은 아닙니다.

## 기존 저장소 이전 절차 — 아직 실행하지 않음

이 문서는 자동 실행 스크립트가 아닙니다. 두 상태를 원자적으로 옮길 수 없으므로 작업 창 동안 팀의 Terraform 실행과 CI 배포를 중단해야 합니다. 상태별 잠금만으로 다른 상태나 팀원의 실행까지 잠기지는 않습니다.

### 1. 실제 대상과 복구 자료 확인

1. STS로 팀 계정·역할을 확인합니다. `team-sydney`는 프로필 이름이며 이번 대상 리전은 서울입니다.
2. 세 ECR 저장소의 ARN, URL, 암호화, 태그, 이미지 digest 목록을 읽어 작업 전 기준으로 남깁니다. 이미지 push/정리 작업도 비교가 끝날 때까지 멈춥니다.
3. `02-eks`와 `11`의 실제 backend bucket/key/region, `default` workspace를 확인합니다. 기존 `11` 상태가 있다면 중복 소유 여부를 먼저 조사합니다.
4. 기존 상태를 `terraform state pull`로 백업하고 SHA256, lineage, serial, S3 객체 버전을 기록합니다. raw state에는 민감 정보가 있을 수 있으므로 접근 제한된 로컬 `.local`에 보관하고 Git에 넣지 않습니다. PowerShell 5의 기본 리다이렉션 대신 UTF-8로 저장합니다.
5. 소스에서 이전할 주소는 정확히 다음 세 개뿐입니다. 다른 EKS 자원·출력은 일괄 삭제하거나 교체하지 않습니다.

```text
aws_ecr_repository.app_repos["ant-ai"]
aws_ecr_repository.app_repos["ant-backend"]
aws_ecr_repository.app_repos["ant-frontend"]
```

### 2. 목적지 가져오기 계획 준비

1. `backend.hcl.example`을 로컬 `backend.hcl`로 복사합니다. key는 반드시 `stacks/11-container-registry/terraform.tfstate`로 분리합니다.
2. 기존 프로젝트의 AWS 인증 연결 방식을 사용합니다. 로그인 세션을 Terraform이 직접 읽지 못하면 기존 `credential_process` 연결을 이용하고 자격 증명을 파일·화면에 출력하지 않습니다.
3. `terraform init -reconfigure "-backend-config=backend.hcl" "-lockfile=readonly"`로 초기화합니다.
4. `import-existing.tf.example`을 로컬 `import-existing.tf`로 복사합니다. 기존 저장소에는 이 import 없이 생성 계획을 적용하지 않습니다.
5. 목적지에서 저장된 plan과 JSON을 만듭니다. import 대상 3개가 위 이름/ARN과 일치해야 합니다. **create/delete/replace가 하나라도 있으면 중단합니다.**
6. 기존 상태의 `force_delete=true`를 `false`로 정정하는 계획은 가능하지만, 이름·암호화·이미지 태그 가변성·스캔·태그 변경은 이번 범위 밖입니다. 실제 태그가 예제와 다르면 먼저 코드를 맞추고 다시 검토합니다.

### 3. 승인된 작업 창에서 관리 소유권 이전

사전 계획만으로 적용되지는 않습니다. 아래 실제 원격 상태 쓰기 작업은 별도 이전 단계에서 실행합니다.

1. 모든 실행 주체를 멈추고, 소스·목적지 상태가 검토 후 바뀌지 않았는지 다시 확인합니다.
2. 소스 상태의 **위 세 주소만** 제거하고 곧바로 목적지의 검토된 import 계획을 적용합니다. 상태 제거 자체는 AWS 저장소·이미지를 삭제하지 않습니다.
3. 보통은 소스 `removed` 계획을 사용합니다. 그러나 네트워크가 이미 삭제된 경우 EKS 전체 계획은 네트워크 handoff를 읽지 못합니다. 이 경우 전체 EKS apply를 강행하지 않고, 정확한 세 주소를 대상으로 `terraform state rm -dry-run`을 검토한 뒤 같은 주소의 state 제거를 별도로 수행합니다. 목적지 import 준비 전에 소스 상태부터 지우면 안 됩니다.
4. CLI의 따옴표 처리가 PowerShell 버전에 따라 다를 수 있습니다. dry-run이 정확히 세 주소를 출력하는지 확인하고, 전체 리소스 그룹이나 스택을 대상으로 확대하지 않습니다. 원격 작업의 잠금은 끄지 않습니다.
5. 소스 제거 후 목적지 import가 실패하면 팀 실행을 계속 멈춘 상태로 import를 재개합니다. 저장소 삭제·재생성으로 해결하지 않습니다. 상태 일부만 이전된 경우 양쪽을 먼저 대조합니다.
6. `terraform state push -force`, 옛 상태 전체 덮어쓰기, ECR 이미지 삭제 명령은 사용하지 않습니다. 이전 도중 옛 EKS 코드로 실행하면 기존 저장소를 다시 생성하려 하므로 실행 주체 전부가 새 코드로 전환되어야 합니다.

### 4. 완료 조건

- `02-eks`에 **관리 리소스** `aws_ecr_repository.app_repos`가 0개, `11`에 정확히 3개 있습니다. `data.aws_ecr_repository` 조회 상태는 남을 수 있습니다.
- 이전 전후 ARN/URL/이미지 digest 목록이 일치합니다.
- `11`의 최신 정상 plan은 변경 없음이고, destroy plan은 `prevent_destroy`로 차단됩니다.
- 네트워크 복원 후 EKS plan이 ECR 생성·삭제·forget 없이 기존 URL을 출력합니다.
- 전체 원클릭의 사전 점검을 다시 통과합니다. ECR 분리만으로 Redis/Kafka 데이터 보존, 배스천 고정 IP, 다른 오래된 상태 문제가 해결되지는 않습니다.
- 실제 사용 폴더·CI를 새 커밋으로 전환한 다음 팀 실행을 재개합니다.

## 처음 만드는 별도 환경

이 스택은 현재 팀 계정에 고정되어 있습니다. 다른 AWS 계정으로 옮길 때는 account/backend/저장소 소유자를 검토해야 합니다.
저장소가 없는 새 환경에서는 import 예제를 활성화하지 않고, `11`의 저장소 생성 계획을 별도 검토·적용한 다음 EKS를 복원합니다. 일반 원클릭은 이미지 저장소를 새로 만드는 작업을 대신하지 않습니다.

## 오프라인 검증

`infra/terraform/tests/ecr-preservation.py`는 임시 로컬 상태와 실제 Terraform provider를 사용합니다. AWS 인증을 제거하고 로컬 ECR 조회 응답만 허용합니다. 테스트용 `state mv -state/-state-out`은 임시 상태에만 사용하며 원격 이전 방법으로 자동 실행하지 않습니다.

```powershell
python tests/ecr-preservation.py --terraform <terraform.exe> --provider-dir <provider-cache> --evidence-dir <local-output>
```

실제 AWS에 대한 import/apply, 이미지 다운로드, 컨테이너 실행, DR 복원 성공을 증명하는 테스트는 아닙니다.

참고: [HashiCorp 상태 간 리소스 이전](https://developer.hashicorp.com/terraform/language/state/refactor), [리소스를 삭제하지 않고 관리 해제](https://developer.hashicorp.com/terraform/language/state/remove).
