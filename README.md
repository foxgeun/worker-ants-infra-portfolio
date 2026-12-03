# AWS EKS & Strimzi Kafka 클라우드 인프라 자동화 포트폴리오

AWS 환경에서 Multi-AZ 네트워크와 EKS 클러스터를 Terraform(IaC)으로 구축하고, Strimzi 기반 Apache Kafka 메시징 클러스터 운영 및 PowerShell 원클릭 배포·삭제 자동화를 구현한 인프라 포트폴리오입니다.

> 본 저장소는 팀 프로젝트의 전체 코드 중 **본인이 담당한 클라우드 인프라·메시징·자동화 파트**를 보안 정보(계정 ID, IP, 시크릿) 제거 후 정리한 공간입니다.

---

## 🛠 Tech Stack
- **Cloud & IaC:** AWS (VPC, EKS, RDS, S3, IAM, ECR), Terraform (HCL)
- **Container & Messaging:** Kubernetes, Strimzi Apache Kafka
- **Automation:** PowerShell (`deploy-all.ps1`, `destroy-all.ps1`), Python

---

## 📂 디렉토리 구조
```text
.
├── terraform/      # Multi-AZ VPC, EKS, IAM, 모니터링 스토리지 IaC 및 배포/삭제 자동화 스크립트
└── kafka/          # Strimzi Operator, Kafka 클러스터, 토픽, 유저 및 메트릭 모니터링 매니페스트
```

---

## 🚀 주요 담당 역할 및 구현 내용

### 1. Terraform 기반 AWS 인프라 구축 및 원클릭 자동화 (`terraform/`)
- 서울 리전(`ap-northeast-2`) 2개 AZ 기반의 Public / App / Data 서브넷 및 NAT Gateway 네트워크 모듈 구성
- EKS 클러스터, EBS CSI, 모니터링 스토리지(S3 + IRSA), 배스천 서버 스택 분리 설계
- PowerShell 스크립트(`deploy-all.ps1`, `destroy-all.ps1`)를 작성해 **네트워크 → EKS → 스토리지 → 배스천** 순서의 일괄 복원 및 비용 절감을 위한 안전한 순차 삭제 자동화 구현

### 2. Strimzi 기반 Apache Kafka 클러스터 구축 (`kafka/`)
- EKS 환경에서 Strimzi Operator를 활용한 Kafka 클러스터(`kafka-cluster.yaml`), 토픽(`kafka-topic.yaml`), 백엔드 인증 유저(`backend-user.yaml`) 선언적 관리
- `kafka-metrics-cm.yaml` 및 `kafka-podmonitor.yaml` 구성을 통한 Prometheus 기반 브로커 메트릭 수집 환경 연동

---

## 📌 아키텍처 다이어그램
<!-- docs/architecture.png 파일을 추가한 뒤 아래 주석을 해제하세요 -->
<!-- ![Architecture](./docs/architecture.png) -->
