# 이전 원클릭 절차 안내 종료

이 문서의 과거 `deploy-all.ps1`·`destroy-all.ps1` 통합 복원/삭제 안내는 현재 실행 방식이 아닙니다. 데이터·백업 자동 폐기 또는 DB 자동 백업을 기본 명령의 동작으로 해석하지 않습니다.

현재 사용법은 [인프라·DB 복원과 삭제 운영 순서](db-lifecycle.md)가 기준입니다.

- `deploy-all.ps1`: 기본 인프라와 기존 backend DB Secret. RDS 생성·데이터 복원 제외.
- `restore-from-s3.ps1`: 선택한 S3 백업으로 삭제된 DB 복구. 기존 DB가 있으면 중단.
- `destroy-db.ps1`: RDS·DB 부속 자원만 삭제. PVC/EBS는 기본 인프라 정리가 담당하며 자동 백업 없음.
- `destroy-all.ps1`: 배스천 → EKS → 네트워크 삭제. DB·백업 S3·ECR·보존 EIP 제외.
- `deploy-with-db.ps1`: 별도 검증형 DB 실행기. 기본 미리보기, `-Apply`로 적용.
- `destroy-with-db-backup.ps1`: 이름에 backup이 있지만 현재 백업 기능 없음. 기본 삭제 호환 경로만 유지.

내부 `OneClick-Lifecycle.ps1`과 관련 과거 테스트·구성 기록은 이전 구현을 위해 남아 있으며 팀 공통 진입점으로 안내하지 않습니다. 삭제한 Kafka/Loki EBS ID를 과거 보존 체크포인트로 다시 연결하지 않습니다. [빈 디스크 복구·고정 IP 유지](empty-storage-restore.md)를 따릅니다. 과거 구현은 Git 이력에서 확인할 수 있습니다.
