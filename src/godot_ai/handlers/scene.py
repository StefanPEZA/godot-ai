"""Shared handlers for scene tools and resources."""

from __future__ import annotations

from types import EllipsisType

from godot_ai.handlers._readiness import require_writable_async
from godot_ai.runtime.direct import DirectRuntime


async def scene_get_hierarchy(
    runtime: DirectRuntime,
    depth: int = 10,
    offset: int = 0,
    limit: int = 100,
) -> dict:
    return await runtime.send_command(
        "get_scene_tree", {"depth": depth, "offset": offset, "limit": limit}
    )


async def scene_get_roots(runtime: DirectRuntime) -> dict:
    return await runtime.send_command("get_open_scenes")


async def scene_skins_validate(runtime: DirectRuntime, path: str = "") -> dict:
    # Read-only — no require_writable.
    params: dict = {"path": path} if path else {}
    return await runtime.send_command("validate_skins", params)


# Packing and saving a large scene (and copying its files) runs synchronously
# in the editor; restore also reloads the scene before replying.
_CHECKPOINT_TIMEOUT = 30.0


async def scene_checkpoint(
    runtime: DirectRuntime,
    name: str = "",
    files: list[str] | None = None,
    include_scene: bool = True,
) -> dict:
    # Writes only to the editor's user:// checkpoint store, never the project,
    # so it is not readiness-gated: a checkpoint is wanted most mid-workflow.
    return await runtime.send_command(
        "scene_checkpoint",
        {"name": name, "files": files or [], "include_scene": include_scene},
        timeout=_CHECKPOINT_TIMEOUT,
    )


async def scene_checkpoint_list(runtime: DirectRuntime) -> dict:
    return await runtime.send_command("scene_checkpoint_list")


async def scene_checkpoint_restore(runtime: DirectRuntime, checkpoint_id: str) -> dict:
    await require_writable_async(runtime)
    return await runtime.send_command(
        "scene_checkpoint_restore",
        {"checkpoint_id": checkpoint_id},
        timeout=_CHECKPOINT_TIMEOUT,
    )


async def scene_diff(runtime: DirectRuntime, checkpoint_id: str = "") -> dict:
    params: dict = {"checkpoint_id": checkpoint_id} if checkpoint_id else {}
    return await runtime.send_command("scene_diff", params, timeout=_CHECKPOINT_TIMEOUT)


async def scene_create(
    runtime: DirectRuntime,
    path: str,
    root_type: str = "Node3D",
    root_name: str = "",
) -> dict:
    await require_writable_async(runtime)
    params: dict = {"path": path, "root_type": root_type}
    if root_name:
        params["root_name"] = root_name
    return await runtime.send_command("create_scene", params)


async def scene_inherit(runtime: DirectRuntime, base_path: str, path: str) -> dict:
    await require_writable_async(runtime)
    return await runtime.send_command(
        "inherit_scene", {"base_path": base_path, "path": path}, timeout=30.0
    )


async def scene_open(
    runtime: DirectRuntime,
    path: str,
    force_reload: bool = False,
) -> dict:
    await require_writable_async(runtime)
    params: dict = {"path": path}
    if force_reload:
        params["force_reload"] = True
    return await runtime.send_command("open_scene", params)


async def scene_instantiate(
    runtime: DirectRuntime,
    scene_path: str,
    parent_path: str = "",
    name: str = "",
    scene_file: str = "",
    space: str = "local",
    position: dict | EllipsisType = ...,
    rotation_degrees: float | dict | EllipsisType = ...,
    scale: dict | EllipsisType = ...,
) -> dict:
    await require_writable_async(runtime)
    params: dict = {"scene_path": scene_path, "space": space}
    if parent_path:
        params["parent_path"] = parent_path
    if name:
        params["name"] = name
    if scene_file:
        params["scene_file"] = scene_file
    # Preserve explicit JSON null so the editor can reject a malformed placement.
    if position is not ...:
        params["position"] = position
    if rotation_degrees is not ...:
        params["rotation_degrees"] = rotation_degrees
    if scale is not ...:
        params["scale"] = scale
    try:
        return await runtime.send_command("instantiate_scene", params, timeout=30.0)
    except TimeoutError as exc:
        raise TimeoutError(
            f"{exc}. Check the parent for the new instance before retrying placement."
        ) from exc


async def scene_save(runtime: DirectRuntime) -> dict:
    await require_writable_async(runtime)
    return await runtime.send_command("save_scene")


async def scene_save_as(runtime: DirectRuntime, path: str) -> dict:
    await require_writable_async(runtime)
    return await runtime.send_command("save_scene_as", {"path": path})


async def scene_close(
    runtime: DirectRuntime,
    path: str,
    discard_changes: bool = False,
) -> dict:
    await require_writable_async(runtime)
    params: dict = {"path": path}
    if discard_changes:
        params["discard_changes"] = True
    return await runtime.send_command("close_scene", params)


async def current_scene_resource_data(runtime: DirectRuntime) -> dict:
    state = await runtime.send_command("get_editor_state")
    return {
        "current_scene": state.get("current_scene", ""),
        "project_name": state.get("project_name", ""),
        "is_playing": state.get("is_playing", False),
    }


## The godot://scene/hierarchy resource takes no arguments and cannot paginate,
## so a full read of a large scene would dump an unbounded node list into the
## reader's context. Cap it at the same node budget the tool defaults to (100)
## and stamp a truncated read so the reader knows to reach for the
## scene_get_hierarchy tool (offset/limit, or a narrower depth) for the rest.
_RESOURCE_HIERARCHY_NODE_CAP = 100


async def scene_hierarchy_resource_data(runtime: DirectRuntime) -> dict:
    result = await scene_get_hierarchy(
        runtime, depth=10, offset=0, limit=_RESOURCE_HIERARCHY_NODE_CAP
    )
    if result.get("has_more"):
        total = result.get("total_count")
        result["resource_truncated"] = True
        result["hint"] = (
            f"Scene tree has {total} nodes; this resource returns the first "
            f"{_RESOURCE_HIERARCHY_NODE_CAP}. Use the scene_get_hierarchy tool with "
            "offset/limit to page the rest, or a smaller depth to scope it."
        )
    return result
