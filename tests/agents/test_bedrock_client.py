import pytest
from botocore.exceptions import ClientError


@pytest.fixture
def bc(load_lambda_module):
    return load_lambda_module("agents", "bedrock_client")


class StubClient:
    def __init__(self, response=None, error=None):
        self.response = response
        self.error = error
        self.calls = []

    def converse(self, **kwargs):
        self.calls.append(kwargs)
        if self.error:
            raise self.error
        return self.response


def _client_error(code):
    return ClientError({"Error": {"Code": code, "Message": "nope"}}, "Converse")


def test_returns_tool_input(bc):
    client = StubClient({"output": {"message": {"content": [{"toolUse": {"name": "emit", "input": {"a": 1}}}]}}})
    result = bc.converse_json("sys", "user", "emit", {"type": "object"}, client=client, model_id="m")
    assert result == {"a": 1}
    call = client.calls[0]
    assert call["modelId"] == "m"
    assert call["toolConfig"]["toolChoice"] == {"tool": {"name": "emit"}}


def test_no_tool_use_raises(bc):
    client = StubClient({"output": {"message": {"content": [{"text": "hi"}]}}})
    with pytest.raises(bc.ModelOutputError):
        bc.converse_json("sys", "user", "emit", {"type": "object"}, client=client, model_id="m")


def test_access_denied_maps(bc):
    client = StubClient(error=_client_error("AccessDeniedException"))
    with pytest.raises(bc.ModelAccessError, match="m"):
        bc.converse_json("sys", "user", "emit", {"type": "object"}, client=client, model_id="m")


def test_throttling_propagates(bc):
    client = StubClient(error=_client_error("ThrottlingException"))
    with pytest.raises(ClientError) as info:
        bc.converse_json("sys", "user", "emit", {"type": "object"}, client=client, model_id="m")
    assert info.value.response["Error"]["Code"] == "ThrottlingException"
