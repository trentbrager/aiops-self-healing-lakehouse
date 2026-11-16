variable "name_prefix" {
  description = "Prefix for resource names."
  type        = string
}

variable "raw_bucket_name" {
  description = "Raw landing bucket name."
  type        = string
}

variable "raw_bucket_arn" {
  description = "Raw landing bucket ARN."
  type        = string
}

variable "stage_bucket_name" {
  description = "Stage (Iceberg) bucket name."
  type        = string
}

variable "stage_bucket_arn" {
  description = "Stage (Iceberg) bucket ARN."
  type        = string
}

variable "athena_results_bucket_arn" {
  description = "Athena query results bucket ARN."
  type        = string
}

variable "athena_workgroup_name" {
  description = "Athena workgroup used by the stage loader."
  type        = string
}

variable "athena_workgroup_arn" {
  description = "Athena workgroup ARN."
  type        = string
}

variable "stage_database_name" {
  description = "Glue database that holds Stage Iceberg tables."
  type        = string
}

variable "locations" {
  description = "Locations to ingest. id is a stable snake_case key used in data."
  type = list(object({
    id        = string
    name      = string
    latitude  = number
    longitude = number
  }))

  validation {
    condition     = length(var.locations) > 0 && alltrue([for l in var.locations : can(regex("^[a-z][a-z0-9_]*$", l.id))])
    error_message = "Provide at least one location; each id must be snake_case."
  }
}

variable "nws_contact_email" {
  description = "Contact email sent in the NWS User-Agent header, as NWS requests."
  type        = string
}

variable "retry_policy" {
  description = "HTTP retry policy: exponential backoff with jitter (AutonomETL Eq. 3). Remediation can tune these values."
  type = object({
    max_attempts            = number
    base_delay_seconds      = number
    max_delay_seconds       = number
    jitter_seconds          = number
    request_timeout_seconds = number
  })
  default = {
    max_attempts            = 4
    base_delay_seconds      = 1
    max_delay_seconds       = 20
    jitter_seconds          = 1
    request_timeout_seconds = 15
  }

  validation {
    condition     = var.retry_policy.max_attempts >= 1 && var.retry_policy.max_attempts <= 8
    error_message = "retry_policy.max_attempts must be between 1 and 8."
  }
}

variable "air_quality_past_days" {
  description = "Days of history requested from Open-Meteo on each scheduled run. 1 re-fetches yesterday so late corrections land."
  type        = number
  default     = 1
}

variable "aws_sdk_pandas_version" {
  description = "Version of the AWS-managed AWS SDK for pandas Lambda layer."
  type        = string
  default     = "3.18.0"
}

variable "lambda_runtime" {
  description = "Python runtime for both Lambdas. Must have a matching AWS SDK for pandas layer."
  type        = string
  default     = "python3.12"
}

variable "ingest_source_dir" {
  description = "Path to the ingest Lambda source directory."
  type        = string
}

variable "stage_loader_source_dir" {
  description = "Path to the stage loader Lambda source directory."
  type        = string
}

variable "build_dir" {
  description = "Directory for generated deployment packages (git-ignored)."
  type        = string
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention in days."
  type        = number
  default     = 30
}
