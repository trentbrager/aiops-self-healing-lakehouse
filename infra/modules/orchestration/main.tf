data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  region     = data.aws_region.current.region

  publish_results_function_name = "${var.name_prefix}-publish-results"
  state_machine_name            = "${var.name_prefix}-pipeline"

  glue_catalog_arn       = "arn:aws:glue:${local.region}:${local.account_id}:catalog"
  elementary_db_arn      = "arn:aws:glue:${local.region}:${local.account_id}:database/${var.elementary_database_name}"
  elementary_tables_arn  = "arn:aws:glue:${local.region}:${local.account_id}:table/${var.elementary_database_name}/*"
  task_definition_family = "arn:aws:ecs:${local.region}:${local.account_id}:task-definition/${var.task_definition_family}:*"
}

# ---------------------------------------------------------------------------
# Publish-results Lambda: reads dbt + Elementary results and emits events
# ---------------------------------------------------------------------------
data "aws_iam_policy_document" "lambda_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

data "archive_file" "publish_results" {
  type        = "zip"
  source_dir  = var.publish_results_source_dir
  output_path = "${var.build_dir}/publish_results.zip"
  excludes    = ["__pycache__", "**/__pycache__/**", "**/*.pyc"]
}

resource "aws_cloudwatch_log_group" "publish_results" {
  name              = "/aws/lambda/${local.publish_results_function_name}"
  retention_in_days = var.log_retention_days
}

resource "aws_iam_role" "publish_results" {
  name               = "${var.name_prefix}-publish-results-lambda"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
}

data "aws_iam_policy_document" "publish_results" {
  statement {
    sid       = "WriteLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.publish_results.arn}:*"]
  }

  statement {
    sid       = "ReadRunArtifacts"
    actions   = ["s3:GetObject", "s3:ListBucket"]
    resources = [var.artifacts_bucket_arn, "${var.artifacts_bucket_arn}/dbt-runs/*"]
  }

  statement {
    sid       = "WriteRunAnomalies"
    actions   = ["s3:PutObject"]
    resources = ["${var.artifacts_bucket_arn}/dbt-runs/*"]
  }

  statement {
    sid       = "ReadElementaryTables"
    actions   = ["s3:GetObject", "s3:ListBucket", "s3:GetBucketLocation"]
    resources = [var.curated_bucket_arn, "${var.curated_bucket_arn}/*"]
  }

  statement {
    sid = "WriteQueryResults"
    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:ListBucket",
      "s3:GetBucketLocation",
      "s3:AbortMultipartUpload",
    ]
    resources = [var.athena_results_bucket_arn, "${var.athena_results_bucket_arn}/*"]
  }

  statement {
    sid = "QueryElementaryResults"
    actions = [
      "athena:StartQueryExecution",
      "athena:GetQueryExecution",
      "athena:GetQueryResults",
      "athena:GetWorkGroup",
    ]
    resources = [var.athena_workgroup_arn]
  }

  statement {
    sid       = "ReadElementaryCatalog"
    actions   = ["glue:GetDatabase", "glue:GetTable", "glue:GetTables", "glue:GetPartitions"]
    resources = [local.glue_catalog_arn, local.elementary_db_arn, local.elementary_tables_arn]
  }

  statement {
    sid       = "PublishToObservationBus"
    actions   = ["events:PutEvents"]
    resources = [var.event_bus_arn]
  }
}

resource "aws_iam_role_policy" "publish_results" {
  name   = "publish-results-least-privilege"
  role   = aws_iam_role.publish_results.id
  policy = data.aws_iam_policy_document.publish_results.json
}

resource "aws_lambda_function" "publish_results" {
  function_name    = local.publish_results_function_name
  description      = "Summarize dbt and Elementary results for a run and publish typed events to the Observation Bus"
  role             = aws_iam_role.publish_results.arn
  runtime          = var.lambda_runtime
  handler          = "handler.lambda_handler"
  filename         = data.archive_file.publish_results.output_path
  source_code_hash = data.archive_file.publish_results.output_base64sha256
  timeout          = 300
  memory_size      = 256
  architectures    = ["x86_64"]

  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.publish_results.name
  }

  environment {
    variables = {
      PIPELINE_ID         = local.state_machine_name
      ARTIFACTS_BUCKET    = var.artifacts_bucket_name
      ATHENA_WORKGROUP    = var.athena_workgroup_name
      ELEMENTARY_DATABASE = var.elementary_database_name
      EVENT_BUS_NAME      = var.event_bus_name
      EVENT_SOURCE        = var.event_source
    }
  }

  depends_on = [aws_iam_role_policy.publish_results]
}

# ---------------------------------------------------------------------------
# Step Functions state machine
# ---------------------------------------------------------------------------
data "aws_iam_policy_document" "states_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["states.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "state_machine" {
  name               = "${var.name_prefix}-pipeline-sfn"
  assume_role_policy = data.aws_iam_policy_document.states_assume.json
}

