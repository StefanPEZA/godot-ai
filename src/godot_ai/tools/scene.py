"""MCP tools for scene authoring.

Top-level: ``scene_get_hierarchy`` (core read), ``scene_open``, ``scene_save``.
Use ``scene_manage`` to create, inherit, instantiate, save as, close, or list open scenes.
"""

from __future__ import annotations

from fastmcp import Context, FastMCP

from godot_ai.handlers import scene as scene_handlers
from godot_ai.runtime.direct import DirectRuntime
from godot_ai.tools import DEFER_META
from godot_ai.tools._meta_tool import register_manage_tool

_DESCRIPTION = """\
Scene authoring (create, inherit, instantiate, save_as, close a scene tab, list
open roots, validate skinned-mesh skeleton bindings, diff against the saved
file, checkpoint/restore).

Resource form: ``godot://scene/current`` and ``godot://scene/hierarchy``
— prefer for active-session reads.

Ops:
  • create(path, root_type="Node3D", root_name="")
        Create the initial .tscn with the given root and open it. root_name
        defaults to filename basename when empty. This initial root is written
        immediately, but later node_create/node_set_property mutations remain
        in editor memory until scene_save or save_as is called.
  • inherit(base_path, path)
        Create a native inherited .tscn from a saved .tscn base. Save All
        first. Any edit in global undo history this session, including Inspector
        edits to external resources, blocks inherit even after undo or Save All.
        Save embedded edits to their owning scene or a separate copy and
        verify them on disk before restarting. To clear global history,
        use Save All, then restart the editor.
        The destination must be a fresh res:// .tscn in an existing directory.
        Avoid concurrent writers. A file created between the final check
        and rename can be replaced. Creating the file is not undoable.
  • instantiate(scene_path, parent_path="", name="", scene_file="", space="local",
                position?, rotation_degrees?, scale?)
        Place a linked .tscn instance under parent_path (default: edited root).
        scene_file guards the edited level. Omitted placement fields retain
        their values in the chosen space ("local" or "world"). Node2D uses
        {x,y} vectors and scalar degrees. Node3D uses {x,y,z} vectors for
        all three fields. One undo removes the instance. Call scene_save to persist.
  • save_as(path)
        Save the currently edited scene to a new file path.
  • close(path, discard_changes=False)
        Close an open scene tab, e.g. a scratch/preview scene, so its file can
        then be moved or removed. Refused when the tab has unsaved changes
        unless discard_changes=True (those edits are lost). Closing another
        tab brings the current one back to the front; previous_scene_restored
        in the result says whether that worked. Accepts res:// or uid://.
        Not undoable.
  • get_roots()
        List scenes currently open in the editor; flag the edited one.
  • skins_validate(path="")
        Diagnose skinned meshes that won't deform / animate with their bones:
        each skinned MeshInstance3D whose `skeleton` NodePath is unset/missing,
        resolves to a non-Skeleton3D (e.g. a VehicleWheel3D created by a
        `-wheel` GLB import name suffix), or whose skin binds bones the
        skeleton lacks. Empty path checks the edited scene; pass a .tscn or
        imported asset (.glb/.gltf/.fbx/.blend) to check that file. Issues
        carry mesh_path, skeleton_path, resolved_type, the asset's import
        suffix settings, and a fix hint. Read-only.
  • diff(checkpoint_id="")
        What changed in the edited scene, at saved-data level, against its
        saved file (default) or a checkpoint: nodes added/removed (paths
        relative to the scene root, "." = root), changed nodes with
        per-property old/new values ("<default>" = not stored), type and
        instance changes, groups, connections_added/removed. Against a
        checkpoint it also reports each checkpointed file as
        unchanged/modified/deleted/created. A renamed node shows as removed
        + added. Read-only; has_changes is the quick answer.
  • checkpoint(name="", files=[], include_scene=True)
        Snapshot before a risky multi-step edit: the edited scene's current
        in-memory state (unsaved edits included) plus copies of the listed
        res:// files — e.g. scripts about to be patched, which editor undo
        cannot revert. Stored in user:// (the 20 newest are kept). Returns
        checkpoint_id. Does not touch the project.
  • checkpoint_list()
        Saved checkpoints, newest first.
  • checkpoint_restore(checkpoint_id)
        Put the checkpoint back: writes the scene snapshot to the scene file
        and reloads it if open (unsaved edits are replaced), rewrites the
        checkpointed files, and deletes listed files that did not exist at
        checkpoint time. First takes a safety checkpoint of everything it
        overwrites (safety_checkpoint_id — restore it to undo the restore).
        Clears the scene's editor undo history.
"""


