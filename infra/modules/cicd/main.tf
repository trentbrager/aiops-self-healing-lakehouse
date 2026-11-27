# AIDev-AIOps loop, CI/CD half:
#   Source -> Review (Validate | TerraformPlan | AICodeReview) -> Manual Approval
#          -> Build (dbt runner image) -> Deploy (TerraformApply -> RunDataPipeline)
# AICodeReview is the AI coding agent: it reviews the commit diff with Claude on
# Bedrock, emails the findings, and fails the stage on high-severity findings.

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  region     = data.aws_region.current.region

  pipeline_name = "${var.name_prefix}-delivery"
  # CodePipeline stores artifacts under s3://<bucket>/<first 20 chars of the pipeline name>/
  artifact_prefix = substr(local.pipeline_name, 0, 20)

  inference_profile_arn = "arn:aws:bedrock:${local.region}:${local.account_id}:inference-profile/${var.bedrock_inference_profile_id}"

  tf_var_parameter_names = { for k in keys(var.pipeline_tf_vars) : k => "/${var.name_prefix}/pipeline/tfvars/${k}" }

  common_tf_env = [
    { name = "TF_VERSION", value = var.terraform_version, type = "PLAINTEXT" },
    { name = "TF_WORKING_DIR", value = var.terraform_working_dir, type = "PLAINTEXT" },
    { name = "TF_STATE_BUCKET", value = var.terraform_state_bucket_name, type = "PLAINTEXT" },
    { name = "TF_STATE_KEY", value = var.terraform_state_key, type = "PLAINTEXT" },
    { name = "TF_STATE_REGION", value = local.region, type = "PLAINTEXT" },
    { name = "TF_IN_AUTOMATION", value = "true", type = "PLAINTEXT" },
    { name = "TF_INPUT", value = "0", type = "PLAINTEXT" },
  ]

  tf_var_env = [
    for k, name in local.tf_var_parameter_names : { name = "TF_VAR_${k}", value = name, type = "PARAMETER_STORE" }
  ]

  build_projects = {
    validate = {
      description = "Static checks: terraform fmt/validate, ruff, pytest, dbt parse"
      buildspec   = "buildspecs/validate.yml"
      role        = "review"
      privileged  = false
      env         = [{ name = "TF_VERSION", value = var.terraform_version, type = "PLAINTEXT" }]
    }
    ai_code_review = {
      description = "AI coding agent review of the commit (Claude on Bedrock); blocks on high findings"
      buildspec   = "buildspecs/ai_code_review.yml"
      role        = "ai_review"
      privileged  = false
      env = [
        { name = "BEDROCK_MODEL_ID", value = var.bedrock_inference_profile_id, type = "PLAINTEXT" },
        { name = "ALERTS_TOPIC_ARN", value = var.alerts_topic_arn, type = "PLAINTEXT" },
        { name = "ARTIFACTS_BUCKET", value = var.artifacts_bucket_name, type = "PLAINTEXT" },
      ]
    }
    terraform_plan = {
      description = "Informational terraform plan for the human reviewer"
      buildspec   = "buildspecs/terraform_plan.yml"
      role        = "terraform"
      privileged  = false
      env         = concat(local.common_tf_env, local.tf_var_env)
    }
    build_image = {
      description = "Build and push the dbt runner image tagged with the commit SHA"
      buildspec   = "buildspecs/build_image.yml"
      role        = "image"
      privileged  = true
      env = [
        { name = "ECR_REPOSITORY_URL", value = var.ecr_repository_url, type = "PLAINTEXT" },
        { name = "IMAGE_TAG_PARAMETER", value = var.image_tag_parameter_name, type = "PLAINTEXT" },
      ]
    }
    terraform_apply = {
      description = "terraform apply for the approved commit"
      buildspec   = "buildspecs/terraform_apply.yml"
      role        = "terraform"
      privileged  = false
      env         = concat(local.common_tf_env, local.tf_var_env)
    }
    run_data_pipeline = {
      description = "Run the data pipeline (dbt build + Elementary) against the new deployment"
      buildspec   = "buildspecs/run_data_pipeline.yml"
      role        = "run"
      privileged  = false
      env         = [{ name = "STATE_MACHINE_ARN", value = var.state_machine_arn, type = "PLAINTEXT" }]
    }
  }
}

