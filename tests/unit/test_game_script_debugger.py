"""Tests for the game_manage script-debugger ops (debugger_* / breakpoint_*)."""

import pytest

from godot_ai.godot_client.client import GodotCommandError
from godot_ai.handlers import game as game_handlers
from godot_ai.handlers.game import SCRIPT_DEBUGGER_TIMEOUT_SEC
from godot_ai.protocol.errors import ErrorCode
from godot_ai.runtime.direct import DirectRuntime
from godot_ai.sessions.registry import SessionRegistry


class _StubClient:
    def __init__(self):
        self.calls: list[dict] = []

    async def send(
        self,
        command: str,
        params: dict | None = None,
        session_id: str | None = None,
        timeout: float = 5.0,
        hint_policy=None,
    ) -> dict:
        self.calls.append({"command": command, "params": params, "timeout": timeout})
        return {"breaked": True}


def _runtime(client: _StubClient) -> DirectRuntime:
    return DirectRuntime(registry=SessionRegistry(), client=client)


async def test_state_sends_command_without_params():
    client = _StubClient()
    await game_handlers.debugger_state(_runtime(client))
    assert client.calls[-1]["command"] == "debugger_get_state"


async def test_variables_forwards_frame_with_wide_timeout():
    client = _StubClient()
    await game_handlers.debugger_variables(_runtime(client), frame=2)
    call = client.calls[-1]
    assert call["command"] == "debugger_get_variables"
    assert call["params"] == {"frame": 2}
    assert call["timeout"] == SCRIPT_DEBUGGER_TIMEOUT_SEC


@pytest.mark.parametrize(
    ("handler", "action"),
    [
        (game_handlers.debugger_continue, "continue"),
        (game_handlers.debugger_pause, "pause"),
    ],
)
async def test_control_ops_map_to_actions(handler, action):
    client = _StubClient()
    await handler(_runtime(client))
    assert client.calls[-1]["command"] == "debugger_control"
    assert client.calls[-1]["params"] == {"action": action}
    assert client.calls[-1]["timeout"] == SCRIPT_DEBUGGER_TIMEOUT_SEC


@pytest.mark.parametrize("mode", ["over", "into", "out"])
async def test_step_modes_map_to_actions(mode):
    client = _StubClient()
    await game_handlers.debugger_step(_runtime(client), mode=mode)
    assert client.calls[-1]["params"] == {"action": f"step_{mode}"}


async def test_step_rejects_unknown_mode_without_sending():
    client = _StubClient()
    with pytest.raises(GodotCommandError) as exc:
        await game_handlers.debugger_step(_runtime(client), mode="sideways")
    assert exc.value.code == ErrorCode.VALUE_OUT_OF_RANGE
    assert client.calls == []


async def test_breakpoint_set_forwards_all_fields():
    client = _StubClient()
    await game_handlers.breakpoint_set(_runtime(client), "res://player.gd", 12, enabled=False)
    call = client.calls[-1]
    assert call["command"] == "debugger_set_breakpoint"
    assert call["params"] == {"path": "res://player.gd", "line": 12, "enabled": False}


async def test_breakpoint_clear_omits_empty_path():
    client = _StubClient()
    await game_handlers.breakpoint_clear(_runtime(client))
    assert client.calls[-1]["params"] == {}
    await game_handlers.breakpoint_clear(_runtime(client), path="res://player.gd")
    assert client.calls[-1]["params"] == {"path": "res://player.gd"}
