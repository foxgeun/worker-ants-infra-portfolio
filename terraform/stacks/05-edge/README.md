# HTTPS edge

This root creates the single-region public edge: a public Seoul ALB in the two existing public subnets, a private versioned S3 static bucket, CloudFront, ACM DNS validation, and Route53 aliases. It creates neither a hosted zone nor a domain registration, and it creates no recovery-region workload. The `us-east-1` ACM certificate exists only because CloudFront requires viewer certificates there.

## Scope: separate from the current service ALB

This is an **optional, separate Terraform-owned edge**, not the Ingress-managed ALB currently serving the project. The current service uses AWS Load Balancer Controller and Ingress Group `worker-ants-shared-alb`; its Ingress rules route the shop domains to the Istio gateway and `backend.local` to the backend target group. See the [operating-path comparison and dated health check](../../README.md#현재-운영-alb와-별도-05-edge-구분).

The default `deploy-all.ps1` restores stacks 01, 02, 09 and 07; it does not apply `05-edge`. The TargetGroupBinding requirement and possible pre-binding 503 described below apply **when adopting this separate stack**, not as a statement that the current Ingress ALB remains unconnected. Do not automatically import the existing service ALB into this stack or let both management paths configure the same resource.

On 2026-10-28 the current service ALB used an HTTP 80 listener. This stack's CloudFront-to-ALB HTTPS 443 design is a different traffic segment/configuration; the client-facing HTTPS/DNS/CDN termination must be checked independently. Healthy ALB targets alone do not establish end-to-end application success.

## Inputs and contracts

Set `account_id`, `state_bucket`, an existing `route53_zone_id`, `application_domain` (for example `app.example.com`), and a distinct `origin_domain` (for example `origin.example.com`). Both names must be subdomains of the selected hosted zone. `network_state_key` and `eks_state_key` default to the existing stack conventions and the remote states must export their documented `handoff` values.

The Seoul ALB certificate covers both names. CloudFront reaches the ALB over HTTPS at `origin_domain`; its viewer certificate covers `application_domain`. The managed `AllViewer` origin-request policy forwards the viewer `Host`, so Istio receives `application_domain` and must route it. The ALB certificate also contains that name while TLS SNI uses `origin_domain`.

CloudFront only exposes HTTPS to viewers. Its default behavior forwards all HTTP methods to the ALB and uses AWS Managed-CachingDisabled. `/assets/*` uses the regional S3 origin through an Origin Access Control that always signs SigV4 requests and AWS Managed-CachingOptimized. The bucket blocks public access, uses versioning, and permits reads only from this distribution ARN; it also denies non-TLS S3 requests.

The ALB listens only on 443 with a modern TLS policy. Its security group admits that port only from AWS's CloudFront origin-facing managed prefix list, and it egresses only to the EKS node security group on 8080 and 15021. The stack adds reciprocal node-SG rules. The IP target group uses HTTP port 8080 and checks HTTP `15021/healthz/ready`. There are intentionally no Terraform target attachments: the platform-owned AWS Load Balancer Controller `TargetGroupBinding` registers Istio pods.

After AWS apply, HTTP requests can return **503** until that `TargetGroupBinding` and ready Istio ingress pods have registered healthy targets. This is expected deployment sequencing, not a signal to open the ALB security group.

## Run

Copy `terraform.tfvars.example` to a private `terraform.tfvars`, supply real values, then configure a backend copied from `backend.hcl.example`.

```powershell
terraform init -backend-config=backend.hcl
terraform plan
```

The local tests use mocked AWS and remote-state data only. They do not call AWS, validate ACM DNS in the cloud, or apply resources.
