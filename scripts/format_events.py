"""Pretty-print Observation Bus events read from stdin (one JSON event per line)."""

import json
import sys

for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    event = json.loads(line)
    detail = event.get("detail", {})
    print(
        f"{event.get('time')}  {event.get('detail-type', ''):<24} "
        f"class={detail.get('anomaly_class', '-'):<14} run={detail.get('run_id')}  {detail.get('summary', '')}"
    )
