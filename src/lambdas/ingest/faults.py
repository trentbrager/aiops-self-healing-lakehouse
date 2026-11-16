"""Fault injection for the live demo.

The demo flips an SSM parameter to make the upstream sources misbehave in
the three ways the AutonomETL paper studies:

- schema_drift: the producer renames a field and adds a new one
- null_spike:   a large share of values arrive as null
- api_timeout:  requests time out until retries are exhausted

Payload faults are applied after a successful fetch and before landing, so
the raw zone looks exactly like a misbehaving upstream producer.
"""

from __future__ import annotations

import json
import random
from dataclasses import dataclass
from typing import Any

from sources import AIR_QUALITY_SOURCE, ALL_SOURCES, NWS_SOURCE

VALID_MODES = {"none", "schema_drift", "null_spike", "api_timeout"}
# A request timeout this small fails before any TCP handshake completes.
FORCED_TIMEOUT_SECONDS = 0.001


@dataclass(frozen=True)
class FaultConfig:
    mode: str = "none"
    source: str = "all"
    null_fraction: float = 0.7

    def applies_to(self, source: str) -> bool:
        return self.mode != "none" and self.source in ("all", source)

    def as_dict(self) -> dict[str, Any]:
        return {"mode": self.mode, "source": self.source, "null_fraction": self.null_fraction}


def parse_fault_config(raw: str | None) -> FaultConfig:
    """Parse the SSM value. Anything invalid falls back to no fault."""
    if not raw:
        return FaultConfig()
    try:
        data = json.loads(raw)
    except json.JSONDecodeError:
        return FaultConfig()
    mode = data.get("mode", "none")
    source = data.get("source", "all")
    if mode not in VALID_MODES or source not in {"all", *ALL_SOURCES}:
        return FaultConfig()
    fraction = float(data.get("null_fraction", 0.7))
    return FaultConfig(mode=mode, source=source, null_fraction=min(max(fraction, 0.0), 1.0))


def apply_payload_fault(source: str, payload: dict[str, Any], fault: FaultConfig, seed: str) -> dict[str, Any]:
    """Mutate a fetched payload in place according to the fault mode."""
    if not fault.applies_to(source) or fault.mode not in ("schema_drift", "null_spike"):
        return payload
    rng = random.Random(f"{seed}:{source}")

    if source == NWS_SOURCE:
        periods = payload.get("properties", {}).get("periods", [])
        if fault.mode == "schema_drift":
            for period in periods:
                # Upstream renames a field and starts sending a new one.
                period["forecastSummary"] = period.pop("shortForecast", None)
                period["windGust"] = "up to 25 mph"
        else:
            for period in periods:
                if rng.random() < fault.null_fraction:
                    period["temperature"] = None
                    period["shortForecast"] = None

    elif source == AIR_QUALITY_SOURCE:
        hourly = payload.get("hourly", {})
        units = payload.get("hourly_units", {})
        if fault.mode == "schema_drift":
            if "pm2_5" in hourly:
                hourly["pm25"] = hourly.pop("pm2_5")
            if "pm2_5" in units:
                units["pm25"] = units.pop("pm2_5")
        else:
            for variable in ("pm2_5", "us_aqi"):
                values = hourly.get(variable, [])
                hourly[variable] = [None if rng.random() < fault.null_fraction else v for v in values]

    return payload
