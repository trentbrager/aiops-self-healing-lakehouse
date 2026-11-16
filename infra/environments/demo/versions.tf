terraform {
  required_version = ">= 1.10.0, < 2.0.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.7"
    }
  }

  # Partial backend configuration. Values come from backend.hcl locally
  # (terraform init -backend-config=backend.hcl) and from -backend-config
  # flags in CodeBuild. use_lockfile enables S3-native state locking.
  backend "s3" {}
}
