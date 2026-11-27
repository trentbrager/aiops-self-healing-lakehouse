variable "name_prefix" {
  description = "Prefix for resource names."
  type        = string
}

variable "repository_name" {
  description = "CodeCommit repository name."
  type        = string
}

variable "branch" {
  description = "Branch that triggers the delivery pipeline."
  type        = string
  default     = "main"
}

variable "artifacts_bucket_name" {
  description = "Bucket for CodePipeline artifacts (stored under <pipeline name>/)."
  type        = string
}

variable "artifacts_bucket_arn" {
  description = "Artifacts bucket ARN."
  type        = string
}

variable "terraform_version" {
  description = "Terraform CLI version installed in CodeBuild. Keep in step with local development."
  type        = string
  default     = "1.16.5"
}

variable "terraform_working_dir" {
  description = "Root module directory the pipeline plans and applies."
  type        = string
  default     = "infra/environments/demo"
}

variable "terraform_state_bucket_name" {
  description = "Remote state bucket created by infra/bootstrap."
  type        = string
}

variable "terraform_state_key" {
  description = "State object key for the environment root module."
  type        = string
}

variable "pipeline_tf_vars" {
  description = "Terraform variables the pipeline needs that stay out of git (for example emails). Stored as SecureString parameters and exposed to CodeBuild as TF_VAR_<key>."
  type        = map(string)
}

variable "ecr_repository_url" {
  description = "ECR repository URL for the dbt runner image."
  type        = string
}

variable "ecr_repository_arn" {
  description = "ECR repository ARN."
  type        = string
}

variable "image_tag_parameter_name" {
  description = "SSM parameter the Build stage writes the deployed image tag to."
  type        = string
}

variable "image_tag_parameter_arn" {
  description = "ARN of the image tag SSM parameter."
  type        = string
}

variable "state_machine_arn" {
  description = "Data pipeline state machine ARN."
  type        = string
}

variable "state_machine_name" {
  description = "Data pipeline state machine name."
  type        = string
}

variable "alerts_topic_arn" {
  description = "SNS topic for manual approval notifications."
  type        = string
}

variable "codebuild_image" {
  description = "CodeBuild managed image."
  type        = string
  default     = "aws/codebuild/standard:7.0"
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention in days."
  type        = number
  default     = 30
}

variable "bedrock_inference_profile_id" {
  description = "Bedrock inference profile the AI code review calls (for example us.anthropic.claude-sonnet-4-6)."
  type        = string
}
