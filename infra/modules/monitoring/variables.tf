variable "name" {
  description = "Environment name, e.g. finapp-dev"
  type        = string
}

variable "vpc_id" { type = string }

variable "subnet_id" {
  description = "Public subnet"
  type        = string
}

variable "allowed_cidrs" {
  description = "Public IPs that may open Grafana"
  type        = list(string)

  validation {
    condition     = alltrue([for c in var.allowed_cidrs : can(cidrhost(c, 0)) && !endswith(c, "/0")])
    error_message = "Use specific addresses such as 198.51.100.7/32, never 0.0.0.0/0."
  }
}

variable "cluster_name" { type = string }
variable "cluster_endpoint" { type = string }

variable "cluster_ca" {
  description = "Cluster CA certificate, base64"
  type        = string
}

variable "cluster_security_group_id" { type = string }
variable "node_security_group_id" { type = string }

variable "instance_type" {
  description = "Free tier eligible x86 types only"
  type        = string
  default     = "t3.small"

  validation {
    condition     = contains(["t3.micro", "t3.small"], var.instance_type)
    error_message = "Use t3.micro or t3.small to stay on a free tier eligible type."
  }
}

variable "prometheus_image" {
  type    = string
  default = "prom/prometheus:v3.5.0"
}

variable "grafana_image" {
  type    = string
  default = "grafana/grafana:12.4.3"
}

variable "retention" {
  type    = string
  default = "7d"
}