def register_scene_tools(mcp: FastMCP, *, include_non_core: bool = True) -> None:
    """Register scene-domain MCP tools and resources."""
    @mcp.tool()
    async def scene_get_hierarchy(
        ctx: Context,
        depth: int = 10,
        offset: int = 0,
        limit: int = 100,
        session_id: str = "",
    ) -> dict:
        """Get the scene tree hierarchy from the open scene.

        Returns a paginated flat list of nodes with name, type, path, and
        child count. Walks up to the specified depth.

        Resource form: ``godot://scene/hierarchy`` — prefer for active-session
        reads.

        Args:
            depth: Maximum walk depth. Default 10.
            offset: Number of nodes to skip. Default 0.
            limit: Max number of nodes to return. Default 100.
            session_id: Optional Godot session to target. Empty = active session.
        """
        runtime = DirectRuntime.from_context(ctx, session_id=session_id or None)
        return await scene_handlers.scene_get_hierarchy(
            runtime,
            depth=depth,
            offset=offset,
            limit=limit,
        )

    if not include_non_core:
        return

    @mcp.tool(meta=DEFER_META)
    async def scene_open(
        ctx: Context,
        path: str,
        force_reload: bool = False,
        session_id: str = "",
    ) -> dict:
        """Open an existing scene file (.tscn) in the editor.

        If ``path`` is already the currently edited scene this is a no-op
        — the in-memory state (including any unsaved MCP mutations) is
        preserved. Pass ``force_reload=True`` when the file on disk is the
        authority and the editor should discard the open in-memory copy and
        re-read the scene from disk.

        The reply is sent only after the editor has actually switched to the
        requested scene (``switched: true``), so follow-up writes are safe
        immediately. ``switched: false`` with ``settle: "timeout"`` means the
        switch had not landed within the wait window. In synchronous contexts
        (e.g. inside ``batch_execute``) the reply returns immediately with
        ``switched: false`` and ``settle: "not_waited"``. In both of those
        cases, re-check ``editor_state`` before issuing follow-up writes.

        Args:
            path: File path of the scene to open (e.g. "res://main.tscn").
            force_reload: Re-read the scene from disk even when it is already
                open. This discards unsaved in-memory edits to that scene.
            session_id: Optional Godot session to target. Empty = active session.
        """
        runtime = DirectRuntime.from_context(ctx, session_id=session_id or None)
        return await scene_handlers.scene_open(runtime, path=path, force_reload=force_reload)

    @mcp.tool(meta=DEFER_META)
    async def scene_save(ctx: Context, session_id: str = "") -> dict:
        """Save the currently edited scene to disk.

        Node and property mutation tools change the editor's in-memory scene;
        call this explicitly to persist those mutations to the existing path.

        Args:
            session_id: Optional Godot session to target. Empty = active session.
        """
        runtime = DirectRuntime.from_context(ctx, session_id=session_id or None)
        return await scene_handlers.scene_save(runtime)

    register_manage_tool(
        mcp,
        tool_name="scene_manage",
        description=_DESCRIPTION,
        ops={
            "create": scene_handlers.scene_create,
            "inherit": scene_handlers.scene_inherit,
            "instantiate": scene_handlers.scene_instantiate,
            "save_as": scene_handlers.scene_save_as,
            "close": scene_handlers.scene_close,
            "get_roots": scene_handlers.scene_get_roots,
            "skins_validate": scene_handlers.scene_skins_validate,
            "diff": scene_handlers.scene_diff,
            "checkpoint": scene_handlers.scene_checkpoint,
            "checkpoint_list": scene_handlers.scene_checkpoint_list,
            "checkpoint_restore": scene_handlers.scene_checkpoint_restore,
        },
        read_resource_forms={
            ## get_roots lists root nodes of every open scene; the
            ## `godot://scene/current` resource only exposes the active scene
            ## tree, so it isn't a substitute. No aggregate resource fits.
            "get_roots": None,
            ## Diagnostic that walks and may instantiate a scene file; no
            ## resource counterpart.
            "skins_validate": None,
            ## Diffs and the checkpoint store are per-call computations over
            ## editor-local state; no fixed resource URI fits.
            "diff": None,
            "checkpoint_list": None,
            ## checkpoint writes only to user://, never the project, so it is
            ## deliberately not require_writable-gated and lints as a read.
            "checkpoint": None,
        },
    )
