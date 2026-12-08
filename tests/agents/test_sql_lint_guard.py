import subprocess
import sys
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[2]
BRONZE = "dbt/models/bronze/openmeteo_air_quality_hourly.sql"
# Frozen copy of the Bronze model before any rename fix. The live file changes
# when an agent fix is merged, so the guard tests must not depend on it.
ORIGINAL = (REPO / "tests/fixtures/openmeteo_air_quality_hourly.sql").read_text()
OLD_LINE = "    {{ stage_column(cols, 'pm2_5', 'double') }}                as pm2_5_ugm3,"


def lint(sql: str) -> subprocess.CompletedProcess[str]:
    """Run the same sqlfluff check the Validate stage runs, on SQL text."""
    return subprocess.run(  # noqa: S603
        [sys.executable, "-m", "sqlfluff", "lint", "-", "--config", "dbt/.sqlfluff", "--nofail"],
        input=sql,
        capture_output=True,
        text=True,
        cwd=REPO,
        check=False,
    )


def violations(sql: str) -> str:
    out = lint(sql).stdout
    return "\n".join(line for line in out.splitlines() if " | " in line and "L:" in line)


@pytest.fixture
def rem(load_lambda_module):
    return load_lambda_module("agents", "remediation")


def test_original_bronze_lints_clean():
    assert violations(ORIGINAL) == ""


def test_live_bronze_model_lints_clean():
    assert violations((REPO / BRONZE).read_text()) == ""


ANY_LINE = "    {{ stage_column_any(cols, ['pm2_5', 'pm25'], 'double') }}  as pm2_5_ugm3,"


def test_stage_column_any_aligned_to_alias_column_lints_clean():
    assert ANY_LINE.index(" as ") + 1 == OLD_LINE.index(" as ") + 1
    assert violations(ORIGINAL.replace(OLD_LINE, ANY_LINE)) == ""


@pytest.mark.parametrize("spaces", [1, 5, 16])
def test_alias_column_is_restored_on_rewritten_lines(rem, spaces):
    model_line = "    {{ stage_column_any(cols, ['pm2_5', 'pm25'], 'double') }}" + " " * spaces + "as pm2_5_ugm3,"
    fixed = rem.preserve_alias_column(OLD_LINE + "\n", model_line + "\n")
    assert fixed == ANY_LINE + "\n"
    assert violations(ORIGINAL.replace(OLD_LINE + "\n", fixed)) == ""


def test_alias_column_untouched_when_alias_changes(rem):
    new = "    {{ stage_column(cols, 'pm25', 'double') }} as pm25_ugm3,\n"
    assert rem.preserve_alias_column(OLD_LINE + "\n", new) == new


def test_expression_too_long_for_alias_column_is_rejected(rem):
    long_line = OLD_LINE.replace(
        "{{ stage_column(cols, 'pm2_5', 'double') }}",
        "{{ stage_column_any(cols, ['pm2_5', 'pm25', 'pm_2_5', 'pm2p5'], 'double') }}",
    )
    edits = [{"path": BRONZE, "old_text": OLD_LINE, "new_text": long_line}]
    errors = rem.validate_edits(edits, {BRONZE: ORIGINAL}, lever="bronze_column_mapping")
    assert errors and "alias column" in errors[0]


def test_mapping_lever_requires_stage_macros(rem):
    coalesce = OLD_LINE.replace(
        "{{ stage_column(cols, 'pm2_5', 'double') }}",
        "coalesce({{ stage_column(cols, 'pm25', 'double') }}, {{ stage_column(cols, 'pm2_5', 'double') }})",
    )
    edits = [{"path": BRONZE, "old_text": OLD_LINE, "new_text": coalesce}]
    errors = rem.validate_edits(edits, {BRONZE: ORIGINAL}, lever="bronze_column_mapping")
    assert errors and "stage_column_any" in errors[0]


def test_mapping_lever_accepts_stage_column_any(rem):
    edits = [{"path": BRONZE, "old_text": OLD_LINE, "new_text": ANY_LINE}]
    assert rem.validate_edits(edits, {BRONZE: ORIGINAL}, lever="bronze_column_mapping") == []


def test_partial_line_edit_is_checked_on_the_resulting_line(rem):
    edits = [
        {
            "path": BRONZE,
            "old_text": "{{ stage_column(cols, 'pm2_5', 'double') }}",
            "new_text": (
                "coalesce({{ stage_column(cols, 'pm25', 'double') }}, {{ stage_column(cols, 'pm2_5', 'double') }})"
            ),
        }
    ]
    errors = rem.validate_edits(edits, {BRONZE: ORIGINAL}, lever="bronze_column_mapping")
    assert errors and "stage_column_any" in errors[0]


def test_partial_line_macro_edit_produces_lint_clean_file(rem):
    edit = {
        "path": BRONZE,
        "old_text": "{{ stage_column(cols, 'pm2_5', 'double') }}",
        "new_text": "{{ stage_column_any(cols, ['pm2_5', 'pm25'], 'double') }}",
    }
    assert rem.validate_edits([edit], {BRONZE: ORIGINAL}, lever="bronze_column_mapping") == []
    assert violations(rem.edited_file(ORIGINAL, edit, BRONZE)) == ""
