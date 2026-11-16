import json


def envelope(source, payload):
    return {
        "_meta": {
            "run_id": "run-1",
            "source": source,
            "location_id": "st_paul",
            "location_name": "St. Paul, MN",
            "ingested_at": "2026-11-16T12:00:00+00:00",
            "ingest_date": "2026-11-16",
        },
        "payload": payload,
    }


def test_to_snake(load_lambda_module):
    flatten = load_lambda_module("stage_loader", "flatten")
    assert flatten.to_snake("windDirection") == "wind_direction"
    assert flatten.to_snake("probabilityOfPrecipitation") == "probability_of_precipitation"
    assert flatten.to_snake("pm2_5") == "pm2_5"
    assert flatten.to_snake("isDaytime") == "is_daytime"


def test_flatten_nws_keeps_strings_and_units(load_lambda_module, fixture_json):
    flatten = load_lambda_module("stage_loader", "flatten")
    rows = flatten.flatten_nws(envelope("nws_hourly_forecast", fixture_json("nws_forecast_hourly.json")), "k")
    assert len(rows) == 2
    row = rows[1]
    assert row["wind_speed"] == "10 to 15 mph"
    assert row["short_forecast"] == "Partly Sunny"
    assert row["is_daytime"] == "true"
    assert row["probability_of_precipitation"] == "20"
    assert row["probability_of_precipitation_unit"] == "wmoUnit:percent"
    assert row["grid_id"] == "MPX" and row["location_id"] == "st_paul"
    assert all(v is None or isinstance(v, str) for v in row.values())


def test_flatten_nws_surfaces_drifted_columns(load_lambda_module, fixture_json):
    flatten = load_lambda_module("stage_loader", "flatten")
    payload = fixture_json("nws_forecast_hourly.json")
    for period in payload["properties"]["periods"]:
        period["forecastSummary"] = period.pop("shortForecast")
    rows = flatten.flatten_nws(envelope("nws_hourly_forecast", payload), "k")
    assert "forecast_summary" in rows[0] and "short_forecast" not in rows[0]


def test_flatten_air_quality_one_row_per_hour(load_lambda_module, fixture_json):
    flatten = load_lambda_module("stage_loader", "flatten")
    rows = flatten.flatten_air_quality(envelope("air_quality_hourly", fixture_json("air_quality.json")), "k")
    assert len(rows) == 4
    assert rows[0]["observed_at"] == "2026-11-16T00:00"
    assert rows[0]["pm2_5"] == "5.4" and rows[0]["us_aqi"] == "22"
    assert json.loads(rows[0]["hourly_units"])["us_aqi"] == "USAQI"


def test_flatten_audit(load_lambda_module):
    flatten = load_lambda_module("stage_loader", "flatten")
    lines = "\n".join(
        json.dumps({"run_id": "r", "status": s, "attempt_count": n, "http_status": None})
        for s, n in [("success", 1), ("failed", 4)]
    )
    rows = flatten.flatten_audit(lines)
    assert rows[1] == {"run_id": "r", "status": "failed", "attempt_count": "4", "http_status": None}
