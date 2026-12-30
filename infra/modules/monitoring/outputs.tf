output "instance_id" { value = aws_instance.monitoring.id }
output "private_ip" { value = aws_instance.monitoring.private_ip }
output "password_parameter" { value = aws_ssm_parameter.grafana.name }
output "grafana_url" { value = "http://${aws_instance.monitoring.public_ip}:3000" }
