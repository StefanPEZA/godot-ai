"""Shared handlers for Godot API introspection."""

from __future__ import annotations

from typing import Any

from godot_ai.runtime.direct import DirectRuntime


async def api_get_class(
    runtime: DirectRuntime,
    class_name: str,
    sections: list[str] | str | None = None,
    include_inherited: bool = False,
    include_inheritors: bool = False,
    offset: int = 0,
    limit: int = 100,
) -> dict:
    params: dict[str, Any] = {
        "class_name": class_name,
        "include_inherited": include_inherited,
        "include_inheritors": include_inheritors,
        "offset": offset,
        "limit": limit,
    }
    if sections is not None:
        params["sections"] = sections
    return await runtime.send_command("get_class_info", params)


# The first search in an editor session indexes every ClassDB member (about a
# second on a typical machine); later searches reuse the cached index.
_SEARCH_TIMEOUT = 15.0


async def api_search(
    runtime: DirectRuntime,
    query: str,
    kinds: list[str] | str | None = None,
    class_name: str = "",
    limit: int = 20,
    include_scripts: bool = True,
) -> dict:
    params: dict[str, Any] = {"query": query, "limit": limit, "include_scripts": include_scripts}
    if kinds:
        params["kinds"] = kinds
    if class_name:
        params["class_name"] = class_name
    return await runtime.send_command("search_api", params, timeout=_SEARCH_TIMEOUT)
