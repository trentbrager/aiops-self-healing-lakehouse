variable "name_prefix" {
  description = "Prefix for resource names."
  type        = string
}

variable "ingest_function_arn" {
  description = "Ingest Lambda ARN."
  type        = string
}

variable "stage_loader_function_arn" {
  description = "Stage loader Lambda ARN."
  type        = string
}

variable "cluster_arn" {
  description = "ECS cluster ARN for the dbt task."
  type        = string
}

variable "task_definition_family" {
  description = "dbt task definition family."
  type        = string
}

variable "container_name" {
  description = "dbt container name inside the task definition."
  type        = string
}

variable "task_role_arn" {
  description = "dbt task role ARN (passed to ECS)."
  type        = string
}

variable "execution_role_arn" {
  description = "dbt execution role ARN (passed to ECS)."
  type        = string
}

variable "subnet_ids" {
  description = "Subnets for the dbt task."
  type        = list(string)
}

variable "security_group_ids" {
  description = "Security groups for the dbt task."
  type        = list(string)
}

variable "event_bus_name" {
  description = "Observation Bus name."
  type        = string
}

variable "event_bus_arn" {
  description = "Observation Bus ARN."
  type        = string
}

variable "event_source" {
  description = "EventBridge source value for pipeline events."
  type        = string
}

variable "artifacts_bucket_name" {
  description = "Bucket holding dbt run artifacts."
  type        = string
}

variable "artifacts_bucket_arn" {
  description = "Artifacts bucket ARN."
  type        = string
}

variable "curated_bucket_arn" {
  description = "Curated bucket ARN (Elementary tables live here)."
  type        = string
}

variable "athena_workgroup_name" {
  description = "Athena workgroup name."
  type        = string
}

variable "athena_workgroup_arn" {
  description = "Athena workgroup ARN."
  type        = string
}

variable "athena_results_bucket_arn" {
  description = "Athena query results bucket ARN."
  type        = string
}

variable "elementary_database_name" {
  description = "Glue database holding Elementary tables."
  type        = string
}

variable "publish_results_source_dir" {
  description = "Path to the publish-results Lambda source directory."
  type        = string
}

variable "build_dir" {
  description = "Directory for generated deployment packages (git-ignored)."
  type        = string
}

variable "lambda_runtime" {
  description = "Python runtime for the publish-results Lambda."
  type        = string
  default     = "python3.12"
}

variable "schedule_expression" {
  description = "EventBridge Scheduler expression for the pipeline."
  type        = string
  default     = "cron(0 6 * * ? *)"
}

variable "schedule_timezone" {
  description = "IANA time zone for the schedule expression."
  type        = string
  default     = "America/Chicago"
}

variable "schedule_enabled" {
  description = "Turn the daily schedule on or off without destroying it."
  type        = bool
  default     = true
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention in days."
  type        = number
  default     = 30
}
