output "vpc_id" {
  description = "VPC ID."
  value       = aws_vpc.this.id
}

output "public_subnet_ids" {
  description = "Public subnet IDs for Fargate tasks."
  value       = aws_subnet.public[*].id
}

output "task_security_group_id" {
  description = "Security group for dbt Fargate tasks."
  value       = aws_security_group.tasks.id
}
