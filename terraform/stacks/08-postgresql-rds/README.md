# 개발용 PostgreSQL RDS

기존 서울 VPC의 private data subnet과 EKS node security group을 참조하는 독립 Terraform state입니다. 기본값은 PostgreSQL 17, Single-AZ, `db.t4g.micro`, 암호화된 gp3 20 GiB, TLS 필수입니다. 공개 접속을 허용하지 않습니다.

서울에서 Multi-AZ로 복원할 환경은 로컬 `terraform.tfvars.json`에 `"multi_az": true`를 설정합니다. RDS가 private data subnet 두 곳에 걸쳐 배치를 관리합니다. `availability_zone_key`는 Single-AZ에서만 사용합니다. 이미 Multi-AZ로 운영 중인 DB는 다음 계획에도 같은 값을 넣습니다. 기존 DB를 전환할 때는 Terraform 계획에서 DB가 제자리 업데이트(`update`)인지 확인하고, 적용 후 `MultiAZ`와 `SecondaryAvailabilityZone`을 조회합니다.

이 스택은 **삭제 가능한 개발 환경**이며, 실행 중 데이터 보호를 위해 RDS 자동 백업을 7일 보관합니다. 삭제 보호 해제·최종 스냅샷 생략·인스턴스 삭제 시 자동 백업 삭제 정책은 유지합니다. 따라서 자동 백업이 켜져 있어도 Terraform으로 DB를 삭제한 뒤 데이터가 자동으로 돌아오지는 않습니다. DB 삭제 전 별도의 S3 백업 검증이 필요합니다. 상태 S3는 DB 데이터 백업이 아닙니다.

기존 DB의 자동 백업을 0일에서 7일로 변경하면 중단이 발생합니다. `apply_immediately=false`로 기존 유지보수 시간(UTC 일요일 19:00~19:30, 한국 월요일 04:00~04:30)에 적용되도록 합니다. Terraform apply 성공과 실제 자동 백업 활성화는 구분해야 합니다. RDS의 현재 `BackupRetentionPeriod`, `PendingModifiedValues`, `LatestRestorableTime`으로 적용 상태와 시점 복구 가능 여부를 확인합니다. 예약 변경이 반영되기 전에는 기존 S3 백업을 사용합니다.

자동 백업 시간은 UTC 18:00~18:30(한국 매일 03:00~03:30)입니다. DB 중지 중에는 새 자동 백업이 생성되지 않습니다. 프로덕션용 고가용성·영구 보존 구성은 포함하지 않습니다.

`backend.hcl.example`과 `terraform.tfvars.example`을 현재 팀의 값으로 검토하여 로컬 설정을 준비합니다. 공통 실행기는 `terraform.tfvars.json`을 검사합니다. `db_password`는 tfvars에 쓰지 않고 숨김 입력 또는 `TF_VAR_db_password`로 전달합니다. `ephemeral` 및 `password_wo`를 사용하므로 암호가 state/plan에 저장되지 않습니다. 기존 DB의 암호 변경은 별도 회전 절차이며 일반 복원 버튼은 password version 변경을 차단합니다.

생성 순서: network, EKS, RDS. 삭제 순서: 검증된 백업, RDS, EKS, network. SQL 테이블과 서비스 계정은 이 스택에서 생성하지 않고 별도 복원·마이그레이션 및 계정 준비 단계에서 관리합니다.

DB 전용 정리는 `infra/terraform` 폴더의 `destroy-db.ps1`로 수행합니다. `-PlanOnly`는 조회·계획만, 무옵션 실행은 `DELETE DB` 입력 후 DB 본체·전용 부속 자원·관리 state 기록을 정리합니다. 생성용 비밀번호나 network/EKS state가 필요하지 않습니다. S3 백업·ECR 이미지·S3 state 파일은 유지하며 DB 데이터·RDS 자동 백업·DB 로그는 삭제합니다. [DB 전용 정리 안내](../../docs/db-destroy.md)를 먼저 확인합니다.