# ---------------------------------------------------------------------------
# Source repository
# ---------------------------------------------------------------------------
# default_branch is left unset on purpose: CodeCommit rejects a default
# branch that does not exist yet, and the repository starts empty. The first
# push of the tracked branch makes it the default.
resource "aws_codecommit_repository" "this" {
  repository_name = var.repository_name
  description     = "AIOps self-healing lakehouse: Terraform, Lambdas, dbt project, buildspecs"
}

# ---------------------------------------------------------------------------
# Terraform variables the pipeline needs that should not live in git
# ---------------------------------------------------------------------------
resource "aws_ssm_parameter" "tf_vars" {
  for_each = local.tf_var_parameter_names

  name        = each.value
  description = "Terraform variable ${each.key} for CodeBuild (TF_VAR_${each.key})"
  type        = "SecureString"
  value       = var.pipeline_tf_vars[each.key]
}

# ---------------------------------------------------------------------------
# IAM
# ---------------------------------------------------------------------------
data "aws_iam_policy_document" "codebuild_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["codebuild.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

data "aws_iam_policy_document" "codebuild_base" {
  # Every action gets the source as a git clone (CODEBUILD_CLONE_REF), so every
  # build role must be able to pull the repository.
  statement {
    sid       = "CloneSource"
    actions   = ["codecommit:GitPull"]
    resources = [aws_codecommit_repository.this.arn]
  }

  statement {
    sid       = "WriteBuildLogs"
    actions   = ["logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["arn:aws:logs:${local.region}:${local.account_id}:log-group:/aws/codebuild/${var.name_prefix}-*"]
  }

  statement {
    sid       = "PipelineArtifacts"
    actions   = ["s3:GetObject", "s3:GetObjectVersion", "s3:PutObject", "s3:GetBucketLocation", "s3:ListBucket"]
    resources = [var.artifacts_bucket_arn, "${var.artifacts_bucket_arn}/${local.artifact_prefix}/*"]
  }

  statement {
    sid = "ReportGroups"
    actions = [
      "codebuild:CreateReportGroup",
      "codebuild:CreateReport",
      "codebuild:UpdateReport",
      "codebuild:BatchPutTestCases",
    ]
    resources = ["arn:aws:codebuild:${local.region}:${local.account_id}:report-group/${var.name_prefix}-*"]
  }
}

# Review role: validate + AI review
resource "aws_iam_role" "codebuild_review" {
  name               = "${var.name_prefix}-codebuild-review"
  assume_role_policy = data.aws_iam_policy_document.codebuild_assume.json
}

resource "aws_iam_role_policy" "codebuild_review" {
  name   = "codebuild-base"
  role   = aws_iam_role.codebuild_review.id
  policy = data.aws_iam_policy_document.codebuild_base.json
}

# Image role: build + push to ECR, record deployed tag
resource "aws_iam_role" "codebuild_image" {
  name               = "${var.name_prefix}-codebuild-image"
  assume_role_policy = data.aws_iam_policy_document.codebuild_assume.json
}

data "aws_iam_policy_document" "codebuild_image" {
  source_policy_documents = [data.aws_iam_policy_document.codebuild_base.json]

  statement {
    sid       = "EcrAuth"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    sid = "EcrPush"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:CompleteLayerUpload",
      "ecr:DescribeImages",
      "ecr:GetDownloadUrlForLayer",
      "ecr:InitiateLayerUpload",
      "ecr:PutImage",
      "ecr:UploadLayerPart",
    ]
    resources = [var.ecr_repository_arn]
  }

  statement {
    sid       = "RecordDeployedImageTag"
    actions   = ["ssm:PutParameter", "ssm:GetParameter"]
    resources = [var.image_tag_parameter_arn]
  }
}

resource "aws_iam_role_policy" "codebuild_image" {
  name   = "codebuild-image"
  role   = aws_iam_role.codebuild_image.id
  policy = data.aws_iam_policy_document.codebuild_image.json
}

