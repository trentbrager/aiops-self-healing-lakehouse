# Setup guide

This walks from an empty AWS account to a running daily pipeline. Budget about 60 to 90 minutes the first time, most of it waiting on the first CodePipeline run.

Commands assume a bash shell (macOS, Linux, WSL, or Git Bash on Windows) run from the repository root unless a step says otherwise.

## 0. Prerequisites

| Tool | Notes |
|---|---|
| AWS account | Personal account, region `us-east-1`. Use an IAM Identity Center user or IAM user with `AdministratorAccess` for the first deploy only. |
| AWS CLI v2 | `aws --version` |
| Terraform | 1.10 or newer (1.16.5 matches CI). `terraform version` |
| uv | Manages Python 3.12 and every dev tool from `uv.lock`. Install: `curl -LsSf https://astral.sh/uv/install.sh \| sh` |
| git | `git-remote-codecommit` comes with the uv environment and lets git push to CodeCommit with your AWS credentials. |
| Docker | Optional. CodeBuild builds the dbt image; you only need Docker to test the image locally. |

Set your AWS profile for every terminal you use:

```bash
export AWS_PROFILE=<your-profile>
export AWS_REGION=us-east-1
aws sts get-caller-identity
```

Confirm the AWS SDK for pandas Lambda layer version exists in the region (the stage loader uses it):

```bash
aws ssm get-parameter --name /aws/service/aws-sdk-pandas/3.18.0/py3.12/x86_64/layer-arn --query Parameter.Value --output text
```

If that fails, list the available versions and set `aws_sdk_pandas_version` in the `module "ingestion"` block of `infra/environments/demo/main.tf`:

```bash
aws ssm get-parameters-by-path --path /aws/service/aws-sdk-pandas --recursive --query "Parameters[?contains(Name,'py3.12/x86_64')].Name" --output text
```

## 1. Create the repo and install tooling

```bash
unzip aiops-self-healing-lakehouse.zip && cd aiops-self-healing-lakehouse
git init -b main
uv sync --locked                        # creates .venv with Python 3.12 and all dev tools
source .venv/bin/activate               # puts dbt, ruff, sqlfluff, git-remote-codecommit on PATH
pre-commit install
pytest -q                               # 22 tests should pass
```

## 2. Bootstrap remote state (once)

```bash
cd infra/bootstrap
terraform init
terraform apply
terraform output -raw backend_hcl > ../environments/demo/backend.hcl
cd ../..
```

`infra/bootstrap/terraform.tfstate` stays on your machine (git-ignored). Keep it; you need it only if you ever change or remove the state bucket.

## 3. Personal values

```bash
cp infra/environments/demo/personal.auto.tfvars.example infra/environments/demo/personal.auto.tfvars
```

Edit `personal.auto.tfvars`:

- `owner`: your name (used as a tag)
- `alert_email`: where anomaly, approval, and budget emails go
- `nws_contact_email`: sent in the NWS `User-Agent` header, which NWS asks for
- `terraform_state_bucket_name`: the `state_bucket_name` output from step 2

This file is git-ignored. The first apply copies these values into SSM Parameter Store (SecureString) so CodePipeline can pass them to Terraform without committing them.

## 4. First deploy (local apply)

```bash
terraform fmt -recursive infra          # CI fails on unformatted files
make validate                           # terraform validate for every module
cd infra/environments/demo
terraform init -backend-config=backend.hcl
terraform plan -out=tfplan
terraform apply tfplan
cd ../../..
```

Then:

1. **Confirm the SNS subscription.** AWS emails `alert_email` a "Subscription Confirmation" link. Click it, or no anomaly or approval emails arrive.
2. **Commit the provider lock file.** `terraform init` created `infra/environments/demo/.terraform.lock.hcl` (and one in `infra/bootstrap`). Commit both so CI uses the same provider builds.

CodePipeline runs once as soon as it is created and fails at Source because the repository is still empty. That failure is expected.

## 5. Push to CodeCommit (and GitHub)

```bash
git add .
git commit -m "Phase 1: lakehouse environment"
git remote add origin codecommit::us-east-1://aiops-self-healing-lakehouse
git push -u origin main
```

The class deliverable needs a GitHub link, so add GitHub as a second push target. One `git push` then updates both:

```bash
git remote set-url --add --push origin codecommit::us-east-1://aiops-self-healing-lakehouse
git remote set-url --add --push origin git@github.com:<you>/aiops-self-healing-lakehouse.git
git push origin main
```

## 6. Watch the delivery pipeline

The push starts `aiops-delivery` in CodePipeline:

1. **Review**: `Validate`, `TerraformPlan`, and `AICodeReview` run in parallel. Open the TerraformPlan logs to see what will change.
2. **Approve**: you get an approval email. Approve in the console, or:
   ```bash
   aws codepipeline get-pipeline-state --name aiops-delivery \
     --query "stageStates[?stageName=='Approve'].actionStates[0].latestExecution.token" --output text
   aws codepipeline put-approval-result --pipeline-name aiops-delivery --stage-name Approve \
     --action-name ManualReviewAndApproval --token <token> \
     --result summary="Reviewed plan and checks",status=Approved
   ```
