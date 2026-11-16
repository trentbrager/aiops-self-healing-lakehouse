# Terraform owns the Glue databases and the Athena workgroup. Table schemas
# are owned by the tools that write them: the stage loader Lambda evolves
# Stage tables, and dbt creates Bronze/Silver/Gold/Elementary tables. Keeping
# table schemas out of Terraform prevents plans from reverting schema
# evolution that the pipeline performs on purpose.

resource "aws_glue_catalog_database" "this" {
  for_each = var.databases

  name         = "${var.database_prefix}_${each.key}"
  description  = each.value.description
  location_uri = "s3://${each.value.bucket_name}/${var.database_prefix}_${each.key}/"
}

resource "aws_athena_workgroup" "this" {
  name          = var.workgroup_name
  description   = "Workgroup for dbt, the stage loader, and pipeline result queries"
  force_destroy = true

  configuration {
    enforce_workgroup_configuration    = true
    publish_cloudwatch_metrics_enabled = true
    bytes_scanned_cutoff_per_query     = var.bytes_scanned_cutoff_per_query

    engine_version {
      selected_engine_version = "Athena engine version 3"
    }

    result_configuration {
      output_location = "s3://${var.query_results_bucket_name}/results/"

      encryption_configuration {
        encryption_option = "SSE_S3"
      }
    }
  }
}
