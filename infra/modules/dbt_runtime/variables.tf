variable "name_prefix" {
  description = "Prefix for resource names."
  type        = string
}

variable "dbt_schema" {
  description = "dbt target schema. Custom schemas become <dbt_schema>_<layer> (dbt default behavior), for example aiops_bronze."
  type        = string
}

variable "stage_database_name" {
  description = "Glue database holding Stage Iceberg tables (dbt sources)."
  type        = string
}

variable "glue_database_prefix" {
  description = "Prefix of the Glue databases dbt reads from or writes to (for example aiops matches aiops_stage, aiops_bronze)."
  type        = string
}

variable "athena_workgroup_name" {
  description = "Athena workgroup for dbt."
  type        = string
}

variable "athena_workgroup_arn" {
  description = "Athena workgroup ARN."
  type        = string
}

variable "stage_bucket_arn" {
  description = "Stage bucket ARN (read only for dbt)."
  type        = string
}

variable "curated_bucket_name" {
  description = "Bucket for dbt-managed tables (Bronze, Silver, Gold, Elementary)."
  type        = string
}

variable "curated_bucket_arn" {
  description = "Curated bucket ARN."
  type        = string
}

variable "athena_results_bucket_name" {
  description = "Athena query results bucket name."
  type        = string
}

variable "athena_results_bucket_arn" {
  description = "Athena query results bucket ARN."
  type        = string
}

variable "artifacts_bucket_name" {
  description = "Bucket for dbt run artifacts (run_results.json, manifest.json, Elementary report)."
  type        = string
}

variable "artifacts_bucket_arn" {
  description = "Artifacts bucket ARN."
  type        = string
}

variable "task_cpu" {
  description = "Fargate task CPU units."
  type        = number
  default     = 1024
}

variable "task_memory" {
  description = "Fargate task memory (MiB)."
  type        = number
  default     = 2048
}

variable "container_insights" {
  description = "Enable ECS Container Insights (adds CloudWatch cost)."
  type        = bool
  default     = false
}

variable "ecr_force_delete" {
  description = "Allow destroying the ECR repository while it still holds images."
  type        = bool
  default     = false
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention in days."
  type        = number
  default     = 30
}