# Terraform role: plan + apply. PowerUserAccess covers every non-IAM service
# this stack manages; IAM writes are limited to resources with the project
# prefix so the pipeline cannot touch unrelated roles in the account.
resource "aws_iam_role" "codebuild_terraform" {
  name               = "${var.name_prefix}-codebuild-terraform"
  assume_role_policy = data.aws_iam_policy_document.codebuild_assume.json
}

resource "aws_iam_role_policy_attachment" "codebuild_terraform_power_user" {
  role       = aws_iam_role.codebuild_terraform.name
  policy_arn = "arn:aws:iam::aws:policy/PowerUserAccess"
}

data "aws_iam_policy_document" "codebuild_terraform" {
  source_policy_documents = [data.aws_iam_policy_document.codebuild_base.json]

  statement {
    sid       = "ReadIam"
    actions   = ["iam:Get*", "iam:List*"]
    resources = ["*"]
  }

  statement {
    sid     = "ManageProjectIam"
    actions = ["iam:*"]
    resources = [
      "arn:aws:iam::${local.account_id}:role/${var.name_prefix}-*",
      "arn:aws:iam::${local.account_id}:policy/${var.name_prefix}-*",
    ]
  }

  statement {
    sid       = "ServiceLinkedRoles"
    actions   = ["iam:CreateServiceLinkedRole"]
    resources = ["arn:aws:iam::${local.account_id}:role/aws-service-role/*"]
  }
}

resource "aws_iam_role_policy" "codebuild_terraform" {
  name   = "codebuild-terraform"
  role   = aws_iam_role.codebuild_terraform.id
  policy = data.aws_iam_policy_document.codebuild_terraform.json
}

# Run role: start and watch the data pipeline
resource "aws_iam_role" "codebuild_run" {
  name               = "${var.name_prefix}-codebuild-run"
  assume_role_policy = data.aws_iam_policy_document.codebuild_assume.json
}

data "aws_iam_policy_document" "codebuild_run" {
  source_policy_documents = [data.aws_iam_policy_document.codebuild_base.json]

  statement {
    sid       = "StartPipeline"
    actions   = ["states:StartExecution"]
    resources = [var.state_machine_arn]
  }

  statement {
    sid       = "WatchPipeline"
    actions   = ["states:DescribeExecution"]
    resources = ["arn:aws:states:${local.region}:${local.account_id}:execution:${var.state_machine_name}:*"]
  }
}

# AI review role: base + Bedrock, the findings email, and the review reports
resource "aws_iam_role" "codebuild_ai_review" {
  name               = "${var.name_prefix}-codebuild-ai-review"
  assume_role_policy = data.aws_iam_policy_document.codebuild_assume.json
}

data "aws_iam_policy_document" "codebuild_ai_review" {
  source_policy_documents = [data.aws_iam_policy_document.codebuild_base.json]

  statement {
    sid       = "InvokeModelThroughProfile"
    actions   = ["bedrock:InvokeModel"]
    resources = [local.inference_profile_arn]
  }

  statement {
    sid       = "InvokeFoundationModelForProfile"
    actions   = ["bedrock:InvokeModel"]
    resources = ["arn:aws:bedrock:*::foundation-model/*"]

    condition {
      test     = "StringEquals"
      variable = "bedrock:InferenceProfileArn"
      values   = [local.inference_profile_arn]
    }
  }

  statement {
    sid       = "EmailFindings"
    actions   = ["sns:Publish"]
    resources = [var.alerts_topic_arn]
  }

  statement {
    sid       = "SaveReport"
    actions   = ["s3:GetObject", "s3:PutObject"]
    resources = ["${var.artifacts_bucket_arn}/ai-review/*"]
  }
}

resource "aws_iam_role_policy" "codebuild_ai_review" {
  name   = "codebuild-ai-review"
  role   = aws_iam_role.codebuild_ai_review.id
  policy = data.aws_iam_policy_document.codebuild_ai_review.json
}

resource "aws_iam_role_policy" "codebuild_run" {
  name   = "codebuild-run"
  role   = aws_iam_role.codebuild_run.id
  policy = data.aws_iam_policy_document.codebuild_run.json
}

