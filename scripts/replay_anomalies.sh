#!/usr/bin/env bash
# Replay archived Observation Bus events, for testing the AIOps agents
# without running the whole data pipeline again.
#   scripts/replay_anomalies.sh 2026-11-27T14:00:00Z 2026-11-27T15:00:00Z
# Every archived run event in the window with anomaly_count > 0 starts the
# aiops-agents state machine again.
source "$(dirname "$0")/_common.sh"

start="${1:?usage: replay_anomalies.sh <start ISO-8601 UTC> <end ISO-8601 UTC>}"
end="${2:?usage: replay_anomalies.sh <start ISO-8601 UTC> <end ISO-8601 UTC>}"
bus_arn="arn:aws:events:${AWS_REGION}:${ACCOUNT_ID}:event-bus/${NAME_PREFIX}-observation-bus"
archive_arn="arn:aws:events:${AWS_REGION}:${ACCOUNT_ID}:archive/${NAME_PREFIX}-observation-archive"
name="${NAME_PREFIX}-replay-$(date +%Y%m%dT%H%M%S)"

aws events start-replay \
  --replay-name "${name}" \
  --event-source-arn "${archive_arn}" \
  --event-start-time "${start}" \
  --event-end-time "${end}" \
  --destination "{\"Arn\":\"${bus_arn}\"}" \
  --query '{replay:ReplayArn,state:State}'
echo "Watch it with: aws events describe-replay --replay-name ${name}"