3. **Build**: builds the dbt image (about 5 minutes the first time) and records its tag in SSM.
4. **Deploy**: `TerraformApply` points the ECS task definition at the new image, then `RunDataPipeline` runs the full pipeline once. This first run creates the Stage tables and every dbt model.

## 7. Backfill air quality history

Elementary needs history before it can flag anomalies. Open-Meteo can return up to 92 days:

```bash
scripts/backfill_air_quality.sh 92
```

NWS has no history endpoint. Its history grows with each daily run, and its daily-bucket anomaly tests start judging after 7 days of data.

## 8. Verify

```bash
scripts/show_events.sh 120                 # run summaries and any anomaly events
aws athena list-table-metadata --catalog-name AwsDataCatalog --database-name aiops_gold --work-group aiops \
  --query "TableMetadataList[].Name"
```

In the Athena console, pick workgroup `aiops` and try:

```sql
select * from aiops_gold.fct_city_daily_conditions order by condition_date desc limit 20;
select * from aiops_gold.fct_pipeline_health_daily order by ingest_date desc;
select test_short_name, table_name, column_name, status, test_results_description
from aiops_elementary.elementary_test_results
order by detected_at desc limit 50;
```

Each run also uploads an Elementary HTML report to `s3://aiops-artifacts-<account>-us-east-1/dbt-runs/<run_id>/elementary_report.html`.

## 9. Day-to-day

- The pipeline runs daily at 6:00 America/Chicago. Change `schedule_expression` in `terraform.tfvars` and push.
- Run it now: `scripts/run_pipeline.sh` (or `--skip-ingest` to rebuild dbt only).
- Every change goes through git and CodePipeline. Local `terraform apply` is for bootstrap and break-glass fixes; it reads the deployed image tag from SSM, so it never rolls the image back.

### Run dbt locally

```bash
eval "$(make -s dbt-env)"        # exports DBT_* settings from terraform outputs
cd dbt
dbt deps
dbt build --select silver
```

Your local AWS credentials need Athena, Glue, and S3 access (your admin profile has it). Without activating the venv, prefix commands with `uv run`, for example `uv run dbt build`.

### Adding or upgrading a tool

```bash
uv add --group dev <package>        # updates pyproject.toml and uv.lock
uv lock --upgrade-package dbt-core  # bump one package
```

If you bump dbt, dbt-athena, or Elementary, change `docker/dbt-runner/requirements.txt` to the same versions.

## 9a. Phase 2: turn on the agents

**Check Bedrock access.** The account must be able to call the model in `bedrock_inference_profile_id`:

```bash
AWS_PAGER="" aws bedrock-runtime converse --region us-east-1 \
  --model-id us.anthropic.claude-sonnet-4-6 \
  --messages '[{"role":"user","content":[{"text":"Reply with OK"}]}]' \
  --query "output.message.content[0].text"
```

`OK` means you are ready. `AccessDeniedException` means the account cannot use that model: try another profile from `aws bedrock list-inference-profiles` and set `bedrock_inference_profile_id` in `terraform.tfvars`.

**Deploy Phase 2 with a local apply first.** The pipeline cannot deploy this change by itself: the old `AICodeReview` project has no Bedrock access and the old Source action has no git history, so the new review would fail before anything is applied. Apply once from your machine:

```bash
uv sync --locked && make test
terraform fmt -recursive infra && make validate
make plan && make apply
```

After that, pushes go through the pipeline as usual.

**Merged agent PRs live in CodeCommit first.** When you merge an agent pull request in the CodeCommit console, pull it and push so GitHub has it too:

```bash
git pull origin main && git push origin main
```

## 10. Tear down (after the class)

```bash
# 1. Allow deleting non-empty buckets and the ECR repo
echo 'allow_destroy_with_data = true' >> infra/environments/demo/personal.auto.tfvars
cd infra/environments/demo
terraform apply            # updates force_destroy settings
terraform destroy
# 2. dbt-created tables live in Glue databases Terraform owns; destroy removes the databases.
# 3. Remove the state bucket last: delete prevent_destroy in infra/bootstrap/main.tf, empty the bucket, then destroy.
```

## Troubleshooting

| Symptom | Fix |
|---|---|
| Validate fails on `terraform fmt` | Run `terraform fmt -recursive infra`, commit, push. |
| Stage loader: `AccessDeniedException` from Lake Formation | The account uses Lake Formation permissions for new databases. In Lake Formation settings, enable "Use only IAM access control" for new databases, or grant the Lambda and dbt roles access. |
| NWS calls return 403 | NWS wants a real contact in the User-Agent. Check `nws_contact_email`. |
| No emails arrive | Confirm the SNS subscription (step 4). |
| AICodeReview fails with `ModelAccessError` or AccessDenied | The account cannot call the model. Run the Bedrock check in step 9a and change `bedrock_inference_profile_id`. |
| AICodeReview blocks a commit you know is fine | Fix the finding, or commit again with `[skip-ai-review]` in the message. The email still arrives. |
| No `aiops-agents` execution after an anomaly | Check that the run event had `anomaly_count > 0` (`scripts/show_events.sh`) and that `agents_enabled` is true. |
| `RunDataPipeline` fails on the first deploy | Open the Step Functions execution, find the failed state, and check its CloudWatch log group (`/aws/lambda/aiops-*` or `/ecs/aiops-dbt`). |
