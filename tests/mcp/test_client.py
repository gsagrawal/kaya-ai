"""An actual MCP client (the official SDK) talking to the served app over HTTP: list and call every tool."""

import asyncio
import json
import socket
import threading
import time

import pytest
import uvicorn
from mcp import ClientSession
from mcp.client.streamable_http import streamablehttp_client

from kaya.mcp.server import create_app
from tests.mcp.conftest import SEED_RANGE, TOKEN


@pytest.fixture
def server_url(db, settings):
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    server = uvicorn.Server(
        uvicorn.Config(create_app(settings), host="127.0.0.1", port=port, log_level="warning")
    )
    thread = threading.Thread(target=server.run, daemon=True)
    thread.start()
    try:
        deadline = time.monotonic() + 10
        while not server.started:
            if not thread.is_alive() or time.monotonic() > deadline:
                pytest.fail("the test server did not start")
            time.sleep(0.01)
        yield f"http://127.0.0.1:{port}/mcp"
    finally:
        server.should_exit = True
        thread.join(timeout=5)


async def list_and_call_everything(url: str, token: str):
    headers = {"Authorization": f"Bearer {token}"}
    async with (
        streamablehttp_client(url, headers=headers) as (read, write, _),
        ClientSession(read, write) as session,
    ):
        await session.initialize()
        tools = (await session.list_tools()).tools
        listed = await session.call_tool("get_workouts", SEED_RANGE)
        arguments = {
            "get_sync_status": {},
            "get_workout": {"workout_id": json.loads(listed.content[0].text)["workouts"][0]["workout_id"]},
            "get_metric_trend": {"metric": "steps", **SEED_RANGE},
        }
        results = {}
        for tool in tools:
            call = await session.call_tool(tool.name, arguments.get(tool.name, SEED_RANGE))
            results[tool.name] = (call.isError, json.loads(call.content[0].text))
        return results


def test_a_real_client_lists_and_calls_every_tool(server_url):
    results = asyncio.run(list_and_call_everything(server_url, TOKEN))
    assert len(results) == 8
    for name, (is_error, body) in results.items():
        assert not is_error, (name, body)
        assert "_meta" in body, name


def test_a_real_client_with_the_wrong_token_is_refused(server_url):
    with pytest.raises(BaseException) as refused:  # the SDK raises an exception group around the 401
        asyncio.run(list_and_call_everything(server_url, "wrong"))
    assert "401" in str(refused.value) or "Unauthorized" in repr(refused.value)
