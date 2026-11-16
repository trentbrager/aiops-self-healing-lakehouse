data "aws_caller_identity" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id

  tags = {
    Project     = var.project
    Environment = var.environment
    Owner       = var.owner
    ManagedBy   = "terraform"
    Repository  = var.repository_name
  }

  # Glue/Athena names cannot contain hyphens.
  catalog_prefix = replace(var.name_prefix, "-", "_")

  lambda_src_dir = "${path.root}/../../../src/lambdas"
  build_dir      = "${path.root}/.build"

  # Buckets, keyed by purpose. Names include the account and region so they
  # are globally unique and obviously scoped.
  buckets = {
    raw = {
      versioning = true
      expiration = []
    }
    stage = {
      versioning = false
      expiration = [{ id = "expire-loader-temp", prefix = "_tmp/", days = 1 }]
    }
    curated = {
      versioning = false
      expiration = []
    }
    athena-results = {
      versioning = false
      expiration = [{ id = "expire-query-results", prefix = "", days = 7 }]
    }
    artifacts = {
      versioning = true
      expiration = [
        { id = "expire-dbt-run-artifacts", prefix = "dbt-runs/", days = 90 },
        { id = "expire-pipeline-artifacts", prefix = "${var.name_prefix}-delivery/", days = 30 },
      ]
    }
  }
}
