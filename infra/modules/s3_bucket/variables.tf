variable "bucket_name" {
  description = "Globally unique bucket name."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", var.bucket_name))
    error_message = "bucket_name must be a valid S3 bucket name (3-63 lowercase characters)."
  }
}

variable "versioning_enabled" {
  description = "Enable object versioning. Use for buckets that hold source-of-truth data such as raw landings."
  type        = bool
  default     = false
}

variable "force_destroy" {
  description = "Allow terraform destroy to delete a non-empty bucket. Keep false outside of sandbox teardown."
  type        = bool
  default     = false
}

variable "noncurrent_version_expiration_days" {
  description = "Days to keep noncurrent object versions before expiring them."
  type        = number
  default     = 30
}

variable "expiration_rules" {
  description = "Prefix-scoped expiration rules, for example temporary or query-result prefixes."
  type = list(object({
    id     = string
    prefix = string
    days   = number
  }))
  default = []
}

variable "tags" {
  description = "Extra tags for the bucket. Provider default_tags are applied automatically."
  type        = map(string)
  default     = {}
}
