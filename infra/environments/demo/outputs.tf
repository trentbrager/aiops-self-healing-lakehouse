output "bucket_names" {
  description = "S3 bucket names keyed by purpose."
  value       = { for k, b in module.buckets : k => b.bucket_name }
}

output "glue_databases" {
  description = "Glue database names keyed by layer."
  value       = module.data_catalog.database_names
}

output "athena_workgroup" {
  description = "Athena workgroup to select in the console (and in your local dbt profile)."
  value       = module.data_catalog.workgroup_name
}

output "codecommit_clone_url_http" {
  description = "HTTPS clone URL for CodeCommit."
  value       = module.cicd.repository_clone_url_http
}

output "codecommit_grc_url" {
  description = "git-remote-codecommit URL."
  value       = module.cicd.repository_grc_url
}

output "delivery_pipeline_name" {
  description = "CodePipeline name."
  value       = module.cicd.pipeline_name
}

output "state_machine_arn" {
  description = "Data pipeline state machine ARN (scripts/run_pipeline.sh uses it)."
  value       = module.orchestration.state_machine_arn
}

output "fault_parameter_name" {
  description = "SSM parameter for fault injection (scripts/inject_fault.sh uses it)."
  value       = module.ingestion.fault_parameter_name
}

output "ecr_repository_url" {
  description = "ECR repository for the dbt runner image."
  value       = module.dbt_runtime.ecr_repository_url
}

output "observation_bus_name" {
  description = "EventBridge bus that receives pipeline and anomaly events."
  value       = module.observability.event_bus_name
}

output "observation_log_group" {
  description = "CloudWatch log group with every Observation Bus event."
  value       = module.observability.observation_log_group_name
}

output "dbt_local_env" {
  description = "Environment variables for running dbt locally against this environment."
  value = {
    DBT_TARGET           = "aws"
    DBT_SCHEMA           = local.catalog_prefix
    DBT_ATHENA_WORKGROUP = module.data_catalog.workgroup_name
    DBT_S3_STAGING_DIR   = "s3://${module.buckets["athena-results"].bucket_name}/dbt/"
    DBT_S3_DATA_DIR      = "s3://${module.buckets["curated"].bucket_name}/"
    DBT_STAGE_DATABASE   = module.data_catalog.database_names["stage"]
    AWS_REGION           = var.aws_region
  }
}

output "agents_state_machine_arn" {
  description = "ARN of the aiops-agents state machine."
  value       = module.aiops_agents.state_machine_arn
}

output "agent_function_names" {
  description = "Agent Lambda function names keyed by agent."
  value       = module.aiops_agents.function_names
}
