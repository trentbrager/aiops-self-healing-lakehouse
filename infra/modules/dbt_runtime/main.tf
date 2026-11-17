data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

locals {
  account_id     = data.aws_caller_identity.current.account_id
  region         = data.aws_region.current.region
  container_name = "dbt"

  # Scope Glue access to the project's databases by prefix. Elementary also
  # probes for a legacy "<schema>__tests" database on every run, so an
  # explicit list of database names is not enough.
  glue_catalog_arn = "arn:aws:glue:${local.region}:${local.account_id}:catalog"
  glue_db_arns = [
    "arn:aws:glue:${local.region}:${local.account_id}:database/${var.glue_database_prefix}",
    "arn:aws:glue:${local.region}:${local.account_id}:database/${var.glue_database_prefix}_*",
    "arn:aws:glue:${local.region}:${local.account_id}:database/default",
  ]
  glue_table_arns = [
    "arn:aws:glue:${local.region}:${local.account_id}:table/${var.glue_database_prefix}/*",
    "arn:aws:glue:${local.region}:${local.account_id}:table/${var.glue_database_prefix}_*/*",
  ]
}

# ---------------------------------------------------------------------------
# Container registry
# ---------------------------------------------------------------------------
resource "aws_ecr_repository" "dbt" {
  name                 = "${var.name_prefix}/dbt-runner"
  image_tag_mutability = "IMMUTABLE"
  force_delete         = var.ecr_force_delete

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "AES256"
  }
}

resource "aws_ecr_lifecycle_policy" "dbt" {
  repository = aws_ecr_repository.dbt.name

  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep the 10 most recent images"
      selection = {
        tagStatus   = "any"
        countType   = "imageCountMoreThan"
        countNumber = 10
      }
      action = { type = "expire" }
    }]
  })
}

# The deployed image tag is runtime state written by the CI/CD Build stage
# (the git commit SHA). Terraform creates the parameter once and then reads
# whatever the pipeline last wrote, so local applies never roll the task
# definition back to an older image.
resource "aws_ssm_parameter" "image_tag" {
  name           = "/${var.name_prefix}/dbt/image-tag"
  description    = "Image tag of the dbt runner currently deployed (written by CodePipeline)"
  type           = "String"
  insecure_value = "bootstrap"

  lifecycle {
    ignore_changes = [insecure_value]
  }
}

# ---------------------------------------------------------------------------
# ECS cluster and logging
# ---------------------------------------------------------------------------
resource "aws_ecs_cluster" "this" {
  name = "${var.name_prefix}-cluster"

  setting {
    name  = "containerInsights"
    value = var.container_insights ? "enabled" : "disabled"
  }
}

resource "aws_ecs_cluster_capacity_providers" "this" {
  cluster_name       = aws_ecs_cluster.this.name
  capacity_providers = ["FARGATE"]

  default_capacity_provider_strategy {
    capacity_provider = "FARGATE"
    weight            = 1
  }
}

resource "aws_cloudwatch_log_group" "dbt" {
  name              = "/ecs/${var.name_prefix}-dbt"
  retention_in_days = var.log_retention_days
}

# ---------------------------------------------------------------------------
# IAM: execution role (pull image, write logs) and task role (do the work)
# ---------------------------------------------------------------------------
data "aws_iam_policy_document" "ecs_tasks_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "execution" {
  name               = "${var.name_prefix}-dbt-execution"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
}

resource "aws_iam_role_policy_attachment" "execution" {
  role       = aws_iam_role.execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

resource "aws_iam_role" "task" {
  name               = "${var.name_prefix}-dbt-task"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
}

data "aws_iam_policy_document" "task" {
  statement {
    sid = "RunAthenaQueries"
    actions = [
      "athena:StartQueryExecution",
      "athena:GetQueryExecution",
      "athena:GetQueryResults",
      "athena:StopQueryExecution",
      "athena:GetWorkGroup",
      "athena:ListQueryExecutions",
    ]
    resources = [var.athena_workgroup_arn]
  }

  statement {
    sid = "ManageDbtCatalogObjects"
    actions = [
      "glue:GetDatabase",
      "glue:GetDatabases",
      "glue:CreateDatabase",
      "glue:GetTable",
      "glue:GetTables",
      "glue:CreateTable",
      "glue:UpdateTable",
      "glue:DeleteTable",
      "glue:BatchDeleteTable",
      "glue:GetTableVersions",
      "glue:BatchDeleteTableVersion",
      "glue:GetPartition",
      "glue:GetPartitions",
      "glue:BatchGetPartition",
      "glue:BatchCreatePartition",
      "glue:BatchDeletePartition",
      "glue:UpdatePartition",
    ]
    resources = concat([local.glue_catalog_arn], local.glue_db_arns, local.glue_table_arns)
  }

  statement {
    sid       = "ReadStage"
    actions   = ["s3:GetObject", "s3:ListBucket", "s3:GetBucketLocation"]
    resources = [var.stage_bucket_arn, "${var.stage_bucket_arn}/*"]
  }

  statement {
    sid = "ReadWriteCuratedAndQueryResults"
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
      var.curated_bucket_arn,
      "${var.curated_bucket_arn}/*",
      var.athena_results_bucket_arn,
      "${var.athena_results_bucket_arn}/*",
    ]
  }

  statement {
    sid       = "PublishRunArtifacts"
    actions   = ["s3:PutObject"]
    resources = ["${var.artifacts_bucket_arn}/dbt-runs/*"]
  }
}

resource "aws_iam_role_policy" "task" {
  name   = "dbt-task-least-privilege"
  role   = aws_iam_role.task.id
  policy = data.aws_iam_policy_document.task.json
}

# ---------------------------------------------------------------------------
# Task definition
# ---------------------------------------------------------------------------
resource "aws_ecs_task_definition" "dbt" {
  family                   = "${var.name_prefix}-dbt"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.task_cpu
  memory                   = var.task_memory
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }

  container_definitions = jsonencode([{
    name      = local.container_name
    image     = "${aws_ecr_repository.dbt.repository_url}:${aws_ssm_parameter.image_tag.insecure_value}"
    essential = true

    environment = [
      { name = "AWS_REGION", value = local.region },
      { name = "DBT_TARGET", value = "aws" },
      { name = "DBT_SCHEMA", value = var.dbt_schema },
      { name = "DBT_ATHENA_WORKGROUP", value = var.athena_workgroup_name },
      { name = "DBT_S3_STAGING_DIR", value = "s3://${var.athena_results_bucket_name}/dbt/" },
      { name = "DBT_S3_DATA_DIR", value = "s3://${var.curated_bucket_name}/" },
      { name = "DBT_STAGE_DATABASE", value = var.stage_database_name },
      { name = "ARTIFACTS_BUCKET", value = var.artifacts_bucket_name },
    ]

    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = aws_cloudwatch_log_group.dbt.name
        "awslogs-region"        = local.region
        "awslogs-stream-prefix" = "dbt"
      }
    }
  }])
}
