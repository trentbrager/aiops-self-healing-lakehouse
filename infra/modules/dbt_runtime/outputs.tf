output "cluster_arn" {
  description = "ECS cluster ARN."
  value       = aws_ecs_cluster.this.arn
}

output "cluster_name" {
  description = "ECS cluster name."
  value       = aws_ecs_cluster.this.name
}

output "task_definition_family" {
  description = "Task definition family. Running by family uses the latest ACTIVE revision."
  value       = aws_ecs_task_definition.dbt.family
}

output "task_definition_arn" {
  description = "Current task definition revision ARN."
  value       = aws_ecs_task_definition.dbt.arn
}

output "container_name" {
  description = "Name of the dbt container in the task definition."
  value       = local.container_name
}

output "task_role_arn" {
  description = "Task role ARN."
  value       = aws_iam_role.task.arn
}

output "execution_role_arn" {
  description = "Execution role ARN."
  value       = aws_iam_role.execution.arn
}

output "ecr_repository_url" {
  description = "ECR repository URL for the dbt runner image."
  value       = aws_ecr_repository.dbt.repository_url
}

output "ecr_repository_arn" {
  description = "ECR repository ARN."
  value       = aws_ecr_repository.dbt.arn
}

output "image_tag_parameter_name" {
  description = "SSM parameter holding the deployed image tag."
  value       = aws_ssm_parameter.image_tag.name
}

output "image_tag_parameter_arn" {
  description = "SSM parameter ARN holding the deployed image tag."
  value       = aws_ssm_parameter.image_tag.arn
}
