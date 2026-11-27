"""Thin wrapper around the Bedrock Converse API for the AIOps agents.

Every agent asks the model for structured output by forcing a single tool
call. The tool's input schema is the agent's output contract, so the model
must return JSON that matches it instead of free text.
"""

from __future__ import annotations

import os
from pathlib import Path
from typing import Any

import boto3
from botocore.config import Config
from botocore.exceptions import ClientError

HERE = Path(__file__).resolve().parent
# A long answer can take minutes; botocore's default 60 s read timeout would cut
# it off and silently re-send the paid call. Step Functions owns retries.
CLIENT_CONFIG = Config(read_timeout=240, connect_timeout=10, retries={"mode": "standard", "max_attempts": 2})


class ModelOutputError(RuntimeError):
    """The model answered, but not with the forced tool call."""


class ModelAccessError(RuntimeError):
    """The account cannot call the configured model."""


class ThrottlingException(RuntimeError):  # noqa: N818 - Step Functions Retry matches this exact name
    """Bedrock throttled the request. The state machine retries on this error name."""


def load_text(name: str) -> str:
    """Read a prompt file from prompts/<name>, or the playbook when name is 'playbook.md'."""
    path = HERE / name if name == "playbook.md" else HERE / "prompts" / name
    return path.read_text(encoding="utf-8")


def converse_json(
    system: str,
    user: str,
    tool_name: str,
    input_schema: dict[str, Any],
    *,
    client: Any = None,
    model_id: str | None = None,
    max_tokens: int = 4000,
) -> dict[str, Any]:
    """Call the model once and return the input of the forced tool call."""
    model_id = model_id or os.environ["BEDROCK_MODEL_ID"]
    client = client or boto3.client("bedrock-runtime", config=CLIENT_CONFIG)
    try:
        response = client.converse(
            modelId=model_id,
            system=[{"text": system}],
            messages=[{"role": "user", "content": [{"text": user}]}],
            inferenceConfig={"maxTokens": max_tokens, "temperature": 0},
            toolConfig={
                "tools": [
                    {
                        "toolSpec": {
                            "name": tool_name,
                            "description": f"Return the result as {tool_name} input.",
                            "inputSchema": {"json": input_schema},
                        }
                    }
                ],
                "toolChoice": {"tool": {"name": tool_name}},
            },
        )
    except ClientError as exc:
        code = exc.response.get("Error", {}).get("Code")
        if code == "AccessDeniedException":
            raise ModelAccessError(f"Bedrock denied access to model {model_id}: {exc}") from exc
        if code == "ThrottlingException":
            raise ThrottlingException(f"Bedrock throttled model {model_id}: {exc}") from exc
        raise

    if response.get("stopReason") == "max_tokens":
        raise ModelOutputError(f"Model {model_id} hit max_tokens ({max_tokens}); the {tool_name} output is truncated")
    for block in response.get("output", {}).get("message", {}).get("content", []):
        tool_use = block.get("toolUse")
        if tool_use and tool_use.get("name") == tool_name:
            result = tool_use.get("input")
            missing = [k for k in input_schema.get("required", []) if not isinstance(result, dict) or k not in result]
            if missing:
                raise ModelOutputError(f"Model {model_id} {tool_name} output is missing {missing}")
            return result
    raise ModelOutputError(f"Model {model_id} did not return a {tool_name} tool call")
