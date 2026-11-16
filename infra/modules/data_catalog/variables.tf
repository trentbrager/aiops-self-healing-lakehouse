variable "database_prefix" {
  description = "Prefix for Glue database names. Databases are named <prefix>_<key>. Underscores only (Athena-friendly)."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9_]*$", var.database_prefix))
    error_message = "database_prefix must be lowercase letters, digits, and underscores."
  }
}

variable "databases" {
  description = "Glue databases to create, keyed by layer name, with the bucket that holds the layer's data."
  type = map(object({
    description = string
    bucket_name = string
  }))
}

variable "workgroup_name" {
  description = "Athena workgroup name."
  type        = string
}

variable "query_results_bucket_name" {
  description = "Bucket for Athena query results."
  type        = string
}

variable "bytes_scanned_cutoff_per_query" {
  description = "Per-query scan limit in bytes. A cost guardrail for a personal account."
  type        = number
  default     = 10737418240 # 10 GiB
}
