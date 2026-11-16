variable "aws_region" {
  description = "AWS region for the Terraform state bucket."
  type        = string
  default     = "us-east-1"
}

variable "project" {
  description = "Project tag value applied to every bootstrap resource."
  type        = string
  default     = "aiops-self-healing-lakehouse"
}

variable "name_prefix" {
  description = "Short prefix used in resource names. Must match the prefix used by the environment stacks."
  type        = string
  default     = "aiops"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,14}$", var.name_prefix))
    error_message = "name_prefix must be 2-15 characters: lowercase letters, digits, and hyphens, starting with a letter."
  }
}