locals {
  codebuild_role_arns = {
    review    = aws_iam_role.codebuild_review.arn
    ai_review = aws_iam_role.codebuild_ai_review.arn
    image     = aws_iam_role.codebuild_image.arn
    terraform = aws_iam_role.codebuild_terraform.arn
    run       = aws_iam_role.codebuild_run.arn
  }
}

# ---------------------------------------------------------------------------
# CodeBuild projects
# ---------------------------------------------------------------------------
resource "aws_cloudwatch_log_group" "codebuild" {
  for_each = toset(keys(local.build_projects))

  name              = "/aws/codebuild/${var.name_prefix}-${replace(each.key, "_", "-")}"
  retention_in_days = var.log_retention_days
}

resource "aws_codebuild_project" "this" {
  # Iterate over keys: the project definitions are an object whose env lists
  # differ in length, so they cannot be converted to a map for for_each.
  for_each = toset(keys(local.build_projects))

  name          = "${var.name_prefix}-${replace(each.key, "_", "-")}"
  description   = local.build_projects[each.key].description
  service_role  = local.codebuild_role_arns[local.build_projects[each.key].role]
  build_timeout = 60

  artifacts {
    type = "CODEPIPELINE"
  }

  source {
    type      = "CODEPIPELINE"
    buildspec = local.build_projects[each.key].buildspec
  }

  environment {
    type            = "LINUX_CONTAINER"
    compute_type    = "BUILD_GENERAL1_SMALL"
    image           = var.codebuild_image
    privileged_mode = local.build_projects[each.key].privileged

    dynamic "environment_variable" {
      for_each = local.build_projects[each.key].env

      content {
        name  = environment_variable.value.name
        value = environment_variable.value.value
        type  = environment_variable.value.type
      }
    }
  }

  logs_config {
    cloudwatch_logs {
      group_name = aws_cloudwatch_log_group.codebuild[each.key].name
    }
  }
}

# ---------------------------------------------------------------------------
# CodePipeline
# ---------------------------------------------------------------------------
data "aws_iam_policy_document" "codepipeline_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["codepipeline.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "codepipeline" {
  name               = "${var.name_prefix}-codepipeline"
  assume_role_policy = data.aws_iam_policy_document.codepipeline_assume.json
}

data "aws_iam_policy_document" "codepipeline" {
  statement {
    sid       = "Artifacts"
    actions   = ["s3:GetObject", "s3:GetObjectVersion", "s3:PutObject", "s3:GetBucketVersioning", "s3:GetBucketLocation", "s3:ListBucket"]
    resources = [var.artifacts_bucket_arn, "${var.artifacts_bucket_arn}/${local.artifact_prefix}/*"]
  }

  statement {
    sid = "ReadSource"
    actions = [
      "codecommit:GetBranch",
      "codecommit:GetCommit",
      "codecommit:GetRepository",
      "codecommit:UploadArchive",
      "codecommit:GetUploadArchiveStatus",
      "codecommit:CancelUploadArchive",
      "codecommit:GitPull",
    ]
    resources = [aws_codecommit_repository.this.arn]
  }

  statement {
    sid       = "RunBuilds"
    actions   = ["codebuild:StartBuild", "codebuild:BatchGetBuilds"]
    resources = [for p in aws_codebuild_project.this : p.arn]
  }

  statement {
    sid       = "NotifyApprovers"
    actions   = ["sns:Publish"]
    resources = [var.alerts_topic_arn]
  }
}

resource "aws_iam_role_policy" "codepipeline" {
  name   = "codepipeline-least-privilege"
  role   = aws_iam_role.codepipeline.id
  policy = data.aws_iam_policy_document.codepipeline.json
}

