# Root module for the single "demo" environment. It only wires modules
# together; resources live in ../../modules.

module "buckets" {
  source = "../../modules/s3_bucket"
  # Keys only: the bucket settings object has expiration lists of different
  # lengths, so it cannot be converted to a map for for_each.
  for_each = toset(keys(local.buckets))

  bucket_name        = "${var.name_prefix}-${each.key}-${local.account_id}-${var.aws_region}"
  versioning_enabled = local.buckets[each.key].versioning
  expiration_rules   = local.buckets[each.key].expiration
  force_destroy      = var.allow_destroy_with_data
}

module "network" {
  source = "../../modules/network"

  name_prefix = var.name_prefix
}

module "data_catalog" {
  source = "../../modules/data_catalog"

  database_prefix           = local.catalog_prefix
  workgroup_name            = var.name_prefix
  query_results_bucket_name = module.buckets["athena-results"].bucket_name

  databases = {
    stage = {
      description = "Stage layer: Iceberg tables appended by the stage loader Lambda (schema evolves with the source)"
      bucket_name = module.buckets["stage"].bucket_name
    }
    bronze = {
      description = "Bronze layer (dbt): typed, deduplicated copies of Stage"
      bucket_name = module.buckets["curated"].bucket_name
    }
    silver = {
      description = "Silver layer (dbt): parsed, conformed, joined hourly facts"
      bucket_name = module.buckets["curated"].bucket_name
    }
    gold = {
      description = "Gold layer (dbt): reporting marts"
      bucket_name = module.buckets["curated"].bucket_name
    }
    elementary = {
      description = "Elementary observability tables: test results, metrics, dbt artifacts"
      bucket_name = module.buckets["curated"].bucket_name
    }
  }
}

module "observability" {
  source = "../../modules/observability"

  name_prefix        = var.name_prefix
  alert_email        = var.alert_email
  monthly_budget_usd = var.monthly_budget_usd
  log_retention_days = var.log_retention_days
}

module "ingestion" {
  source = "../../modules/ingestion"

  name_prefix               = var.name_prefix
  raw_bucket_name           = module.buckets["raw"].bucket_name
  raw_bucket_arn            = module.buckets["raw"].bucket_arn
  stage_bucket_name         = module.buckets["stage"].bucket_name
  stage_bucket_arn          = module.buckets["stage"].bucket_arn
  athena_results_bucket_arn = module.buckets["athena-results"].bucket_arn
  athena_workgroup_name     = module.data_catalog.workgroup_name
  athena_workgroup_arn      = module.data_catalog.workgroup_arn
  stage_database_name       = module.data_catalog.database_names["stage"]
  locations                 = var.locations
  nws_contact_email         = var.nws_contact_email
  retry_policy              = var.ingest_retry_policy
  ingest_source_dir         = "${local.lambda_src_dir}/ingest"
  stage_loader_source_dir   = "${local.lambda_src_dir}/stage_loader"
  build_dir                 = local.build_dir
  log_retention_days        = var.log_retention_days
}

module "dbt_runtime" {
  source = "../../modules/dbt_runtime"

  name_prefix                = var.name_prefix
  dbt_schema                 = local.catalog_prefix
  stage_database_name        = module.data_catalog.database_names["stage"]
  glue_database_prefix       = local.catalog_prefix
  athena_workgroup_name      = module.data_catalog.workgroup_name
  athena_workgroup_arn       = module.data_catalog.workgroup_arn
  stage_bucket_arn           = module.buckets["stage"].bucket_arn
  curated_bucket_name        = module.buckets["curated"].bucket_name
  curated_bucket_arn         = module.buckets["curated"].bucket_arn
  athena_results_bucket_name = module.buckets["athena-results"].bucket_name
  athena_results_bucket_arn  = module.buckets["athena-results"].bucket_arn
  artifacts_bucket_name      = module.buckets["artifacts"].bucket_name
  artifacts_bucket_arn       = module.buckets["artifacts"].bucket_arn
  ecr_force_delete           = var.allow_destroy_with_data
  log_retention_days         = var.log_retention_days
}

module "orchestration" {
  source = "../../modules/orchestration"

