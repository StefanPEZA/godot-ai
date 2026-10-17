"""MCP tool for version-correct Godot API introspection."""

from __future__ import annotations

from fastmcp import FastMCP

from godot_ai.handlers import api as api_handlers
from godot_ai.tools._meta_tool import register_manage_tool

_DESCRIPTION = """\
Inspect Godot API documentation-shaped metadata from the connected editor's
ClassDB: "what properties does X have", method signatures, signals, enums,
constants, defaults, and property hint strings.

Resource form (prefer for active-session reads):
  godot://class/{class_name}

Ops:
  - get_class(class_name, sections=None, include_inherited=False,
              include_inheritors=False, offset=0, limit=100)
        Return selected class-reference sections without creating a scene
        instance. sections may be a comma-separated string or list containing
        properties, methods, signals, enums, constants, inheritors.
        Defaults to ["properties"] only — a bare get_class answers "what
        properties does X have" without the multi-thousand-token full dump.
        Pass the sections you want by name, or "all" for the full set
        (properties, methods, signals, enums, constants). "all" does NOT
        include the heavier "inheritors" section — request that by name.
        For pagination, request one section at a time so offset/limit apply
        only to the list you are paging.
  - search(query, kinds=None, class_name="", limit=20, include_scripts=True)
        Find API by name when you don't know the exact class or member:
        "which class/method does X". Ranked over this engine's ClassDB
        (classes, methods, properties, signals, constants, enums) plus
        project script classes. query is words or a name: "global position",
        "tween_property", "Sprite2D.modulate" (a Class. prefix scopes the
        search to that class and its ancestors), typos tolerated. kinds
        filters (list or comma string); class_name scopes like the prefix.
        Results carry kind, class, name, and signature / type / value;
        editor_only marks EditorPlugin-side API. `renames` lists Godot 3 ->
        Godot 4 replacements for the query or any code-like word in it
        (KinematicBody2D, instance, yield, rect_position, OS.get_ticks_msec,
        ...); Godot 3 names are also searched under their Godot 4 names
        (`rewritten_query`, ranked below literal matches). Check renames
        before writing code from memory.
"""


def register_api_tools(mcp: FastMCP) -> None:
    register_manage_tool(
        mcp,
        tool_name="api_manage",
        description=_DESCRIPTION,
        ops={"get_class": api_handlers.api_get_class, "search": api_handlers.api_search},
        read_resource_forms={
            "get_class": "godot://class/{class_name}",
            ## A ranked query over the whole API; no fixed-URI resource shape.
            "search": None,
        },
    )
