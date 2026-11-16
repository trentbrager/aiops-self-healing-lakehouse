#!/usr/bin/env bash
# Run the data pipeline now and wait for it.
#   scripts/run_pipeline.sh               # full run (ingest -> Stage -> dbt -> publish)
#   scripts/run_pipeline.sh --skip-ingest # rebuild dbt from existing Stage data only
source "$(dirname "$0")/_common.sh"

skip_ingest=false
[[ "${1:-}" == "--skip-ingest" ]] && skip_ingest=true

start_and_wait "manual-$(date -u +%Y%m%dT%H%M%S)" \
  "{\"trigger\":\"manual\",\"skip_ingest\":${skip_ingest}}"
