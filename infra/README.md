# Infrastructure

| Stack | State | Purpose |
|---|---|---|
| `bootstrap/` | local file | Creates the remote state bucket. Run once. |
| `environments/demo/` | S3 (`aiops/demo/terraform.tfstate`) | The only environment. Calls every module below. |

## Modules

| Module | Creates | Key inputs | Key outputs |
|---|---|---|---|
| `s3_bucket` | One hardened bucket: public access block, owner-enforced, SSE-S3, TLS-only policy, lifecycle | `bucket_name`, `versioning_enabled`, `expiration_rules` | `bucket_name`, `bucket_arn` |
| `network` | VPC, 2 public subnets, IGW, locked default SG, egress-only task SG | `name_prefix`, `cidr_block` | `public_subnet_ids`, `task_security_group_id` |
| `data_catalog` | Glue databases (Stage, Bronze, Silver, Gold, Elementary), Athena workgroup (engine v3, scan cap) | `databases`, `workgroup_name` | `database_names`, `workgroup_name` |
| `observability` | Observation Bus, archive, log routing, SNS alerts, monthly budget | `alert_email`, `monthly_budget_usd` | `event_bus_name`, `alerts_topic_arn` |
| `ingestion` | Ingest Lambda, stage loader Lambda, fault-injection parameter | `locations`, `retry_policy`, bucket and catalog names | function ARNs, `fault_parameter_name` |
| `dbt_runtime` | ECR repo, ECS cluster, task definition, task and execution roles, image-tag parameter | `dbt_schema`, bucket ARNs, `glue_database_names` | `cluster_arn`, `task_definition_family`, `ecr_repository_url` |
| `orchestration` | Publish-results Lambda, Step Functions state machine, daily schedule | function ARNs, ECS settings, bus | `state_machine_arn` |
| `cicd` | CodeCommit repo, six CodeBuild projects, CodePipeline V2, push trigger, pipeline TF_VAR parameters | `pipeline_tf_vars`, state bucket, image settings | `repository_grc_url`, `pipeline_name` |

## Naming

- AWS resources: `<name_prefix>-<purpose>`, for example `aiops-ingest`, `aiops-pipeline`.
- Buckets: `<name_prefix>-<purpose>-<account_id>-<region>`.
- Glue databases: `<name_prefix>_<layer>` (underscores for Athena), for example `aiops_bronze`.
- IAM roles start with the prefix, which is what scopes the pipeline's IAM permissions.

## Changing infrastructure

Edit, run `make fmt lint validate`, commit, push. The pipeline plans in Review, waits for approval, and applies in Deploy. Run `terraform apply` locally only for bootstrap or a break-glass fix.
