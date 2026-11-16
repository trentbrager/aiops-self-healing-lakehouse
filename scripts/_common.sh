#!/usr/bin/env bash
# Shared settings for the demo scripts. Override any of these with env vars.
set -euo pipefail

NAME_PREFIX="${NAME_PREFIX:-aiops}"
AWS_REGION="${AWS_REGION:-us-east-1}"
export AWS_REGION

ACCOUNT_ID="${ACCOUNT_ID:-$(aws sts get-caller-identity --query Account --output text)}"
STATE_MACHINE_ARN="${STATE_MACHINE_ARN:-arn:aws:states:${AWS_REGION}:${ACCOUNT_ID}:stateMachine:${NAME_PREFIX}-pipeline}"
FAULT_PARAMETER="${FAULT_PARAMETER:-/${NAME_PREFIX}/ingest/fault-injection}"
OBSERVATION_LOG_GROUP="${OBSERVATION_LOG_GROUP:-/aws/events/${NAME_PREFIX}-observation-bus}"

# Start an execution and wait for it to finish. $1 = execution name, $2 = JSON input.
start_and_wait() {
  local name="$1" input="$2" arn status
  arn="$(aws stepfunctions start-execution \
    --state-machine-arn "${STATE_MACHINE_ARN}" \
    --name "${name}" \
    --input "${input}" \
    --query executionArn --output text)"
  echo "Started ${arn}"
  while true; do
    status="$(aws stepfunctions describe-execution --execution-arn "${arn}" --query status --output text)"
    printf '%s %s\n' "$(date +%T)" "${status}"
    [[ "${status}" == "RUNNING" ]] || break
    sleep 20
  done
  aws stepfunctions describe-execution --execution-arn "${arn}" --query '{status:status,output:output,error:error,cause:cause}'
}
