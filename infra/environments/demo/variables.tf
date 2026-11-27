# ---------------------------------------------------------------------------
# Identity and placement
# ---------------------------------------------------------------------------
variable "aws_region" {
  description = "AWS region for every resource in this environment."
  type        = string
  default     = "us-east-1"
}

variable "project" {
  description = "Project tag value."
  type        = string
  default     = "aiops-self-healing-lakehouse"
}

variable "environment" {
  description = "Environment name (single environment for this project)."
  type        = string
  default     = "demo"
}

variable "name_prefix" {
  description = "Short prefix for resource names. Must match infra/bootstrap."
  type        = string
  default     = "aiops"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,14}$", var.name_prefix))
    error_message = "name_prefix must be 2-15 characters: lowercase letters, digits, and hyphens, starting with a letter."
  }
}

variable "owner" {
  description = "Owner tag value (a name or team, not an email)."
  type        = string
}

# ---------------------------------------------------------------------------
# Values kept out of git (set in personal.auto.tfvars locally; the pipeline
# reads them from SSM SecureString parameters)
# ---------------------------------------------------------------------------
variable "alert_email" {
  description = "Email for anomaly, approval, and budget notifications."
  type        = string
}

variable "nws_contact_email" {
  description = "Contact email for the NWS API User-Agent header."
  type        = string
}

# ---------------------------------------------------------------------------
# Data sources
# ---------------------------------------------------------------------------
variable "locations" {
  description = "Locations ingested from NWS and Open-Meteo."
  type = list(object({
    id        = string
    name      = string
    latitude  = number
    longitude = number
  }))
}

variable "ingest_retry_policy" {
  description = "HTTP retry policy for the ingest Lambda (exponential backoff with jitter)."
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
}

# ---------------------------------------------------------------------------
# Orchestration and cost
# ---------------------------------------------------------------------------
variable "schedule_expression" {
  description = "When the daily pipeline runs."
  type        = string
  default     = "cron(0 6 * * ? *)"
}

variable "schedule_timezone" {
  description = "Time zone for schedule_expression."
  type        = string
  default     = "America/Chicago"
}

variable "schedule_enabled" {
  description = "Enable the daily schedule."
  type        = bool
  default     = true
}

variable "monthly_budget_usd" {
  description = "Monthly cost budget in USD."
  type        = number
  default     = 25
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention in days for every log group."
  type        = number
  default     = 30
}

variable "allow_destroy_with_data" {
  description = "Let terraform destroy remove non-empty buckets and the ECR repository. Set true only when tearing the project down."
  type        = bool
  default     = false
}

# ---------------------------------------------------------------------------
# CI/CD
# ---------------------------------------------------------------------------
variable "repository_name" {
  description = "CodeCommit repository name."
  type        = string
  default     = "aiops-self-healing-lakehouse"
}

variable "terraform_state_bucket_name" {
  description = "State bucket from infra/bootstrap (the pipeline needs it for terraform init)."
  type        = string
}

variable "terraform_state_key" {
  description = "State key for this root module. Must match backend.hcl."
  type        = string
  default     = "aiops/demo/terraform.tfstate"
}

variable "terraform_version" {
  description = "Terraform version CodeBuild installs."
  type        = string
  default     = "1.16.5"
}

variable "bedrock_inference_profile_id" {
  description = "Bedrock inference profile for the AI code review and the AIOps agents. us.anthropic.claude-sonnet-4-6 was confirmed callable on 2026-11-27."
  type        = string
  default     = "us.anthropic.claude-sonnet-4-6"
}

variable "agent_detection_threshold" {
  description = "Detection agent confidence needed to continue to RCA (AutonomETL paper: 0.75)."
  type        = number
  default     = 0.75
}

variable "agent_rca_threshold" {
  description = "RCA top-cause confidence needed to open a pull request (AutonomETL paper: 0.65)."
  type        = number
  default     = 0.65
}

variable "agents_enabled" {
  description = "Set to false to stop the AIOps agents from starting after pipeline runs."
  type        = bool
  default     = true
}
