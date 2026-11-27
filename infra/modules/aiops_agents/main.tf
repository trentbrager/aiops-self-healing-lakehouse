# AIOps agents (AutonomETL Section IV): Detection, Root Cause Analysis, and
# Remediation, run once per pipeline run that has anomalies.
#
#   Observation Bus "Pipeline Run Completed|Failed" with anomaly_count > 0
#     -> Step Functions aiops-agents
#        LoadContext -> Detection -> gate -> RCA -> gate -> Remediation (PR)
#        any gate miss, guard-rail rejection, or error -> email a human
#
# Agents never merge, push to main, run Terraform, or write data. Every fix
# is a CodeCommit pull request that a human approves.

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  region     = data.aws_region.current.region

  state_machine_name    = "${var.name_prefix}-agents"
  inference_profile_arn = "arn:aws:bedrock:${local.region}:${local.account_id}:inference-profile/${var.bedrock_inference_profile_id}"

  glue_databases = [for k in ["stage", "bronze", "silver", "elementary"] : var.database_names[k]]

  # One zip, one function per agent. Flags drive each role's permissions.
  agents = {
    context = {
      description = "LoadContext: gather run metadata for the agents (no model call)"
      handler     = "context.lambda_handler"
      timeout     = 120
      bedrock     = false
      repo_read   = true
      repo_write  = false
      data_read   = true
      notify      = false
    }
    detection = {
      description = "Detection agent: confirm and group the run's anomalies"
      handler     = "detection.lambda_handler"
      timeout     = 300
      bedrock     = true
      repo_read   = false
      repo_write  = false
      data_read   = false
      notify      = false
    }
    rca = {
      description = "Root Cause Analysis agent: rank likely causes using the playbook"
      handler     = "rca.lambda_handler"
      timeout     = 300
      bedrock     = true
      repo_read   = false
      repo_write  = false
      data_read   = false
      notify      = false
    }
    remediation = {
      description = "Remediation agent: open a guarded CodeCommit pull request"
      handler     = "remediation.lambda_handler"
      timeout     = 300
      bedrock     = true
      repo_read   = true
      repo_write  = true
      data_read   = false
      notify      = false
    }
    notify = {
      description = "Email the human: PR opened, escalation, or agent error"
      handler     = "notify.lambda_handler"
      timeout     = 30
      bedrock     = false
      repo_read   = false
      repo_write  = false
      data_read   = false
      notify      = true
    }
  }

  agent_env = {
    BEDROCK_MODEL_ID    = var.bedrock_inference_profile_id
    EVENT_BUS_NAME      = var.event_bus_name
    EVENT_SOURCE        = var.event_source
    ALERTS_TOPIC_ARN    = var.alerts_topic_arn
    ARTIFACTS_BUCKET    = var.artifacts_bucket_name
    ATHENA_WORKGROUP    = var.athena_workgroup_name
    STAGE_DATABASE      = var.database_names["stage"]
    BRONZE_DATABASE     = var.database_names["bronze"]
    SILVER_DATABASE     = var.database_names["silver"]
    ELEMENTARY_DATABASE = var.database_names["elementary"]
    STAGE_TABLES        = join(",", var.stage_tables)
    REPOSITORY_NAME     = var.repository_name
    REPO_BRANCH         = var.branch
  }
}

# ---------------------------------------------------------------------------
# Package
# ---------------------------------------------------------------------------
data "archive_file" "agents" {
  type        = "zip"
  source_dir  = var.agents_source_dir
  output_path = "${var.build_dir}/agents.zip"
  excludes    = ["__pycache__", "**/__pycache__/**", "**/*.pyc", "code_review.py"]
}

# ---------------------------------------------------------------------------
# IAM: one role per agent, least privilege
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

resource "aws_cloudwatch_log_group" "agent" {
  for_each = local.agents

  name              = "/aws/lambda/${var.name_prefix}-agent-${each.key}"
  retention_in_days = var.log_retention_days
}

resource "aws_iam_role" "agent" {
  for_each = local.agents

  name               = "${var.name_prefix}-agent-${each.key}"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
}