resource "aws_codepipeline" "this" {
  name           = local.pipeline_name
  role_arn       = aws_iam_role.codepipeline.arn
  pipeline_type  = "V2"
  execution_mode = "QUEUED"

  artifact_store {
    type     = "S3"
    location = var.artifacts_bucket_name
  }

  stage {
    name = "Source"

    action {
      name             = "Commit"
      category         = "Source"
      owner            = "AWS"
      provider         = "CodeCommit"
      version          = "1"
      output_artifacts = ["source"]

      configuration = {
        RepositoryName       = aws_codecommit_repository.this.repository_name
        BranchName           = var.branch
        PollForSourceChanges = "false"
        # Full git clone so the AI review can diff the commit against its parent.
        OutputArtifactFormat = "CODEBUILD_CLONE_REF"
      }
    }
  }

  stage {
    name = "Review"

    action {
      name            = "Validate"
      category        = "Build"
      owner           = "AWS"
      provider        = "CodeBuild"
      version         = "1"
      input_artifacts = ["source"]
      run_order       = 1

      configuration = {
        ProjectName = aws_codebuild_project.this["validate"].name
      }
    }

    action {
      name             = "TerraformPlan"
      category         = "Build"
      owner            = "AWS"
      provider         = "CodeBuild"
      version          = "1"
      input_artifacts  = ["source"]
      output_artifacts = ["plan"]
      run_order        = 1

      configuration = {
        ProjectName = aws_codebuild_project.this["terraform_plan"].name
      }
    }

    action {
      name            = "AICodeReview"
      category        = "Build"
      owner           = "AWS"
      provider        = "CodeBuild"
      version         = "1"
      input_artifacts = ["source"]
      run_order       = 1

      configuration = {
        ProjectName = aws_codebuild_project.this["ai_code_review"].name
      }
    }
  }

  stage {
    name = "Approve"

    action {
      name     = "ManualReviewAndApproval"
      category = "Approval"
      owner    = "AWS"
      provider = "Manual"
      version  = "1"

      configuration = {
        NotificationArn = var.alerts_topic_arn
        CustomData      = "Check the AI code review email and the Validate and TerraformPlan logs for this commit before approving."
      }
    }
  }

  stage {
    name = "Build"

    action {
      name            = "BuildDbtImage"
      category        = "Build"
      owner           = "AWS"
      provider        = "CodeBuild"
      version         = "1"
      input_artifacts = ["source"]

      configuration = {
        ProjectName = aws_codebuild_project.this["build_image"].name
      }
    }
  }

  stage {
    name = "Deploy"

    action {
      name            = "TerraformApply"
      category        = "Build"
      owner           = "AWS"
      provider        = "CodeBuild"
      version         = "1"
      input_artifacts = ["source"]
      run_order       = 1

      configuration = {
        ProjectName = aws_codebuild_project.this["terraform_apply"].name
      }
    }

    action {
      name            = "RunDataPipeline"
      category        = "Build"
      owner           = "AWS"
      provider        = "CodeBuild"
      version         = "1"
      input_artifacts = ["source"]
      run_order       = 2

      configuration = {
        ProjectName = aws_codebuild_project.this["run_data_pipeline"].name
      }
    }
  }
}

# ---------------------------------------------------------------------------
# Start the pipeline on every push to the tracked branch
# ---------------------------------------------------------------------------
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

resource "aws_iam_role" "pipeline_trigger" {
  name               = "${var.name_prefix}-pipeline-trigger"
  assume_role_policy = data.aws_iam_policy_document.events_assume.json
}

data "aws_iam_policy_document" "pipeline_trigger" {
  statement {
    actions   = ["codepipeline:StartPipelineExecution"]
    resources = [aws_codepipeline.this.arn]
  }
}

resource "aws_iam_role_policy" "pipeline_trigger" {
  name   = "start-delivery-pipeline"
  role   = aws_iam_role.pipeline_trigger.id
  policy = data.aws_iam_policy_document.pipeline_trigger.json
}

resource "aws_cloudwatch_event_rule" "on_push" {
  name        = "${var.name_prefix}-start-delivery-on-push"
  description = "Start CodePipeline when ${var.branch} changes in ${var.repository_name}"

  event_pattern = jsonencode({
    source        = ["aws.codecommit"]
    "detail-type" = ["CodeCommit Repository State Change"]
    resources     = [aws_codecommit_repository.this.arn]
    detail = {
      event         = ["referenceCreated", "referenceUpdated"]
      referenceType = ["branch"]
      referenceName = [var.branch]
    }
  })
}

resource "aws_cloudwatch_event_target" "on_push" {
  rule      = aws_cloudwatch_event_rule.on_push.name
  target_id = "codepipeline"
  arn       = aws_codepipeline.this.arn
  role_arn  = aws_iam_role.pipeline_trigger.arn
}
