output "handoff" {
  value = {
    account_id                 = var.account_id
    region                     = local.region
    name                       = local.name
    identifier                 = aws_db_instance.this.identifier
    host                       = aws_db_instance.this.address
    port                       = aws_db_instance.this.port
    database                   = aws_db_instance.this.db_name
    app_username               = aws_db_instance.this.username
    lifecycle_mode             = "disposable-dev"
    eks_node_security_group_id = data.aws_security_group.eks_nodes.id
    cluster_name               = local.eks.cluster_name
    cluster_endpoint           = local.eks.endpoint
    security_group_id          = aws_security_group.this.id
    vpc_id                     = local.network.vpc_id
    network_must_persist       = false
    multi_az                   = aws_db_instance.this.multi_az
    tls_mode                   = "verify-full"
  }
}
