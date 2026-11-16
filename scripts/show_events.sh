#!/usr/bin/env bash
# Print recent Observation Bus events (what the AIOps agents will receive).
#   scripts/show_events.sh [minutes]   (default 60)
source "$(dirname "$0")/_common.sh"

minutes="${1:-60}"
start_ms=$(( ($(date +%s) - minutes * 60) * 1000 ))

aws logs filter-log-events \
  --log-group-name "${OBSERVATION_LOG_GROUP}" \
  --start-time "${start_ms}" \
  --query 'events[].message' --output text \
  | tr '\t' '\n' \
  | python3 "$(dirname "$0")/format_events.py"
