# One small EC2 server running Prometheus and Grafana for a FinApp environment.
# Grafana (port 3000) is open only to allowed_cidrs. Prometheus has no login, so it
# listens on localhost only and is used through Grafana.
# Prometheus finds the FinApp pods through the EKS API and scrapes their pod IPs directly.

data "aws_region" "current" {}

data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

locals {
  name = "${var.name}-monitoring"

  # Pod ports Prometheus may reach on the EKS nodes
  scrape_ports = {
    finapp-api         = 9102
    kube-state-metrics = 8080
    node-exporter      = 9100
  }

  # Reuse the alert rules and dashboard already kept for the in-cluster stack
  k8s_docs   = [for d in split("\n---\n", file("${path.module}/../../../k8s/monitoring/finapp-monitoring.yaml")) : yamldecode(d)]
  rules      = yamlencode(one([for d in local.k8s_docs : d.spec if d.kind == "PrometheusRule"]))
  dashboard  = one([for d in local.k8s_docs : d.data["finapp.json"] if d.kind == "ConfigMap"])
  prometheus = templatefile("${path.module}/prometheus.yml.tftpl", { api_server = var.cluster_endpoint })

  user_data = templatefile("${path.module}/userdata.sh.tftpl", {
    region             = data.aws_region.current.region
    cluster_name       = var.cluster_name
    cluster_ca         = var.cluster_ca
    password_parameter = aws_ssm_parameter.grafana.name
    prometheus_image   = var.prometheus_image
    grafana_image      = var.grafana_image
    retention          = var.retention
    prometheus_b64     = base64encode(local.prometheus)
    rules_b64          = base64encode(local.rules)
    dashboard_b64      = base64encode(local.dashboard)
  })
}

# ---------- Network ----------

resource "aws_security_group" "monitoring" {
  name        = local.name
  description = "Prometheus and Grafana server: no inbound" # changing this text would replace the group
  vpc_id      = var.vpc_id
}

resource "aws_vpc_security_group_ingress_rule" "grafana" {
  for_each          = toset(var.allowed_cidrs)
  security_group_id = aws_security_group.monitoring.id
  description       = "Grafana UI"
  ip_protocol       = "tcp"
  from_port         = 3000
  to_port           = 3000
  cidr_ipv4         = each.value
}

resource "aws_vpc_security_group_egress_rule" "all" {
  security_group_id = aws_security_group.monitoring.id
  description       = "All outbound (pods, EKS API, Session Manager, image downloads)"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_ingress_rule" "scrape" {
  for_each                     = local.scrape_ports
  security_group_id            = var.node_security_group_id
  description                  = "Prometheus scrape: ${each.key}"
  ip_protocol                  = "tcp"
  from_port                    = each.value
  to_port                      = each.value
  referenced_security_group_id = aws_security_group.monitoring.id
}

resource "aws_vpc_security_group_ingress_rule" "eks_api" {
  security_group_id            = var.cluster_security_group_id
  description                  = "Pod discovery from the monitoring server"
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  referenced_security_group_id = aws_security_group.monitoring.id
}

# ---------- Access: Session Manager, plus read-only Kubernetes access ----------

resource "aws_iam_role" "monitoring" {
  name = local.name
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

# Also grants ssm:GetParameter, which the server uses to read the Grafana password
resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.monitoring.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "monitoring" {
  name = local.name
  role = aws_iam_role.monitoring.name
}

resource "aws_eks_access_entry" "monitoring" {
  cluster_name  = var.cluster_name
  principal_arn = aws_iam_role.monitoring.arn
}

# View only, in two namespaces; this policy does not allow reading Kubernetes secrets
resource "aws_eks_access_policy_association" "monitoring" {
  cluster_name  = var.cluster_name
  principal_arn = aws_eks_access_entry.monitoring.principal_arn
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSViewPolicy"
  access_scope {
    type       = "namespace"
    namespaces = ["finapp", "monitoring"]
  }
}

# ---------- Grafana admin password ----------

resource "random_password" "grafana" {
  length  = 24
  special = false
  keepers = { version = "2" } # change this to generate a new password (rebuild the server too)
}

resource "aws_ssm_parameter" "grafana" {
  name  = "/${var.name}/grafana-admin-password"
  type  = "SecureString"
  value = random_password.grafana.result
}

# ---------- Server ----------

resource "aws_instance" "monitoring" {
  ami                         = data.aws_ssm_parameter.al2023.insecure_value
  instance_type               = var.instance_type
  subnet_id                   = var.subnet_id
  associate_public_ip_address = true
  vpc_security_group_ids      = [aws_security_group.monitoring.id]
  iam_instance_profile        = aws_iam_instance_profile.monitoring.name
  user_data_base64            = base64gzip(local.user_data)
  user_data_replace_on_change = true # a config change rebuilds the server

  # Never pay for CPU above the baseline
  credit_specification {
    cpu_credits = "standard"
  }

  metadata_options {
    http_tokens = "required"
  }

  root_block_device {
    volume_size = 20
    volume_type = "gp3"
    encrypted   = true
  }

  tags = { Name = local.name }

  lifecycle {
    ignore_changes = [ami]
  }

  depends_on = [
    aws_iam_role_policy_attachment.ssm,
    aws_eks_access_policy_association.monitoring,
    aws_vpc_security_group_egress_rule.all,
  ]
}