data "aws_iam_policy_document" "agent" {
  for_each = local.agents

  statement {
    sid       = "WriteLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.agent[each.key].arn}:*"]
  }

  statement {
    sid       = "RecordDecisions"
    actions   = ["events:PutEvents"]
    resources = [var.event_bus_arn]
  }

  dynamic "statement" {
    for_each = each.value.bedrock ? [1] : []

    content {
      sid       = "InvokeModelThroughProfile"
      actions   = ["bedrock:InvokeModel"]
      resources = [local.inference_profile_arn]
    }
  }

  dynamic "statement" {
    for_each = each.value.bedrock ? [1] : []

    content {
      sid       = "InvokeFoundationModelForProfile"
      actions   = ["bedrock:InvokeModel"]
      resources = ["arn:aws:bedrock:*::foundation-model/*"]

      condition {
        test     = "StringEquals"
        variable = "bedrock:InferenceProfileArn"
        values   = [local.inference_profile_arn]
      }
    }
  }

  dynamic "statement" {
    for_each = each.value.repo_read ? [1] : []

    content {
      sid       = "ReadRepository"
      actions   = ["codecommit:GetBranch", "codecommit:GetFile", "codecommit:GetFolder"]
      resources = [var.repository_arn]
    }
  }

  dynamic "statement" {
    for_each = each.value.repo_write ? [1] : []

    content {
      sid = "OpenPullRequests"
      actions = [
        "codecommit:CreateBranch",
        "codecommit:CreateCommit",
        "codecommit:CreatePullRequest",
        "codecommit:ListPullRequests",
        "codecommit:GetPullRequest",
        "codecommit:PostCommentForPullRequest",
        "codecommit:GetDifferences",
      ]
      resources = [var.repository_arn]
    }
  }

  dynamic "statement" {
    for_each = each.value.data_read ? [1] : []

    content {
      sid       = "ReadRunAnomalies"
      actions   = ["s3:GetObject", "s3:ListBucket"]
      resources = [var.artifacts_bucket_arn, "${var.artifacts_bucket_arn}/dbt-runs/*"]
    }
  }

  dynamic "statement" {
    for_each = each.value.data_read ? [1] : []

    content {
      sid       = "ReadLakeTables"
      actions   = ["s3:GetObject", "s3:ListBucket", "s3:GetBucketLocation"]
      resources = [var.stage_bucket_arn, "${var.stage_bucket_arn}/*", var.curated_bucket_arn, "${var.curated_bucket_arn}/*"]
    }
  }

  dynamic "statement" {
    for_each = each.value.data_read ? [1] : []

    content {
      sid = "WriteQueryResults"
      actions = [
        "s3:GetObject",
        "s3:PutObject",
        "s3:ListBucket",
        "s3:GetBucketLocation",
        "s3:AbortMultipartUpload",
        "s3:ListMultipartUploadParts",
      ]
      resources = [var.athena_results_bucket_arn, "${var.athena_results_bucket_arn}/*"]
    }
  }

  dynamic "statement" {
    for_each = each.value.data_read ? [1] : []

    content {
      sid       = "RunAthenaQueries"
      actions   = ["athena:StartQueryExecution", "athena:GetQueryExecution", "athena:GetQueryResults"]
      resources = [var.athena_workgroup_arn]
    }
  }

  dynamic "statement" {
    for_each = each.value.data_read ? [1] : []

    content {
      sid     = "ReadCatalog"
      actions = ["glue:GetDatabase", "glue:GetTable", "glue:GetTables", "glue:GetPartitions"]
      resources = concat(
        ["arn:aws:glue:${local.region}:${local.account_id}:catalog"],
        [for db in local.glue_databases : "arn:aws:glue:${local.region}:${local.account_id}:database/${db}"],
        [for db in local.glue_databases : "arn:aws:glue:${local.region}:${local.account_id}:table/${db}/*"],
      )
    }
  }

  dynamic "statement" {
    for_each = each.value.notify ? [1] : []

    content {
      sid       = "EmailHuman"
      actions   = ["sns:Publish"]
      resources = [var.alerts_topic_arn]
    }
  }
}

resource "aws_iam_role_policy" "agent" {
  for_each = local.agents

  name   = "agent-${each.key}-least-privilege"
  role   = aws_iam_role.agent[each.key].id
  policy = data.aws_iam_policy_document.agent[each.key].json
}

