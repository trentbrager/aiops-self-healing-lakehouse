variable "name_prefix" {
  description = "Prefix for resource names."
  type        = string
}

variable "agents_source_dir" {
  description = "Path to src/lambdas/agents (packaged once, deployed as one function per agent)."
  type        = string
}

variable "build_dir" {
  description = "Directory for built Lambda zips."
  type        = string
}

variable "lambda_runtime" {
  description = "Python runtime for the agent Lambdas."
  type        = string
  default     = "python3.12"
}

variable "bedrock_inference_profile_id" {
  description = "Bedrock inference profile the agents call (for example us.anthropic.claude-sonnet-4-6)."
  type        = string
}

variable "detection_threshold" {
  description = "Detection agent confidence needed to continue to RCA (AutonomETL paper: 0.75)."
  type        = number
  default     = 0.75

  validation {
    condition     = var.detection_threshold >= 0 && var.detection_threshold <= 1
    error_message = "detection_threshold must be between 0 and 1."
  }
}

variable "rca_threshold" {
  description = "RCA top-cause confidence needed to open a PR (AutonomETL paper: 0.65)."
  type        = number
  default     = 0.65

  validation {
    condition     = var.rca_threshold >= 0 && var.rca_threshold <= 1
    error_message = "rca_threshold must be between 0 and 1."
  }
}

variable "agents_enabled" {
  description = "When false, the Observation Bus rule that starts the agents is disabled."
  type        = bool
  default     = true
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
  description = "EventBridge source value for pipeline and agent events."
  type        = string
}

variable "alerts_topic_arn" {
  description = "SNS topic for human notifications."
  type        = string
}

variable "artifacts_bucket_name" {
  description = "Bucket holding dbt-runs/<run_id>/anomalies.json."
  type        = string
}

variable "artifacts_bucket_arn" {
  description = "Artifacts bucket ARN."
  type        = string
}

variable "stage_bucket_arn" {
  description = "Stage bucket ARN (Bronze views read Stage tables)."
  type        = string
}

variable "curated_bucket_arn" {
  description = "Curated bucket ARN (Bronze, Silver, Elementary tables)."
  type        = string
}

variable "athena_results_bucket_arn" {
  description = "Athena query results bucket ARN."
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

variable "database_names" {
  description = "Glue database names keyed by layer (needs stage, bronze, silver, elementary)."
  type        = map(string)
}

variable "stage_tables" {
  description = "Stage tables whose column lists the agents see."
  type        = list(string)
  default     = ["nws_hourly_forecast", "air_quality_hourly", "ingestion_audit"]
}

variable "repository_name" {
  description = "CodeCommit repository the agents read and open pull requests in."
  type        = string
}

variable "repository_arn" {
  description = "CodeCommit repository ARN."
  type        = string
}

variable "branch" {
  description = "Branch agent pull requests target."
  type        = string
  default     = "main"
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention in days."
  type        = number
  default     = 30
}