data "aws_iam_policy_document" "state_machine" {
  statement {
    sid     = "InvokePipelineLambdas"
    actions = ["lambda:InvokeFunction"]
    resources = [
      var.ingest_function_arn,
      "${var.ingest_function_arn}:*",
      var.stage_loader_function_arn,
      "${var.stage_loader_function_arn}:*",
      aws_lambda_function.publish_results.arn,
      "${aws_lambda_function.publish_results.arn}:*",
    ]
  }

  statement {
    sid       = "RunDbtTask"
    actions   = ["ecs:RunTask"]
    resources = [local.task_definition_family]

    condition {
      test     = "ArnEquals"
      variable = "ecs:cluster"
      values   = [var.cluster_arn]
    }
  }

  statement {
    sid       = "TrackDbtTask"
    actions   = ["ecs:StopTask", "ecs:DescribeTasks"]
    resources = ["*"]

    condition {
      test     = "ArnEquals"
      variable = "ecs:cluster"
      values   = [var.cluster_arn]
    }
  }

  # Required by the .sync integration pattern for ECS.
  statement {
    sid       = "SyncIntegrationRule"
    actions   = ["events:PutTargets", "events:PutRule", "events:DescribeRule"]
    resources = ["arn:aws:events:${local.region}:${local.account_id}:rule/StepFunctionsGetEventsForECSTaskRule"]
  }

  statement {
    sid       = "PassTaskRoles"
    actions   = ["iam:PassRole"]
    resources = [var.task_role_arn, var.execution_role_arn]

    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ecs-tasks.amazonaws.com"]
    }
  }

  # Step Functions log delivery uses account-level CloudWatch Logs APIs that
  # do not support resource-level permissions.
  statement {
    sid = "DeliverExecutionLogs"
    actions = [
      "logs:CreateLogDelivery",
      "logs:GetLogDelivery",
      "logs:UpdateLogDelivery",
      "logs:DeleteLogDelivery",
      "logs:ListLogDeliveries",
      "logs:PutResourcePolicy",
      "logs:DescribeResourcePolicies",
      "logs:DescribeLogGroups",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "state_machine" {
  name   = "pipeline-sfn-least-privilege"
  role   = aws_iam_role.state_machine.id
  policy = data.aws_iam_policy_document.state_machine.json
}

resource "aws_cloudwatch_log_group" "state_machine" {
  name              = "/aws/vendedlogs/states/${local.state_machine_name}"
  retention_in_days = var.log_retention_days
}

resource "aws_sfn_state_machine" "pipeline" {
  name     = local.state_machine_name
  type     = "STANDARD"
  role_arn = aws_iam_role.state_machine.arn

  definition = templatefile("${path.module}/templates/pipeline.asl.json.tftpl", {
    ingest_function_arn          = var.ingest_function_arn
    stage_loader_function_arn    = var.stage_loader_function_arn
    publish_results_function_arn = aws_lambda_function.publish_results.arn
    cluster_arn                  = var.cluster_arn
    task_definition_family       = var.task_definition_family
    container_name               = var.container_name
    subnet_ids_json              = jsonencode(var.subnet_ids)
    security_group_ids_json      = jsonencode(var.security_group_ids)
  })

  logging_configuration {
    log_destination        = "${aws_cloudwatch_log_group.state_machine.arn}:*"
    include_execution_data = true
    level                  = "ERROR"
  }

  depends_on = [aws_iam_role_policy.state_machine]
}

# ---------------------------------------------------------------------------
# Daily schedule
# ---------------------------------------------------------------------------
data "aws_iam_policy_document" "scheduler_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["scheduler.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "scheduler" {
  name               = "${var.name_prefix}-pipeline-scheduler"
  assume_role_policy = data.aws_iam_policy_document.scheduler_assume.json
}

data "aws_iam_policy_document" "scheduler" {
  statement {
    actions   = ["states:StartExecution"]
    resources = [aws_sfn_state_machine.pipeline.arn]
  }
}

resource "aws_iam_role_policy" "scheduler" {
  name   = "start-pipeline"
  role   = aws_iam_role.scheduler.id
  policy = data.aws_iam_policy_document.scheduler.json
}

resource "aws_scheduler_schedule" "daily" {
  name        = "${var.name_prefix}-daily-pipeline"
  description = "Run the lakehouse pipeline once a day"
  state       = var.schedule_enabled ? "ENABLED" : "DISABLED"

  schedule_expression          = var.schedule_expression
  schedule_expression_timezone = var.schedule_timezone

  flexible_time_window {
    mode = "OFF"
  }

  target {
    arn      = aws_sfn_state_machine.pipeline.arn
    role_arn = aws_iam_role.scheduler.arn
    input    = jsonencode({ trigger = "schedule" })

    retry_policy {
      maximum_retry_attempts       = 2
      maximum_event_age_in_seconds = 3600
    }
  }
}
