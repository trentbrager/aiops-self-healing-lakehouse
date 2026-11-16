data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  region     = data.aws_region.current.region

  ingest_function_name       = "${var.name_prefix}-ingest"
  stage_loader_function_name = "${var.name_prefix}-stage-loader"

  glue_catalog_arn  = "arn:aws:glue:${local.region}:${local.account_id}:catalog"
  stage_db_arn      = "arn:aws:glue:${local.region}:${local.account_id}:database/${var.stage_database_name}"
  stage_tables_arn  = "arn:aws:glue:${local.region}:${local.account_id}:table/${var.stage_database_name}/*"
  nws_user_agent    = "(${var.name_prefix}-self-healing-lakehouse, ${var.nws_contact_email})"
  default_fault_cfg = { mode = "none", source = "all", null_fraction = 0.7 }
}

data "aws_iam_policy_document" "lambda_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

# ---------------------------------------------------------------------------
# Fault injection switch (demo control)
# ---------------------------------------------------------------------------
# Terraform creates the parameter with a safe default. The demo scripts flip
# it at runtime, so Terraform ignores later value changes. This is runtime
# state, not configuration drift.
resource "aws_ssm_parameter" "fault_injection" {
  name        = "/${var.name_prefix}/ingest/fault-injection"
  description = "Fault injection config for the ingest Lambda: mode none|schema_drift|null_spike|api_timeout"
  type        = "String"
  value       = jsonencode(local.default_fault_cfg)

  lifecycle {
    ignore_changes = [value]
  }
}

# ---------------------------------------------------------------------------
# Ingest Lambda (NWS + Open-Meteo Air Quality -> raw bucket)
# ---------------------------------------------------------------------------
data "archive_file" "ingest" {
  type        = "zip"
  source_dir  = var.ingest_source_dir
  output_path = "${var.build_dir}/ingest.zip"
  excludes    = ["__pycache__", "**/__pycache__/**", "**/*.pyc"]
}

resource "aws_cloudwatch_log_group" "ingest" {
  name              = "/aws/lambda/${local.ingest_function_name}"
  retention_in_days = var.log_retention_days
}

resource "aws_iam_role" "ingest" {
  name               = "${var.name_prefix}-ingest-lambda"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
}

data "aws_iam_policy_document" "ingest" {
  statement {
    sid       = "WriteLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.ingest.arn}:*"]
  }

  statement {
    sid       = "WriteRawLandings"
    actions   = ["s3:PutObject"]
    resources = ["${var.raw_bucket_arn}/*"]
  }

  statement {
    sid       = "ReadFaultSwitch"
    actions   = ["ssm:GetParameter"]
    resources = [aws_ssm_parameter.fault_injection.arn]
  }
}

resource "aws_iam_role_policy" "ingest" {
  name   = "ingest-least-privilege"
  role   = aws_iam_role.ingest.id
  policy = data.aws_iam_policy_document.ingest.json
}

resource "aws_lambda_function" "ingest" {
  function_name    = local.ingest_function_name
  description      = "Pull NWS hourly forecasts and Open-Meteo air quality into the raw bucket"
  role             = aws_iam_role.ingest.arn
  runtime          = var.lambda_runtime
  handler          = "handler.lambda_handler"
  filename         = data.archive_file.ingest.output_path
  source_code_hash = data.archive_file.ingest.output_base64sha256
  timeout          = 600
  memory_size      = 256
  architectures    = ["x86_64"]

  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.ingest.name
  }

  environment {
    variables = {
      RAW_BUCKET                = var.raw_bucket_name
      LOCATIONS_JSON            = jsonencode(var.locations)
      NWS_USER_AGENT            = local.nws_user_agent
      FAULT_PARAMETER_NAME      = aws_ssm_parameter.fault_injection.name
      RETRY_MAX_ATTEMPTS        = tostring(var.retry_policy.max_attempts)
      RETRY_BASE_DELAY_SECONDS  = tostring(var.retry_policy.base_delay_seconds)
      RETRY_MAX_DELAY_SECONDS   = tostring(var.retry_policy.max_delay_seconds)
      RETRY_JITTER_SECONDS      = tostring(var.retry_policy.jitter_seconds)
      HTTP_TIMEOUT_SECONDS      = tostring(var.retry_policy.request_timeout_seconds)
      AIR_QUALITY_PAST_DAYS     = tostring(var.air_quality_past_days)
      AIR_QUALITY_FORECAST_DAYS = "1"
    }
  }

  depends_on = [aws_iam_role_policy.ingest]
}

