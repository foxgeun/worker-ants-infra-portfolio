# EKS and Karpenter foundation

This stack creates a standard EKS cluster in `ap-northeast-2`, two small On-Demand system managed node groups (one in each network application subnet), and Karpenter's AWS-side prerequisites. It does not apply Kubernetes manifests, install Helm charts, create users, or send invitations.

The network remote state must export the `handoff` contract with `name`, `region`, `vpc_id`, and `zones.a` / `zones.c` values including `app_subnet_id`. The network `name` and region must match this stack's derived cluster name and `ap-northeast-2`; Terraform stops at plan time when they differ. Karpenter subnet selection relies on `karpenter.sh/discovery = <cluster name>` on the network application subnets. This stack applies that discovery tag only to the EKS shared node security group.

## Configuration

Copy `terraform.tfvars.example`, supply the required account, state bucket, Kubernetes version, administrator roles, and restricted API CIDRs, then initialize with `backend.hcl.example` adapted for the environment.

```powershell
terraform init -backend-config=backend.hcl
terraform plan
```

`kubernetes_version` has no default. Confirm the intended version is currently supported in `ap-northeast-2` before apply. The example uses `1.35` only as an explicit operator-selected value. Addons keep `most_recent = false`; after compatibility review, set exact versions through `addon_version_overrides`.

The public endpoint is enabled by default only when a nonempty list of narrow IPv4 operator CIDRs is supplied. `/24` through `/32` CIDRs are accepted; `0.0.0.0/0`, IPv6, and networks broader than `/24` are rejected. Setting `endpoint_public_access = false` creates a private-only API endpoint and no public CIDR is required.

Access uses EKS API access entries. The Terraform caller is deliberately not granted implicit administrator access. `admin_role_arns` is required and accepts only IAM role ARNs in `account_id`; optional `viewer_role_arns` receives `AmazonEKSViewPolicy` limited to the `app` namespace.

System nodes use AL2023, IMDSv2, On-Demand capacity, and the `workload=system` label. They intentionally have no taints because tainting the only bootstrap nodes can deadlock core add-ons. Application workloads must target a Karpenter NodePool, which is outside this foundation stack. Review `system_node_instance_types` capacity and cost before applying.

The `handoff` output exposes the cluster endpoint, node security group, Karpenter controller/node/queue identifiers, pod identity settings, application subnet IDs, Karpenter discovery value, and the system-node label for later workload automation.

## Pod IP capacity and CNI configuration

The managed `vpc-cni` add-on keeps secondary-IP mode (`ENABLE_PREFIX_DELEGATION=false`). Its configuration is owned by this stack and is reapplied by the normal infrastructure restore:

| Setting | Value | Meaning |
| --- | --- | --- |
| `MINIMUM_IP_TARGET` | `10` | Minimum total allocated Pod IPs per node, including addresses in use. |
| `WARM_IP_TARGET` | `3` | Target spare Pod IPs per node; allocate more as Pods consume the pool. |

The positive IP target overrides the default warm-ENI behavior. This avoids reserving a complete extra interface's addresses on every node in the small `/24` app subnets. These targets are not Pod limits or a promise of exactly three spare addresses at every instant. Allocation still depends on subnet capacity, instance limits, cooldowns, and EC2 API availability. Keeping a minimum pool reduces allocation calls during node startup; monitor allocation latency and EC2 API throttling as workload churn grows.

On 2026-11-05, AZ-c had 10 nodes and no free subnet addresses, while AZ-a had 2 nodes and 195 free addresses. CloudTrail recorded `Client.InsufficientFreeAddressesInSubnet` for the affected node. The fix addresses over-reservation; it does not make subnet capacity unlimited or rebalance existing workloads.

Before apply, inspect the saved Terraform plan and confirm that only the expected CNI configuration changes. The add-on rolls its `aws-node` DaemonSet. After apply, verify:

```bash
aws eks describe-addon --cluster-name worker-ants-dev --addon-name vpc-cni --region ap-northeast-2
kubectl -n kube-system rollout status daemonset/aws-node --timeout=300s
kubectl get pods -A --field-selector=status.phase=Pending
aws ec2 describe-subnets --region ap-northeast-2 --filters Name=tag:karpenter.sh/discovery,Values=worker-ants-dev --query 'Subnets[].{Subnet:SubnetId,AZ:AvailabilityZone,FreeIPs:AvailableIpAddressCount}'
```

Use the account's authenticated CLI profile and the `worker-ants-dev` kubeconfig context. Check new events and Pod readiness; old `FailedCreatePodSandBox` events remain visible after recovery. Validate allocation on the previously affected node and compare existing application restart counts. Do not infer network readiness only from the EKS add-on's `ACTIVE` status.

Rollback requires an explicit, reviewed configuration update. To return to the previously uncustomized add-on, set `configuration_values = jsonencode({})`, inspect the plan, apply it, and verify the effective `aws-node` environment. Simply omitting the field may preserve the current configuration because the provider treats it as optional/computed. Resetting to the default pool behavior can exhaust the same subnet again; inspect free addresses before rollback. Keep the previous add-on version and configuration in the operator's private evidence directory.

### Team handoff

- **Infrastructure:** own the CNI pool configuration, subnet/node capacity checks, and restore consistency.
- **Frontend/backend owners:** review AZ topology spread for stateless workloads with infrastructure. Hostname spread alone does not guarantee AZ balance. Check PVC/AZ constraints before changing stateful placement.
- **Istio owner:** add connection-termination details and upstream host to access logs, then coordinate HTTP idle/keep-alive settings with app owners. The last 1,000-VU/300-second run had 127 traced `UC` 503s (backend 97, guest frontend 22, tier router 8); the IP-pool change does not by itself establish or fix their underlying connection-termination cause.
- Re-run the agreed load scenario after coordinated changes. A passing small allocation check is not proof of 1,000- or 10,000-user capacity.

References: [AWS CNI IP targets](https://github.com/aws/amazon-vpc-cni-k8s/blob/v1.22.4/docs/eni-and-ip-target.md), [managed CNI updates](https://docs.aws.amazon.com/eks/latest/userguide/vpc-add-on-update.html).

### Applied verification (2026-11-05)

The reviewed Terraform plan updated only `module.eks.aws_eks_addon.before_compute["vpc-cni"]`, with zero creates/deletes. At 17:03 KST, free addresses were AZ-c **96** (previously 0) and AZ-a **212** (previously 195). All 12 CNI Pods and all 12 nodes were ready; no Pods were Pending at that check. Previously IP-blocked Istio CNI, ztunnel, and Alloy Pods were ready, with no restart increases among the existing observed Pods.

Temporary validation Pods on the previously starved node and an AZ-a node both obtained IPs, resolved cluster DNS, and connected to the Kubernetes API TCP port. Both validation Pods were removed. Two public product-list reads returned HTTP 200. These observations validate this recovery, not the separate HTTP 503 root cause or future load-test capacity.

The full EKS-stack Terraform follow-up plan, refreshed through the existing bastion connection, had no remaining managed-resource changes. No infrastructure was added or deleted for this fix.

## Local verification

After `terraform init -backend=false` has downloaded the pinned modules, run:

```powershell
terraform fmt -check -recursive
terraform validate
.\tests\guardrails.ps1
```

The guardrail test copies the production `variables.tf` and an HCL test fixture into a unique project-local `.local/test-fixtures` directory, then runs native `terraform test`. It verifies the real input validations without reading remote state, using AWS credentials, or creating cloud resources; the script verifies that exact generated fixture path before removing it.