# ---------------------------------------------------------------------------
# Lambdas
# ---------------------------------------------------------------------------
resource "aws_lambda_function" "agent" {
  for_each = local.agents

  function_name    = "${var.name_prefix}-agent-${each.key}"
  description      = each.value.description
  role             = aws_iam_role.agent[each.key].arn
  runtime          = var.lambda_runtime
  handler          = each.value.handler
  filename         = data.archive_file.agents.output_path
  source_code_hash = data.archive_file.agents.output_base64sha256
  timeout          = each.value.timeout
  memory_size      = 256
  architectures    = ["x86_64"]

  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.agent[each.key].name
  }

  environment {
    variables = local.agent_env
  }

  depends_on = [aws_iam_role_policy.agent]
}

# ---------------------------------------------------------------------------
# Step Functions: the agent chain with the confidence gates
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
  name               = "${var.name_prefix}-agents-sfn"
  assume_role_policy = data.aws_iam_policy_document.states_assume.json
}

data "aws_iam_policy_document" "state_machine" {
  statement {
    sid       = "InvokeAgents"
    actions   = ["lambda:InvokeFunction"]
    resources = [for f in aws_lambda_function.agent : f.arn]
  }

  # Vended log delivery for Step Functions does not support resource-level permissions.
  statement {
    sid = "DeliverLogs"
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
  name   = "agents-sfn-least-privilege"
  role   = aws_iam_role.state_machine.id
  policy = data.aws_iam_policy_document.state_machine.json
}

resource "aws_cloudwatch_log_group" "state_machine" {
  name              = "/aws/vendedlogs/states/${local.state_machine_name}"
  retention_in_days = var.log_retention_days
}

resource "aws_sfn_state_machine" "agents" {
  name     = local.state_machine_name
  type     = "STANDARD"
  role_arn = aws_iam_role.state_machine.arn

  definition = templatefile("${path.module}/templates/agents.asl.json.tftpl", {
    context_function_arn     = aws_lambda_function.agent["context"].arn
    detection_function_arn   = aws_lambda_function.agent["detection"].arn
    rca_function_arn         = aws_lambda_function.agent["rca"].arn
    remediation_function_arn = aws_lambda_function.agent["remediation"].arn
    notify_function_arn      = aws_lambda_function.agent["notify"].arn
    detection_threshold      = var.detection_threshold
    rca_threshold            = var.rca_threshold
  })

  logging_configuration {
    log_destination        = "${aws_cloudwatch_log_group.state_machine.arn}:*"
    include_execution_data = true
    level                  = "ERROR"
  }

  depends_on = [aws_iam_role_policy.state_machine]
}

# ---------------------------------------------------------------------------
# Trigger: once per pipeline run that has anomalies
# ---------------------------------------------------------------------------
resource "aws_cloudwatch_event_rule" "start_agents" {
  name           = "${var.name_prefix}-start-agents"
  description    = "Start the AIOps agents once per pipeline run that has anomalies"
  event_bus_name = var.event_bus_name
  state          = var.agents_enabled ? "ENABLED" : "DISABLED"

  event_pattern = jsonencode({
    source        = [var.event_source]
    "detail-type" = ["Pipeline Run Completed", "Pipeline Run Failed"]
    detail = {
      anomaly_count = [{ numeric = [">", 0] }]
    }
  })
}

data "aws_iam_policy_document" "events_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "start_agents" {
  name               = "${var.name_prefix}-start-agents"
  assume_role_policy = data.aws_iam_policy_document.events_assume.json
}

data "aws_iam_policy_document" "start_agents" {
  statement {
    sid       = "StartAgentChain"
    actions   = ["states:StartExecution"]
    resources = [aws_sfn_state_machine.agents.arn]
  }
}

resource "aws_iam_role_policy" "start_agents" {
  name   = "start-agents"
  role   = aws_iam_role.start_agents.id
  policy = data.aws_iam_policy_document.start_agents.json
}

resource "aws_cloudwatch_event_target" "start_agents" {
  rule           = aws_cloudwatch_event_rule.start_agents.name
  event_bus_name = var.event_bus_name
  target_id      = "aiops-agents"
  arn            = aws_sfn_state_machine.agents.arn
  role_arn       = aws_iam_role.start_agents.arn
}
