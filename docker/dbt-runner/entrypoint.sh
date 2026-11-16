#!/usr/bin/env bash
# Run dbt build for one pipeline run and publish the artifacts the
# publish-results Lambda reads:
#   s3://$ARTIFACTS_BUCKET/dbt-runs/$RUN_ID/status.json
#   s3://$ARTIFACTS_BUCKET/dbt-runs/$RUN_ID/run_results.json
#   s3://$ARTIFACTS_BUCKET/dbt-runs/$RUN_ID/elementary_report.html (best effort)
#
# Exit codes: dbt returns 1 when models or tests fail and 2 on an unhandled
# error. Test and model failures are data for the AIOps loop, so this script
# exits 0 for dbt exit code 1 and propagates only code 2 (crash).
set -uo pipefail

RUN_ID="${RUN_ID:-manual-$(date -u +%Y%m%dT%H%M%SZ)}"
DBT_TARGET="${DBT_TARGET:-aws}"
DBT_COMMAND="${DBT_COMMAND:-build}"
ELEMENTARY_REPORT="${ELEMENTARY_REPORT:-true}"
PREFIX="dbt-runs/${RUN_ID}"

log() { printf '%s run_id=%s %s\n' "$(date -u +%FT%TZ)" "$RUN_ID" "$*"; }

upload() {
  # $1 local file, $2 key suffix. Uses Python/boto3 because the image has no AWS CLI.
  python - "$1" "$2" <<'PY'
import os, sys, boto3
path, key = sys.argv[1], sys.argv[2]
if os.path.exists(path):
    boto3.client("s3").upload_file(path, os.environ["ARTIFACTS_BUCKET"], f"dbt-runs/{os.environ['RUN_ID']}/{key}")
PY
}
export RUN_ID

started_at="$(date -u +%FT%TZ)"
log "starting dbt ${DBT_COMMAND} target=${DBT_TARGET}"

dbt "${DBT_COMMAND}" --target "${DBT_TARGET}"
dbt_exit_code=$?
finished_at="$(date -u +%FT%TZ)"
log "dbt finished exit_code=${dbt_exit_code}"

if [[ "${ELEMENTARY_REPORT}" == "true" ]]; then
  log "generating Elementary report"
  if edr report --profiles-dir "${DBT_PROFILES_DIR}" --project-dir "${DBT_PROJECT_DIR}" \
       --file-path /tmp/elementary_report.html --open-browser false >/tmp/edr.log 2>&1; then
    upload /tmp/elementary_report.html elementary_report.html
  else
    log "Elementary report failed (non-fatal); tail of log:"
    tail -n 20 /tmp/edr.log || true
  fi
fi

python - "$dbt_exit_code" "$started_at" "$finished_at" <<'PY'
import json, os, sys
exit_code, started_at, finished_at = int(sys.argv[1]), sys.argv[2], sys.argv[3]
invocation_id = None
try:
    with open("target/run_results.json") as fh:
        invocation_id = json.load(fh)["metadata"]["invocation_id"]
except (OSError, KeyError, ValueError):
    pass
status = {
    "run_id": os.environ["RUN_ID"],
    "trigger": os.environ.get("PIPELINE_TRIGGER", "unknown"),
    "dbt_command": os.environ.get("DBT_COMMAND", "build"),
    "dbt_exit_code": exit_code,
    "invocation_id": invocation_id,
    "started_at": started_at,
    "finished_at": finished_at,
}
with open("/tmp/status.json", "w") as fh:
    json.dump(status, fh)
print(json.dumps(status))
PY

upload target/run_results.json run_results.json
upload /tmp/status.json status.json
log "artifacts uploaded to s3://${ARTIFACTS_BUCKET}/${PREFIX}/"

if [[ "${dbt_exit_code}" -ge 2 ]]; then
  exit "${dbt_exit_code}"
fi
exit 0
