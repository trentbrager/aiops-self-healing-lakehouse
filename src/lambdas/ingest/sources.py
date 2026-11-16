"""Source API clients: NWS hourly forecast and Open-Meteo Air Quality."""

from __future__ import annotations

import random
import urllib.parse
from dataclasses import dataclass, replace
from typing import Any

from retry import FetchResult, RetryPolicy, get_json

NWS_BASE_URL = "https://api.weather.gov"
AIR_QUALITY_URL = "https://air-quality-api.open-meteo.com/v1/air-quality"
AIR_QUALITY_HOURLY_VARIABLES = [
    "pm10",
    "pm2_5",
    "carbon_monoxide",
    "nitrogen_dioxide",
    "ozone",
    "us_aqi",
    "us_aqi_pm2_5",
]

# Source keys double as Stage table names.
NWS_SOURCE = "nws_hourly_forecast"
AIR_QUALITY_SOURCE = "air_quality_hourly"
ALL_SOURCES = (NWS_SOURCE, AIR_QUALITY_SOURCE)

# /points lookups rarely change; cache them for the life of the container.
_POINTS_CACHE: dict[str, dict[str, Any]] = {}


@dataclass(frozen=True)
class Location:
    id: str
    name: str
    latitude: float
    longitude: float


@dataclass
class SourceResult:
    source: str
    location: Location
    fetch: FetchResult
    request_url: str
    payload: dict[str, Any] | None
    calls: list[FetchResult]


def _merge_calls(calls: list[FetchResult]) -> FetchResult:
    """Collapse a multi-call fetch into one result for auditing."""
    last = calls[-1]
    return replace(
        last,
        attempts=sum(c.attempts for c in calls),
        latency_ms=sum(c.latency_ms for c in calls),
        attempt_log=[entry | {"url": c.url} for c in calls for entry in c.attempt_log],
    )


def fetch_nws(location: Location, user_agent: str, policy: RetryPolicy, rng: random.Random) -> SourceResult:
    headers = {"User-Agent": user_agent, "Accept": "application/geo+json"}
    point_key = f"{location.latitude:.4f},{location.longitude:.4f}"
    points_url = f"{NWS_BASE_URL}/points/{point_key}"
    calls: list[FetchResult] = []

    point = _POINTS_CACHE.get(point_key)
    if point is None:
        points_fetch = get_json(points_url, headers, policy, rng)
        calls.append(points_fetch)
        if not points_fetch.ok:
            return SourceResult(NWS_SOURCE, location, _merge_calls(calls), points_url, None, calls)
        point = points_fetch.body["properties"]
        _POINTS_CACHE[point_key] = point

    forecast_url = point["forecastHourly"]
    forecast_fetch = get_json(forecast_url, headers, policy, rng)
    calls.append(forecast_fetch)

    payload = None
    if forecast_fetch.ok:
        payload = forecast_fetch.body
        # Keep the grid identity with the forecast so Stage rows are self-describing.
        payload["_point"] = {
            "gridId": point.get("gridId"),
            "gridX": point.get("gridX"),
            "gridY": point.get("gridY"),
            "timeZone": point.get("timeZone"),
            "radarStation": point.get("radarStation"),
            "relativeCity": point.get("relativeLocation", {}).get("properties", {}).get("city"),
            "relativeState": point.get("relativeLocation", {}).get("properties", {}).get("state"),
        }

    return SourceResult(NWS_SOURCE, location, _merge_calls(calls), forecast_url, payload, calls)


def air_quality_url(location: Location, past_days: int, forecast_days: int) -> str:
    query = urllib.parse.urlencode(
        {
            "latitude": location.latitude,
            "longitude": location.longitude,
            "hourly": ",".join(AIR_QUALITY_HOURLY_VARIABLES),
            "timezone": "GMT",
            "past_days": past_days,
            "forecast_days": forecast_days,
        }
    )
    return f"{AIR_QUALITY_URL}?{query}"


def fetch_air_quality(
    location: Location, policy: RetryPolicy, rng: random.Random, past_days: int, forecast_days: int
) -> SourceResult:
    url = air_quality_url(location, past_days, forecast_days)
    fetch = get_json(url, {"Accept": "application/json"}, policy, rng)
    return SourceResult(AIR_QUALITY_SOURCE, location, fetch, url, fetch.body if fetch.ok else None, [fetch])
