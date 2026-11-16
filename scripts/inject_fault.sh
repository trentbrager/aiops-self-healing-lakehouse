#!/usr/bin/env bash
# Flip the fault injection switch read by the ingest Lambda.
#   scripts/inject_fault.sh schema_drift [nws_hourly_forecast|air_quality_hourly|all]
#   scripts/inject_fault.sh null_spike   [source] [null_fraction]
#   scripts/inject_fault.sh api_timeout  [source]
#   scripts/inject_fault.sh none                    # back to normal
#   scripts/inject_fault.sh status                  # show the current setting
source "$(dirname "$0")/_common.sh"

mode="${1:?usage: inject_fault.sh <none|schema_drift|null_spike|api_timeout|status> [source] [null_fraction]}"
source_name="${2:-all}"
fraction="${3:-0.7}"

if [[ "${mode}" == "status" ]]; then
  aws ssm get-parameter --name "${FAULT_PARAMETER}" --query Parameter.Value --output text
  exit 0
fi

case "${mode}" in
  none | schema_drift | null_spike | api_timeout) ;;
  *) echo "unknown mode: ${mode}" >&2; exit 1 ;;
esac
case "${source_name}" in
  all | nws_hourly_forecast | air_quality_hourly) ;;
  *) echo "unknown source: ${source_name}" >&2; exit 1 ;;
esac

value="{\"mode\":\"${mode}\",\"source\":\"${source_name}\",\"null_fraction\":${fraction}}"
aws ssm put-parameter --name "${FAULT_PARAMETER}" --type String --overwrite --value "${value}" >/dev/null
echo "Fault injection set to ${value}"
echo "It takes effect on the next pipeline run (scripts/run_pipeline.sh)."
