"""Tests for game_manage(op="profile_capture") and its timeout contract."""

from __future__ import annotations

import re
from pathlib import Path

import pytest

from godot_ai.godot_client.client import GodotCommandError
from godot_ai.handlers import game as game_handlers
from godot_ai.runtime.direct import DirectRuntime
from godot_ai.sessions.registry import SessionRegistry

PLUGIN_ROOT = Path(__file__).resolve().parents[2] / "plugin" / "addons" / "godot_ai"
EDITOR_HANDLER = PLUGIN_ROOT / "handlers" / "editor_handler.gd"
GAME_HELPER = PLUGIN_ROOT / "runtime" / "game_helper.gd"


class _StubClient:
    def __init__(self) -> None:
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
        return {"frame_count": 180, "source": "game"}


def _runtime(client: _StubClient) -> DirectRuntime:
    return DirectRuntime(registry=SessionRegistry(), client=client)


async def test_profile_capture_sends_game_command_with_scaled_timeout():
    client = _StubClient()
    await game_handlers.game_profile_capture(_runtime(client), seconds=4, top=3)
    call = client.calls[-1]
    assert call["command"] == "game_command"
    assert call["params"] == {"op": "profile_capture", "params": {"seconds": 4.0, "top": 3}}
    assert call["timeout"] == 4.0 + game_handlers.PROFILE_CAPTURE_OVERHEAD_SEC


async def test_profile_capture_defaults():
    client = _StubClient()
    await game_handlers.game_profile_capture(_runtime(client))
    assert client.calls[-1]["params"]["params"] == {"seconds": 3.0, "top": 5}


@pytest.mark.parametrize("seconds", [0.1, 0, -1, 20.5, True, "3"])
async def test_profile_capture_rejects_bad_seconds(seconds):
    client = _StubClient()
    with pytest.raises(GodotCommandError):
        await game_handlers.game_profile_capture(_runtime(client), seconds=seconds)
    assert client.calls == []


@pytest.mark.parametrize("top", [0, 21, 2.5, True])
async def test_profile_capture_rejects_bad_top(top):
    client = _StubClient()
    with pytest.raises(GodotCommandError):
        await game_handlers.game_profile_capture(_runtime(client), top=top)
    assert client.calls == []


def _gd_float(path: Path, name: str) -> float:
    match = re.search(rf"const {name} := ([0-9.]+)", path.read_text(encoding="utf-8"))
    assert match, f"{name} not found in {path.name}"
    return float(match.group(1))


def test_client_timeout_outlives_plugin_budget():
    # The plugin answers a stuck capture with an attributed timeout after
    # seconds + its overhead; the client must wait longer than that.
    plugin_overhead = _gd_float(EDITOR_HANDLER, "PROFILE_CAPTURE_OVERHEAD_SEC")
    assert game_handlers.PROFILE_CAPTURE_OVERHEAD_SEC > plugin_overhead


def test_duration_limits_match_the_game_helper():
    assert _gd_float(GAME_HELPER, "PROFILE_MIN_SEC") == game_handlers.PROFILE_CAPTURE_MIN_SEC
    assert _gd_float(GAME_HELPER, "PROFILE_MAX_SEC") == game_handlers.PROFILE_CAPTURE_MAX_SEC