# ---------------------------------------------------------------------------
# Stage loader Lambda (raw JSON -> Iceberg tables in the Stage database)
# ---------------------------------------------------------------------------
# Uses the AWS-managed "AWS SDK for pandas" layer (pandas, pyarrow,
# awswrangler). The ARN is resolved from the public SSM parameter that AWS
# publishes for each layer version, so no account-specific ARN is hardcoded.
data "aws_ssm_parameter" "sdk_pandas_layer" {
  name = "/aws/service/aws-sdk-pandas/${var.aws_sdk_pandas_version}/py${trimprefix(var.lambda_runtime, "python")}/x86_64/layer-arn"
}

data "archive_file" "stage_loader" {
  type        = "zip"
  source_dir  = var.stage_loader_source_dir
  output_path = "${var.build_dir}/stage_loader.zip"
  excludes    = ["__pycache__", "**/__pycache__/**", "**/*.pyc"]
}

resource "aws_cloudwatch_log_group" "stage_loader" {
  name              = "/aws/lambda/${local.stage_loader_function_name}"
  retention_in_days = var.log_retention_days
}

resource "aws_iam_role" "stage_loader" {
  name               = "${var.name_prefix}-stage-loader-lambda"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
}

data "aws_iam_policy_document" "stage_loader" {
  statement {
    sid       = "WriteLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.stage_loader.arn}:*"]
  }

  statement {
    sid       = "ReadRawLandings"
    actions   = ["s3:GetObject", "s3:ListBucket"]
    resources = [var.raw_bucket_arn, "${var.raw_bucket_arn}/*"]
  }

  statement {
    sid = "ReadWriteStageAndQueryResults"
    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:DeleteObject",
      "s3:ListBucket",
      "s3:GetBucketLocation",
      "s3:AbortMultipartUpload",
      "s3:ListMultipartUploadParts",
    ]
    resources = [
      var.stage_bucket_arn,
      "${var.stage_bucket_arn}/*",
      var.athena_results_bucket_arn,
      "${var.athena_results_bucket_arn}/*",
    ]
  }

  statement {
    sid = "RunAthenaQueries"
    actions = [
      "athena:StartQueryExecution",
      "athena:GetQueryExecution",
      "athena:GetQueryResults",
      "athena:StopQueryExecution",
      "athena:GetWorkGroup",
    ]
    resources = [var.athena_workgroup_arn]
  }

  # awswrangler.athena.to_iceberg writes Parquet to a temporary Glue table,
  # runs INSERT INTO the Iceberg table, then drops the temporary table.
  statement {
    sid = "ManageStageTables"
    actions = [
      "glue:GetDatabase",
      "glue:GetDatabases",
      "glue:GetTable",
      "glue:GetTables",
      "glue:CreateTable",
      "glue:UpdateTable",
      "glue:DeleteTable",
      "glue:GetPartitions",
    ]
    resources = [local.glue_catalog_arn, local.stage_db_arn, local.stage_tables_arn]
  }
}

resource "aws_iam_role_policy" "stage_loader" {
  name   = "stage-loader-least-privilege"
  role   = aws_iam_role.stage_loader.id
  policy = data.aws_iam_policy_document.stage_loader.json
}

resource "aws_lambda_function" "stage_loader" {
  function_name    = local.stage_loader_function_name
  description      = "Flatten raw JSON landings and append them to Iceberg tables in the Stage database"
  role             = aws_iam_role.stage_loader.arn
  runtime          = var.lambda_runtime
  handler          = "handler.lambda_handler"
  filename         = data.archive_file.stage_loader.output_path
  source_code_hash = data.archive_file.stage_loader.output_base64sha256
  timeout          = 900
  memory_size      = 1024
  architectures    = ["x86_64"]
  layers           = [data.aws_ssm_parameter.sdk_pandas_layer.insecure_value]

  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.stage_loader.name
  }

  environment {
    variables = {
      RAW_BUCKET       = var.raw_bucket_name
      STAGE_BUCKET     = var.stage_bucket_name
      STAGE_DATABASE   = var.stage_database_name
      ATHENA_WORKGROUP = var.athena_workgroup_name
    }
  }

  depends_on = [aws_iam_role_policy.stage_loader]
}
