#!/usr/bin/env bash
# Drop a leftover column from a Stage Iceberg table, then record the clean
# schema with one dbt run while the AIOps agents are paused.
#
#   scripts/reset_stage_column.sh air_quality_hourly pm25
#
# Why: Stage tables evolve with the source and never drop columns. After a
# schema drift test, the renamed column (for example pm25) stays in Stage, so
# the next drift no longer changes the schema and only a null spike fires.
# Dropping it makes the next drift look like a fresh rename again.
#
# The dbt run here will flag "column removed" once. The agents' start rule is
# disabled during the run so that cleanup does not open a pull request.
source "$(dirname "$0")/_common.sh"

table="${1:?usage: reset_stage_column.sh <stage table> <column>}"
column="${2:?usage: reset_stage_column.sh <stage table> <column>}"
[[ "${table}" =~ ^[a-z0-9_]+$ && "${column}" =~ ^[a-z0-9_]+$ ]] || { echo "bad table or column name" >&2; exit 1; }

STAGE_DATABASE="${STAGE_DATABASE:-${NAME_PREFIX}_stage}"
WORKGROUP="${ATHENA_WORKGROUP:-${NAME_PREFIX}}"
RULE="${NAME_PREFIX}-start-agents"
BUS="${NAME_PREFIX}-observation-bus"

fault="$(aws ssm get-parameter --name "${FAULT_PARAMETER}" --query Parameter.Value --output text)"
if [[ "${fault}" != *'"mode":"none"'* ]]; then
  echo "The fault switch is on (${fault}). Run scripts/inject_fault.sh none first." >&2
  exit 1
fi

echo "Pausing the agents (${RULE})"
aws events disable-rule --name "${RULE}" --event-bus-name "${BUS}"
trap 'echo "Re-enabling the agents (${RULE})"; aws events enable-rule --name "${RULE}" --event-bus-name "${BUS}"' EXIT

echo "Dropping ${STAGE_DATABASE}.${table}.${column}"
qid="$(aws athena start-query-execution --work-group "${WORKGROUP}" \
  --query-string "ALTER TABLE \`${STAGE_DATABASE}\`.\`${table}\` DROP COLUMN \`${column}\`" \
  --query QueryExecutionId --output text)"
while true; do
  state="$(aws athena get-query-execution --query-execution-id "${qid}" --query QueryExecution.Status.State --output text)"
  [[ "${state}" == "QUEUED" || "${state}" == "RUNNING" ]] || break
  sleep 2
done
if [[ "${state}" != "SUCCEEDED" ]]; then
  aws athena get-query-execution --query-execution-id "${qid}" --query QueryExecution.Status.StateChangeReason --output text >&2
  exit 1
fi

echo "Recording the clean schema with a dbt-only run (Elementary will note the removed column once)"
start_and_wait "reset-$(date -u +%Y%m%dT%H%M%S)" '{"trigger":"manual","skip_ingest":true}'
echo "Done. The next ${column} drift will be detected as a schema change again."
