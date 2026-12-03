output "handoff" {
  description = "Network contract consumed by EKS and the data teammate. No credentials."
  value = {
    name     = var.name
    region   = "ap-northeast-2"
    vpc_id   = aws_vpc.this.id
    vpc_cidr = aws_vpc.this.cidr_block
    zones = {
      for key, zone in local.zones : key => {
        az               = zone.az
        public_subnet_id = aws_subnet.public[key].id
        app_subnet_id    = aws_subnet.app[key].id
        data_subnet_id   = aws_subnet.data[key].id
        public_cidr      = aws_subnet.public[key].cidr_block
        app_cidr         = aws_subnet.app[key].cidr_block
        data_cidr        = aws_subnet.data[key].cidr_block
        nat_gateway_id   = aws_nat_gateway.this[key].id
      }
    }
  }
}
