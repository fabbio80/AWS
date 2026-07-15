output "vpc_id" {
  description = "ID of the VPC."
  value       = aws_vpc.this.id
}

output "app_subnet_ids" {
  description = "Private application subnet IDs."
  value       = aws_subnet.app[*].id
}

output "data_subnet_ids" {
  description = "Private data subnet IDs."
  value       = aws_subnet.data[*].id
}

output "alb_dns_name" {
  description = "Internal ALB DNS name (resolvable/reachable only inside the VPC)."
  value       = aws_lb.app.dns_name
}

output "asg_name" {
  description = "Auto Scaling Group name."
  value       = aws_autoscaling_group.app.name
}

output "rds_primary_endpoint" {
  description = "RDS primary (writer) endpoint."
  value       = aws_db_instance.primary.address
}

output "rds_replica_endpoint" {
  description = "RDS read replica (reader) endpoint."
  value       = aws_db_instance.replica.address
}

output "db_secret_arn" {
  description = "Secrets Manager ARN holding the RDS credentials."
  value       = aws_secretsmanager_secret.db.arn
}

output "dashboard_url" {
  description = "CloudWatch dashboard URL."
  value       = "https://${var.region}.console.aws.amazon.com/cloudwatch/home?region=${var.region}#dashboards/dashboard/${aws_cloudwatch_dashboard.main.dashboard_name}"
}

output "devops_agent_sns_topic_arn" {
  description = "SNS topic feeding the DevOps Agent trigger Lambda (null when disabled)."
  value       = var.enable_devops_agent_trigger ? aws_sns_topic.devops_agent[0].arn : null
}

output "app_log_group" {
  description = "CloudWatch log group receiving httpd application logs."
  value       = aws_cloudwatch_log_group.app.name
}

output "opensearch_endpoint" {
  description = "OpenSearch VPC domain endpoint (reachable only inside the VPC)."
  value       = aws_opensearch_domain.logs.endpoint
}

output "opensearch_dashboards_url" {
  description = "OpenSearch Dashboards URL (reachable only inside the VPC)."
  value       = "https://${aws_opensearch_domain.logs.endpoint}/_dashboards/"
}

output "eu_agent_space_id" {
  description = "ID of the eu-west-1 DevOps Agent space (null when disabled)."
  value       = var.enable_local_agent_space ? awscc_devopsagent_agent_space.eu[0].id : null
}

output "eu_agent_space_arn" {
  description = "ARN of the eu-west-1 DevOps Agent space (null when disabled)."
  value       = var.enable_local_agent_space ? awscc_devopsagent_agent_space.eu[0].arn : null
}
