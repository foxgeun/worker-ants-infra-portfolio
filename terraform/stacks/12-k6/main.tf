locals {
  name        = "${var.project_name}-${var.environment}-k6"
  bucket_name = "${var.project_name}-${var.environment}-${var.account_id}-k6-${var.region}"
  runner_files = {
    for name in ["config.js", "flows.js", "test.js", "run.sh"] :
    name => file("${path.module}/../../../load-test/${name}")
  }
  runner_config = { target_origin = var.target_base_url, result_bucket = local.bucket_name, region = var.region, prometheus_rw_url = var.prometheus_rw_url }
  bootstrap = templatefile("${path.module}/bootstrap.sh.tftpl", {
    files_json_gzip_b64 = base64gzip(jsonencode(local.runner_files))
    config_json_b64     = base64encode(jsonencode(local.runner_config))
    k6_sha256           = "39c3117b6af817592dcd0ce4242105c0a7af10948c2a425306f0be8f7a8a8ab1"
  })
}

data "aws_ssm_parameter" "ami" {
  count = var.runner_enabled ? 1 : 0
  name  = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

# This VPC has no connection to the application's VPC or its DB/EKS state.
resource "aws_vpc" "runner" {
  cidr_block           = "10.250.0.0/24"
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = { Name = local.name }
}
resource "aws_subnet" "runner" {
  vpc_id                  = aws_vpc.runner.id
  cidr_block              = "10.250.0.0/26"
  map_public_ip_on_launch = true
  tags                    = { Name = local.name }
}
resource "aws_internet_gateway" "runner" {
  vpc_id = aws_vpc.runner.id
}
resource "aws_route_table" "runner" {
  vpc_id = aws_vpc.runner.id
}
resource "aws_route" "internet" {
  route_table_id         = aws_route_table.runner.id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.runner.id
}
resource "aws_route_table_association" "runner" {
  subnet_id      = aws_subnet.runner.id
  route_table_id = aws_route_table.runner.id
}
resource "aws_security_group" "runner" {
  name_prefix = "${local.name}-"
  description = "SSM-managed k6; no inbound ports"
  vpc_id      = aws_vpc.runner.id
  ingress     = []
  # Egress is owned exclusively by the standalone rule below.
}
resource "aws_vpc_security_group_egress_rule" "https" {
  security_group_id = aws_security_group.runner.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_s3_bucket" "results" {
  bucket        = local.bucket_name
  force_destroy = false
}
resource "aws_s3_bucket_public_access_block" "results" {
  bucket                  = aws_s3_bucket.results.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}
resource "aws_s3_bucket_ownership_controls" "results" {
  bucket = aws_s3_bucket.results.id
  rule { object_ownership = "BucketOwnerEnforced" }
}
resource "aws_s3_bucket_server_side_encryption_configuration" "results" {
  bucket = aws_s3_bucket.results.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}
resource "aws_s3_bucket_lifecycle_configuration" "results" {
  bucket = aws_s3_bucket.results.id
  rule {
    id     = "expire-k6-runs-7-days"
    status = "Enabled"
    filter { prefix = "runs/" }
    expiration { days = 7 }
    abort_incomplete_multipart_upload { days_after_initiation = 1 }
  }
}
resource "aws_s3_bucket_policy" "tls" {
  bucket = aws_s3_bucket.results.id
  policy = jsonencode({ Version = "2012-10-17", Statement = [{
    Sid       = "RequireTLS", Effect = "Deny", Principal = "*", Action = "s3:*",
    Resource  = [aws_s3_bucket.results.arn, "${aws_s3_bucket.results.arn}/*"],
    Condition = { Bool = { "aws:SecureTransport" = "false" } }
  }] })
}

resource "aws_iam_role" "runner" {
  name               = local.name
  assume_role_policy = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Allow", Action = "sts:AssumeRole", Principal = { Service = "ec2.amazonaws.com" } }] })
}
resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.runner.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}
resource "aws_iam_role_policy" "results" {
  name = "k6-results-and-secret-boundary"
  role = aws_iam_role.runner.id
  policy = jsonencode({ Version = "2012-10-17", Statement = [
    { Effect = "Allow", Action = ["s3:PutObject", "s3:AbortMultipartUpload"], Resource = "${aws_s3_bucket.results.arn}/runs/*" },
    # Managed SSM Core includes GetParameter; the load generator must not read the project's retained credentials.
    { Effect = "Deny", Action = ["ssm:GetParameter", "ssm:GetParameters", "ssm:GetParametersByPath"], Resource = "*" },
    { Effect = "Deny", Action = ["secretsmanager:GetSecretValue"], Resource = "*" }
  ] })
}
resource "aws_iam_instance_profile" "runner" {
  name = local.name
  role = aws_iam_role.runner.name
}
resource "aws_instance" "runner" {
  count                       = var.runner_enabled ? 1 : 0
  ami                         = data.aws_ssm_parameter.ami[0].value
  instance_type               = var.instance_type
  subnet_id                   = aws_subnet.runner.id
  associate_public_ip_address = true
  vpc_security_group_ids      = [aws_security_group.runner.id]
  iam_instance_profile        = aws_iam_instance_profile.runner.name
  monitoring                  = var.detailed_monitoring
  user_data_base64            = base64gzip(local.bootstrap)
  user_data_replace_on_change = true
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }
  root_block_device {
    volume_type           = "gp3"
    volume_size           = 16
    encrypted             = true
    delete_on_termination = true
  }
  lifecycle {
    precondition {
      condition     = length(base64gzip(local.bootstrap)) <= 21844
      error_message = "Compressed EC2 user data exceeds its 16 KiB binary limit."
    }
  }
  tags       = { Name = local.name }
  depends_on = [aws_route.internet, aws_route_table_association.runner, aws_vpc_security_group_egress_rule.https, aws_iam_role_policy_attachment.ssm, aws_iam_role_policy.results]
}

# Creating this document does not send a command or start k6.
resource "aws_ssm_document" "run" {
  name          = "${local.name}-run"
  document_type = "Command"
  content = jsonencode({
    schemaVersion = "2.2", description = "Manually run the prepared k6 scenario; no credentials in parameters",
    parameters = {
      Mode        = { type = "String", default = "catalog", allowedValues = ["catalog", "login", "orders", "payment", "journey"] },
      Profile     = { type = "String", default = "smoke", allowedValues = ["smoke", "ramp"] },
      AllowWrites = { type = "String", default = "false", allowedValues = ["false", "true"] },
      MaxOrders   = { type = "String", default = "1", allowedPattern = "^([1-9]|10)$" },
      ProductIds  = { type = "String", default = "", allowedPattern = "^$|^([1-9]|[12][0-9]|30)(,([1-9]|[12][0-9]|30))*$" }
    },
    mainSteps = [{ action = "aws:runShellScript", name = "RunApprovedScenario", inputs = {
      timeoutSeconds = "1200", runCommand = [
        "set -eu", "test -f /var/lib/worker-ants-k6/ready",
        "if [ '{{ AllowWrites }}' = true ]; then sudo -u k6 env LOAD_PRODUCT_IDS='{{ ProductIds }}' LOAD_MAX_ORDERS='{{ MaxOrders }}' /opt/worker-ants-k6/run.sh '{{ Mode }}' '{{ Profile }}' --allow-writes; else sudo -u k6 env LOAD_PRODUCT_IDS='{{ ProductIds }}' /opt/worker-ants-k6/run.sh '{{ Mode }}' '{{ Profile }}'; fi"
      ]
    } }]
  })
}
