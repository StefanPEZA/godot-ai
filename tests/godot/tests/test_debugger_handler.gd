@tool
extends McpTestSuite

const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")
const DebuggerHandler := preload("res://addons/godot_ai/handlers/debugger_handler.gd")

## Tests for the script-debugger handler. Break/step flows need a live game
## stopped in the debugger and are covered by the live smoke; these cover
## parsing, variable extraction, validation and the not-running paths.

const _BREAKPOINT_FIXTURE := "res://tests/mcp_resource_fixture.gd"

var _handler: DebuggerHandler


## Stands in for the Debugger dock's stack-variables object.
class FakeStackVariables:
	extends RefCounted

	var values := {}
	var object_ids: Array[String] = []

	func _get_property_list() -> Array[Dictionary]:
		var out: Array[Dictionary] = []
		for key: String in values:
			var hint := PROPERTY_HINT_OBJECT_ID if key in object_ids else PROPERTY_HINT_NONE
			out.append({"name": key, "type": typeof(values[key]), "hint": hint})
		return out

	func _get(property: StringName) -> Variant:
		return values.get(String(property))


class FakeInspector:
	extends RefCounted

	var edited: Object

	func get_edited_object() -> Object:
		return edited


func suite_name() -> String:
	return "debugger_handler"


func suite_setup(_ctx: Dictionary) -> void:
	## A null plugin exercises the bridge-unavailable guard; the plugin-backed
	## paths use a real McpDebuggerPlugin with no attached session.
	_handler = DebuggerHandler.new(null, McpDebuggerPlugin.new())


func suite_teardown() -> void:
	_handler.debugger_clear_breakpoints({"path": _BREAKPOINT_FIXTURE})


# ----- parsing / extraction -----

func test_parse_breakpoint_splits_on_last_colon() -> void:
	var bp := DebuggerHandler.parse_breakpoint("res://player/player.gd:42")
	assert_eq(bp.path, "res://player/player.gd")
	assert_eq(bp.line, 42)


func test_parse_breakpoint_rejects_malformed() -> void:
	assert_true(DebuggerHandler.parse_breakpoint("res://player.gd").is_empty())
	assert_true(DebuggerHandler.parse_breakpoint("res://player.gd:abc").is_empty())


func test_read_frame_variables_groups_by_scope() -> void:
	var vars := FakeStackVariables.new()
	vars.values = {
		"Locals/speed": 3.5,
		"Locals/target": Vector2(1, 2),
		"Members/health": 10,
		"Globals/Game": 1234,
		"script": null,
	}
	var inspector := FakeInspector.new()
	inspector.edited = vars
	var result := DebuggerHandler.read_frame_variables(inspector)
	assert_eq(result.locals.size(), 2)
	assert_eq(result.members.size(), 1)
	assert_eq(result.globals.size(), 1)
	assert_eq(result.locals[0].name, "speed")
	assert_eq(result.locals[0].type, "float")
	assert_eq(result.members[0].value, 10)
	assert_false(result.truncated)


func test_read_frame_variables_marks_object_ids() -> void:
	var vars := FakeStackVariables.new()
	vars.values = {"Members/self": 40298874364, "Members/health": 10}
	vars.object_ids = ["Members/self"]
	var inspector := FakeInspector.new()
	inspector.edited = vars
	var members: Array = DebuggerHandler.read_frame_variables(inspector).members
	assert_eq(members[0].type, "Object")
	assert_eq(members[0].value, {"object_id": 40298874364})
	assert_eq(members[1].type, "int")


func test_read_frame_variables_handles_missing_inspector() -> void:
	var result := DebuggerHandler.read_frame_variables(null)
	assert_eq(result.locals.size(), 0)
	assert_eq(result.members.size(), 0)


func test_describe_variable_truncates_large_values() -> void:
	var big := []
	for i: int in 2000:
		big.append("item_%d" % i)
	var entry := DebuggerHandler.describe_variable("big", big)
	assert_true(entry.get("truncated", false), "large arrays must be previewed, not dumped")
	assert_true(str(entry.value).length() <= DebuggerHandler.VALUE_PREVIEW_CHARS)


# ----- not-running / not-breaked paths -----

func test_state_reports_stopped_game() -> void:
	if EditorInterface.is_playing_scene():
		skip("a game is running")
		return
	var result := _handler.debugger_get_state({})
	assert_has_key(result, "data")
	assert_false(result.data.running)
	assert_false(result.data.breaked)
	assert_eq(result.data.frames.size(), 0)
	assert_has_key(result.data, "breakpoints")


func test_variables_require_running_game() -> void:
	if EditorInterface.is_playing_scene():
		skip("a game is running")
		return
	assert_is_error(_handler.debugger_get_variables({"frame": 0}), ErrorCodes.EDITOR_NOT_READY)


func test_control_rejects_unknown_action() -> void:
	assert_is_error(_handler.debugger_control({"action": "jump"}), ErrorCodes.VALUE_OUT_OF_RANGE)


func test_control_requires_running_game() -> void:
	if EditorInterface.is_playing_scene():
		skip("a game is running")
		return
	assert_is_error(_handler.debugger_control({"action": "continue"}), ErrorCodes.EDITOR_NOT_READY)


func test_null_plugin_reports_bridge_unavailable() -> void:
	var bare := DebuggerHandler.new(null, null)
	assert_is_error(bare.debugger_get_state({}), ErrorCodes.INTERNAL_ERROR)


# ----- breakpoints -----

func test_breakpoint_rejects_non_gdscript() -> void:
	assert_is_error(
		_handler.debugger_set_breakpoint({"path": "res://main.tscn", "line": 1}),
		ErrorCodes.VALUE_OUT_OF_RANGE)


func test_breakpoint_rejects_traversal() -> void:
	assert_is_error(
		_handler.debugger_set_breakpoint({"path": "res://../x.gd", "line": 1}),
		ErrorCodes.VALUE_OUT_OF_RANGE)


func test_breakpoint_rejects_missing_script() -> void:
	assert_is_error(
		_handler.debugger_set_breakpoint({"path": "res://tests/_mcp_no_such_script.gd", "line": 1}),
		ErrorCodes.RESOURCE_NOT_FOUND)


func test_breakpoint_requires_line() -> void:
	assert_is_error(
		_handler.debugger_set_breakpoint({"path": _BREAKPOINT_FIXTURE}),
		ErrorCodes.MISSING_REQUIRED_PARAM)


func test_breakpoint_rejects_line_past_end() -> void:
	assert_is_error(
		_handler.debugger_set_breakpoint({"path": _BREAKPOINT_FIXTURE, "line": 100000}),
		ErrorCodes.VALUE_OUT_OF_RANGE)


func test_breakpoint_set_list_and_clear_roundtrip() -> void:
	var set_result := _handler.debugger_set_breakpoint({"path": _BREAKPOINT_FIXTURE, "line": 2})
	assert_has_key(set_result, "data")
	assert_contains(set_result.data.breakpoints, {"path": _BREAKPOINT_FIXTURE, "line": 2})
	var cleared := _handler.debugger_clear_breakpoints({"path": _BREAKPOINT_FIXTURE})
	assert_eq(cleared.data.removed_count, 1)
	assert_false(cleared.data.breakpoints.has({"path": _BREAKPOINT_FIXTURE, "line": 2}))
