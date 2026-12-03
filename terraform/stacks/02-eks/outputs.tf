output "handoff" {
  description = "Cluster and Karpenter integration contract for post-infrastructure workload configuration. No Kubernetes or Helm workloads are installed by this stack."

  value = {
    region                        = local.region
    cluster_name                  = module.eks.cluster_name
    endpoint                      = module.eks.cluster_endpoint
    node_security_group_id        = module.eks.node_security_group_id
    karpenter_controller_role_arn = module.karpenter.iam_role_arn
    karpenter_node_role_name      = module.karpenter.node_iam_role_name
    interruption_queue_name       = module.karpenter.queue_name
    namespace                     = module.karpenter.namespace
    service_account               = module.karpenter.service_account
    subnet_ids                    = local.app_subnet_ids
    discovery_value               = local.cluster_name
    system_node_label             = { workload = "system" }
  }
}
