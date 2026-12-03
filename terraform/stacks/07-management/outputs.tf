output "handoff" {
  description = "SSH connection details; contains no private key or AWS credentials."
  value = {
    name                = local.name
    region              = "ap-northeast-2"
    instance_id         = aws_instance.management.id
    public_ip           = data.aws_eip.management.public_ip
    private_ip          = aws_instance.management.private_ip
    security_group_id   = aws_security_group.management.id
    username            = "ubuntu"
    ssh_port            = 22
    key_pair_name       = aws_key_pair.operator.key_name
    cluster_name        = local.eks.cluster_name
    cluster_endpoint    = local.eks.endpoint
    remote_project_path = "/home/ubuntu/aws-infra"
  }
}

