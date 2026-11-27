#!/usr/bin/env bash
# Show recent aiops-agents executions and the path each one took.
#   scripts/show_agents.sh [count]   (default 5)
source "$(dirname "$0")/_common.sh"

count="${1:-5}"
agents_arn="arn:aws:states:${AWS_REGION}:${ACCOUNT_ID}:stateMachine:${NAME_PREFIX}-agents"

for arn in $(aws stepfunctions list-executions --state-machine-arn "${agents_arn}" \
  --max-results "${count}" --query 'executions[].executionArn' --output text); do
  echo "== ${arn##*:}"
  aws stepfunctions get-execution-history --execution-arn "${arn}" \
    --query 'events[?type==`TaskStateEntered` || type==`ChoiceStateEntered`].stateEnteredEventDetails.name' \
    --output text | tr '\t' ' '
done
