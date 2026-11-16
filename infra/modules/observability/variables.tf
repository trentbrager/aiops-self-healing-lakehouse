variable "name_prefix" {
  description = "Prefix for resource names."
  type        = string
}

variable "alert_email" {
  description = "Email address subscribed to the alerts topic. AWS sends a confirmation email that must be accepted."
  type        = string

  validation {
    condition     = can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", var.alert_email))
    error_message = "alert_email must be a valid email address."
  }
}

variable "event_source" {
  description = "EventBridge source value used by pipeline events."
  type        = string
  default     = "aiops.pipeline"
}

variable "monthly_budget_usd" {
  description = "Monthly AWS cost budget in USD. Alerts at 80% actual and 100% forecasted."
  type        = number
  default     = 25

  validation {
    condition     = var.monthly_budget_usd > 0
    error_message = "monthly_budget_usd must be positive."
  }
}

variable "event_archive_retention_days" {
  description = "Days to keep archived Observation Bus events for replay."
  type        = number
  default     = 60
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention in days."
  type        = number
  default     = 30
}