  name_prefix                = var.name_prefix
  ingest_function_arn        = module.ingestion.ingest_function_arn
  stage_loader_function_arn  = module.ingestion.stage_loader_function_arn
  cluster_arn                = module.dbt_runtime.cluster_arn
  task_definition_family     = module.dbt_runtime.task_definition_family
  container_name             = module.dbt_runtime.container_name
  task_role_arn              = module.dbt_runtime.task_role_arn
  execution_role_arn         = module.dbt_runtime.execution_role_arn
  subnet_ids                 = module.network.public_subnet_ids
  security_group_ids         = [module.network.task_security_group_id]
  event_bus_name             = module.observability.event_bus_name
  event_bus_arn              = module.observability.event_bus_arn
  event_source               = module.observability.event_source
  artifacts_bucket_name      = module.buckets["artifacts"].bucket_name
  artifacts_bucket_arn       = module.buckets["artifacts"].bucket_arn
  curated_bucket_arn         = module.buckets["curated"].bucket_arn
  athena_workgroup_name      = module.data_catalog.workgroup_name
  athena_workgroup_arn       = module.data_catalog.workgroup_arn
  athena_results_bucket_arn  = module.buckets["athena-results"].bucket_arn
  elementary_database_name   = module.data_catalog.database_names["elementary"]
  publish_results_source_dir = "${local.lambda_src_dir}/publish_results"
  build_dir                  = local.build_dir
  schedule_expression        = var.schedule_expression
  schedule_timezone          = var.schedule_timezone
  schedule_enabled           = var.schedule_enabled
  log_retention_days         = var.log_retention_days
}

module "cicd" {
  source = "../../modules/cicd"

  name_prefix                  = var.name_prefix
  repository_name              = var.repository_name
  artifacts_bucket_name        = module.buckets["artifacts"].bucket_name
  artifacts_bucket_arn         = module.buckets["artifacts"].bucket_arn
  terraform_version            = var.terraform_version
  terraform_state_bucket_name  = var.terraform_state_bucket_name
  terraform_state_key          = var.terraform_state_key
  ecr_repository_url           = module.dbt_runtime.ecr_repository_url
  ecr_repository_arn           = module.dbt_runtime.ecr_repository_arn
  image_tag_parameter_name     = module.dbt_runtime.image_tag_parameter_name
  image_tag_parameter_arn      = module.dbt_runtime.image_tag_parameter_arn
  state_machine_arn            = module.orchestration.state_machine_arn
  state_machine_name           = module.orchestration.state_machine_name
  alerts_topic_arn             = module.observability.alerts_topic_arn
  bedrock_inference_profile_id = var.bedrock_inference_profile_id
  log_retention_days           = var.log_retention_days

  # Values the pipeline passes back to Terraform as TF_VAR_<key>.
  pipeline_tf_vars = {
    alert_email                 = var.alert_email
    nws_contact_email           = var.nws_contact_email
    owner                       = var.owner
    terraform_state_bucket_name = var.terraform_state_bucket_name
  }
}

module "aiops_agents" {
  source = "../../modules/aiops_agents"

  name_prefix                  = var.name_prefix
  agents_source_dir            = "${local.lambda_src_dir}/agents"
  build_dir                    = local.build_dir
  bedrock_inference_profile_id = var.bedrock_inference_profile_id
  detection_threshold          = var.agent_detection_threshold
  rca_threshold                = var.agent_rca_threshold
  agents_enabled               = var.agents_enabled
  event_bus_name               = module.observability.event_bus_name
  event_bus_arn                = module.observability.event_bus_arn
  event_source                 = module.observability.event_source
  alerts_topic_arn             = module.observability.alerts_topic_arn
  artifacts_bucket_name        = module.buckets["artifacts"].bucket_name
  artifacts_bucket_arn         = module.buckets["artifacts"].bucket_arn
  stage_bucket_arn             = module.buckets["stage"].bucket_arn
  curated_bucket_arn           = module.buckets["curated"].bucket_arn
  athena_results_bucket_arn    = module.buckets["athena-results"].bucket_arn
  athena_workgroup_name        = module.data_catalog.workgroup_name
  athena_workgroup_arn         = module.data_catalog.workgroup_arn
  database_names               = module.data_catalog.database_names
  repository_name              = module.cicd.repository_name
  repository_arn               = module.cicd.repository_arn
  branch                       = module.cicd.branch
  log_retention_days           = var.log_retention_days
}
