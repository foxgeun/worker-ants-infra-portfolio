# SSH management host

This optional root adds the operator's MobaXterm/VS Code SSH access to the existing network and EKS cluster. It creates one Canonical Ubuntu 24.04 amd64 `t3.small` instance, encrypted 20 GiB gp3, IMDSv2, an operator public key, the retained bastion instance profile, configurable IPv4 SSH ingress on TCP 22, and a security-group reference allowing the host to reach the EKS private API on TCP 443.

Its team S3 state key is separate (`stacks/07-management/terraform.tfstate`). The EKS stack owns the cluster and bastion Kubernetes access entries. This stack uses the existing bastion IAM role and attaches the SSM managed policy; it does not create a new administrator identity. Existing EKS system nodes are not SSH management hosts.

Supply a pinned Canonical AMI, operator public key, SSH source IPv4 /32 addresses or an explicitly chosen `0.0.0.0/0`, and the reviewed SHA256 for the official AWS CLI archive. `install-tools.sh.tftpl` installs Terraform 1.15.9, AWS CLI v2, kubectl 1.31.14 by default, Helm 3.19.0 and utility packages. Terraform/kubectl/Helm are checked against official HTTPS checksum files. The existing AWS CLI installer downloads the current v2 archive; the legacy hash input is not consumed by that installer. No credential material is in user data. A 2 GiB swap file supports Terraform and VS Code on the 2 GiB host.

From `infra/terraform`, on Linux with the corresponding AWS operator login and the reviewed team inputs already present:

```bash
terraform -chdir=stacks/07-management init -backend-config=backend.hcl -lockfile=readonly
terraform -chdir=stacks/07-management plan -out=management.tfplan
terraform -chdir=stacks/07-management apply management.tfplan
terraform -chdir=stacks/07-management output -json handoff
```

Use the existing resources and state when resuming. The reviewed team `terraform.tfvars.json` and `backend.hcl` are tracked. Personal keys, credentials, state and plans remain excluded; never replace shared backend settings with examples. Do not copy Windows `.terraform` or `.tools` directories to Linux. Initialization downloads the proper Linux providers.

This stack looks up retained EIP `x.x.x.x` (`eipalloc-0babdf065b59e7043`) and associates it with the bastion. Destroy removes the association and instance, not the allocation. The next restore reuses the same EIP; manually releasing it causes lookup failure. Instance hours, storage, and public IPv4 usage consume credits or incur the applicable charges.

## SSH 접속 범위 (2026-10-28)

사용자 요청에 따라 공유 `terraform.tfvars.json`의 `ssh_allowed_cidrs`는 `["0.0.0.0/0"]`입니다. IPv4 어디서든 배스천의 TCP 22 접속을 시도할 수 있으며 기존 개인 키 인증이 필요합니다. DB 포트나 EKS API의 접속 범위를 넓히는 설정은 아닙니다. 최신 코드를 받은 뒤 `deploy-all.ps1`로 복원하면 같은 SSH 규칙을 다시 생성하므로 접속자의 공인 IP가 바뀌어도 `/32` 설정을 매번 수정할 필요가 없습니다.

보안 그룹 자체의 이전 설명 문구는 그룹 교체를 방지하기 위해 유지합니다. 실제 허용 범위는 설명 문구가 아닌 위 변수와 SSH 인바운드 규칙을 기준으로 확인합니다.

Team members need their own Linux user/key and AWS identity; do not distribute the initial operator private key or share a Unix account containing AWS login sessions.

## kubectl 버전

`kubectl_version`은 검토한 패치 버전으로 고정하며 기본값은 `1.31.14`입니다. 실제 EKS의 major/minor와 다르면 Terraform 계획을 중단합니다. EKS 버전을 변경할 때 해당 계열의 패치 버전도 함께 지정합니다. 공식 다운로드의 SHA256을 검증한 뒤 설치합니다.

이 템플릿은 새 배스천의 첫 부팅에 적용됩니다. 기존 배스천은 `user_data` 변경만으로 교체하지 않으므로, 이미 생성된 서버의 kubectl은 설치된 버전을 확인한 뒤 별도로 교체해야 합니다.

참고: [AWS의 kubectl 설치 및 호환 기준](https://docs.aws.amazon.com/eks/latest/userguide/install-kubectl.html).
