#!/usr/bin/env bash
# One-off: load ~92 days of Open-Meteo air quality history so Elementary has a
# training baseline on day one. NWS has no history endpoint, so it is skipped.
# The execution name starts with "backfill-", which dbt volume tests exclude.
#   scripts/backfill_air_quality.sh [days]   (default 92, maximum 92)
source "$(dirname "$0")/_common.sh"

days="${1:-92}"
if (( days < 1 || days > 92 )); then
  echo "days must be between 1 and 92" >&2
  exit 1
fi

start_and_wait "backfill-$(date -u +%Y%m%dT%H%M%S)" \
  "{\"trigger\":\"backfill\",\"ingest_options\":{\"sources\":[\"air_quality_hourly\"],\"air_quality_past_days\":${days}}}"
