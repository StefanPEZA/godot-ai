@tool
extends "res://addons/godot_ai/handlers/command_handler.gd"

const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")
const VariantSerializer := preload("res://addons/godot_ai/utils/variant_serializer.gd")

## Script-debugger control for a game parked in a breakpoint or script error:
## break state + stack, stack-frame variables, continue/step/pause, and
## breakpoints. Works on the editor side only — while the game is in a break
## its own MCP helper cannot run, so everything goes through the editor's
## debugger session and the Debugger dock's data.
##
## Variables come from the Debugger dock's stack-variables inspector, whose
## edited object exposes "Locals/<name>", "Members/<name>" and
## "Globals/<name>" properties regardless of editor locale.

const STEP_MESSAGES := {"step_over": "next", "step_into": "step", "step_out": "out"}
const CONTROL_ACTIONS: Array[String] = ["continue", "step_over", "step_into", "step_out", "pause"]
const VARIABLE_SCOPES := {"Locals/": "locals", "Members/": "members", "Globals/": "globals"}
## How long a step/pause waits for the game to break again, and how long a
## variables read waits for the dock to receive the frame's variables.
const SETTLE_MAX_MSEC := 3000
## How long a fresh break may stay without a stack dump before it is reported
## as frameless (a pause outside script code).
const FRAMELESS_BREAK_MSEC := 500
## Variables are complete once the inspector stops changing for this long.
const VARIABLES_STABLE_MSEC := 250
const MAX_VARIABLES_PER_SCOPE := 100
const MAX_VALUE_JSON_CHARS := 4000
const VALUE_PREVIEW_CHARS := 500

var _connection: McpConnection
var _debugger_plugin: McpDebuggerPlugin


func _init(connection: McpConnection = null, debugger_plugin: McpDebuggerPlugin = null) -> void:
	_connection = connection
	_debugger_plugin = debugger_plugin


## Break state, reason, stack frames and breakpoints. Never errors on a
## stopped/running game — the state fields say where the game is.
func debugger_get_state(_params: Dictionary) -> Dictionary:
	if _debugger_plugin == null:
		return _bridge_unavailable()
	return {"data": _state_payload(_debugger_plugin)}


## Variables of one stack frame (0 = innermost) while the game is in a break.
func debugger_get_variables(params: Dictionary) -> Dictionary:
	if _debugger_plugin == null:
		return _bridge_unavailable()
	var break_err := _require_break(_debugger_plugin)
	if not break_err.is_empty():
		return break_err
	var frame := int(params.get("frame", 0))
	var parts := find_debugger_parts()
	var tree: Tree = parts.get("tree")
	if tree == null:
		return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR,
			"Debugger stack trace is not populated yet — retry in a moment")
	var items := _stack_items(tree)
	if frame < 0 or frame >= items.size():
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE,
			"frame %d out of range — the stack has %d frame(s)" % [frame, items.size()])
	var item: TreeItem = items[frame]
	if tree.get_selected() != item:
		## Selecting a row makes the dock request that frame's variables.
		tree.set_selected(item, 0)
	var request_id := str(params.get("_request_id", ""))
	if _connection == null or request_id.is_empty():
		var payload := read_frame_variables(parts.get("inspector"))
		payload["frame"] = frame
		payload["complete"] = false
		return {"data": payload}
	_finish_variables_deferred(_connection, request_id, frame)
	return McpDispatcher.DEFERRED_RESPONSE


## continue / step_over / step_into / step_out / pause. Steps and pause wait
## for the next break and return the new state; continue returns at once.
func debugger_control(params: Dictionary) -> Dictionary:
	if _debugger_plugin == null:
		return _bridge_unavailable()
	var action := str(params.get("action", ""))
	if action not in CONTROL_ACTIONS:
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE,
			"Invalid debugger action '%s' — use %s" % [action, ", ".join(CONTROL_ACTIONS)])
	var session := _debugger_plugin.get_game_session()
	if session == null or not EditorInterface.is_playing_scene():
		return _game_not_running()
	var snapshot := _debugger_plugin.get_break_snapshot()
	if action == "pause":
		if snapshot.active:
			return {"data": _state_payload(_debugger_plugin)}
		session.send_message("break", [])
	else:
		var break_err := _require_break(_debugger_plugin)
		if not break_err.is_empty():
			return break_err
		session.send_message(STEP_MESSAGES.get(action, "continue"), [])
	if action == "continue":
		return {"data": {"action": action, "breaked": false, "running": true}}
	var request_id := str(params.get("_request_id", ""))
	if _connection == null or request_id.is_empty():
		return {"data": {"action": action, "settle": "not_waited"}}
	_finish_control_deferred(_connection, request_id, _debugger_plugin, action, int(snapshot.serial))
	return McpDispatcher.DEFERRED_RESPONSE


## Add or remove a breakpoint through the script editor, so it shows in the
## gutter, survives into later runs and reaches a running game.
func debugger_set_breakpoint(params: Dictionary) -> Dictionary:
	var path := str(params.get("path", ""))
	var path_err: Variant = McpPathValidator.path_error(path)
	if path_err != null:
		return path_err
	if path.get_extension().to_lower() != "gd":
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "path must be a GDScript (.gd) file: %s" % path)
	if not FileAccess.file_exists(path):
		return ErrorCodes.make(ErrorCodes.RESOURCE_NOT_FOUND, "Script not found: %s" % path)
	if not params.has("line"):
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM, "Missing required param: line")
	var line := int(params.get("line"))
	var enabled := bool(params.get("enabled", true))
	var code_edit := _open_code_edit(path, line)
	if code_edit == null:
		return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Could not open %s in the script editor" % path)
	if line < 1 or line > code_edit.get_line_count():
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE,
			"line %d out of range — %s has %d line(s)" % [line, path, code_edit.get_line_count()])
	code_edit.set_line_as_breakpoint(line - 1, enabled)
	return {"data": {
		"path": path,
		"line": line,
		"enabled": enabled,
		"breakpoints": list_breakpoints(),
		"undoable": false,
		"reason": "Breakpoints are editor state, not scene edits",
	}}


## Remove every breakpoint, or only those in `path`.
func debugger_clear_breakpoints(params: Dictionary) -> Dictionary:
	var only_path := str(params.get("path", ""))
	if not only_path.is_empty():
		var path_err: Variant = McpPathValidator.path_error(only_path)
		if path_err != null:
			return path_err
	var removed: Array[Dictionary] = []
	for bp: Dictionary in list_breakpoints():
		if not only_path.is_empty() and bp.path != only_path:
			continue
		var code_edit := _open_code_edit(bp.path, bp.line)
		if code_edit == null or bp.line > code_edit.get_line_count():
			continue
		code_edit.set_line_as_breakpoint(int(bp.line) - 1, false)
		removed.append(bp)
	return {"data": {
		"removed": removed,
		"removed_count": removed.size(),
		"breakpoints": list_breakpoints(),
		"undoable": false,
		"reason": "Breakpoints are editor state, not scene edits",
	}}


## --- helpers ------------------------------------------------------------------


static func _state_payload(plugin: McpDebuggerPlugin) -> Dictionary:
	var snapshot := plugin.get_break_snapshot()
	var running := EditorInterface.is_playing_scene()
	var breaked: bool = running and bool(snapshot.active)
	var payload := {
		"running": running,
		"breaked": breaked,
		"can_debug": breaked and bool(snapshot.can_debug),
		"reason": str(snapshot.reason) if breaked else "",
		"frames": plugin.scrape_stack_frames() if breaked else [],
		"breakpoints": list_breakpoints(),
	}
	if breaked and not payload.can_debug:
		payload["hint"] = "Stopped on a script error: inspect frames and debugger_variables, then fix the error. Stepping may be unavailable; debugger_continue or project_manage(op=\"stop\") leaves the break."
	elif breaked and payload.frames.is_empty():
		payload["hint"] = "Paused outside script code, so there is no script stack. Set a breakpoint (breakpoint_set) to stop inside a script."
	return payload


static func _require_break(plugin: McpDebuggerPlugin) -> Dictionary:
	if not EditorInterface.is_playing_scene():
		return _game_not_running()
	if not bool(plugin.get_break_snapshot().active):
		return ErrorCodes.make(ErrorCodes.INVALID_PARAMS,
			"Game is running but not stopped in the debugger — set a breakpoint (breakpoint_set) or pause (debugger_pause) first")
	return {}


static func _game_not_running() -> Dictionary:
	return ErrorCodes.make_not_ready(
		ErrorCodes.SUB_EDITOR_GAME_NOT_RUNNING,
		"Game is not running — start the project first", false,
		"Start the game with project_run (or wait for the user to run it), then retry.")


static func _bridge_unavailable() -> Dictionary:
	return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR,
		"Debugger bridge unavailable — plugin may not be fully initialised")


## The Debugger dock's stack Tree and stack-variables inspector, taken from the
## ScriptEditorDebugger whose stack is populated (one exists per session).
static func find_debugger_parts() -> Dictionary:
	var base := EditorInterface.get_base_control()
	if base == null:
		return {}
	var debuggers: Array[Node] = []
	McpDebuggerPlugin._collect_nodes_of_class(base, "ScriptEditorDebugger", debuggers)
	for dbg: Node in debuggers:
		var trees: Array[Node] = []
		McpDebuggerPlugin._collect_nodes_of_class(dbg, "Tree", trees)
		for candidate: Node in trees:
			if McpDebuggerPlugin._frames_from_stack_tree(candidate as Tree).is_empty():
				continue
			var inspectors: Array[Node] = []
			McpDebuggerPlugin._collect_nodes_of_class(dbg, "EditorDebuggerInspector", inspectors)
			return {
				"tree": candidate,
				"inspector": inspectors[0] if not inspectors.is_empty() else null,
			}
	return {}


static func _stack_items(tree: Tree) -> Array[TreeItem]:
	var items: Array[TreeItem] = []
	var root := tree.get_root()
	if root == null:
		return items
	var item := root.get_first_child()
	while item != null:
		items.append(item)
		item = item.get_next()
	return items


## Group the inspector's "Locals/x"-style properties by scope.
static func read_frame_variables(inspector: Object) -> Dictionary:
	var scopes := {"locals": [], "members": [], "globals": []}
	var truncated := false
	var source: Object = null
	if inspector != null and inspector.has_method("get_edited_object"):
		source = inspector.call("get_edited_object")
	if source != null:
		for prop: Dictionary in source.get_property_list():
			var prop_name := str(prop.get("name", ""))
			for prefix: String in VARIABLE_SCOPES:
				if not prop_name.begins_with(prefix):
					continue
				var bucket: Array = scopes[VARIABLE_SCOPES[prefix]]
				if bucket.size() >= MAX_VARIABLES_PER_SCOPE:
					truncated = true
					break
				var is_object := int(prop.get("hint", PROPERTY_HINT_NONE)) == PROPERTY_HINT_OBJECT_ID
				bucket.append(describe_variable(prop_name.trim_prefix(prefix), source.get(prop_name), is_object))
				break
	var result := scopes.duplicate()
	result["truncated"] = truncated
	return result


## {name, type, value}; large values become a bounded preview. The debugger
## sends Object values as instance ids (hint PROPERTY_HINT_OBJECT_ID).
static func describe_variable(var_name: String, value: Variant, is_object: bool = false) -> Dictionary:
	if is_object:
		return {"name": var_name, "type": "Object", "value": {"object_id": value}}
	var entry := {"name": var_name, "type": type_string(typeof(value))}
	var serialized: Variant = VariantSerializer.serialize(value)
	if JSON.stringify(serialized).length() > MAX_VALUE_JSON_CHARS:
		entry["value"] = str(value).left(VALUE_PREVIEW_CHARS)
		entry["truncated"] = true
	else:
		entry["value"] = serialized
	return entry


static func _variable_count(scopes: Dictionary) -> int:
	return scopes.locals.size() + scopes.members.size() + scopes.globals.size()


## ScriptEditor.get_breakpoints() entries are "res://path.gd:<1-based line>".
static func list_breakpoints() -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	var script_editor := EditorInterface.get_script_editor()
	if script_editor == null:
		return out
	for raw: String in script_editor.get_breakpoints():
		var parsed := parse_breakpoint(raw)
		if not parsed.is_empty():
			out.append(parsed)
	return out


static func parse_breakpoint(raw: String) -> Dictionary:
	var sep := raw.rfind(":")
	if sep <= 0:
		return {}
	var line_text := raw.substr(sep + 1)
	if not line_text.is_valid_int():
		return {}
	return {"path": raw.substr(0, sep), "line": int(line_text)}


## Open `path` in the script editor (without grabbing focus) and return its
## CodeEdit, or null.
static func _open_code_edit(path: String, line: int) -> CodeEdit:
	var script := ResourceLoader.load(path) as Script
	if script == null:
		return null
	EditorInterface.edit_script(script, maxi(line, 1), 0, false)
	var script_editor := EditorInterface.get_script_editor()
	if script_editor == null:
		return null
	var current := script_editor.get_current_editor()
	if current == null:
		return null
	return current.get_base_editor() as CodeEdit


## `static` coroutines: they must outlive this RefCounted handler, which an
## editor_reload_plugin can free mid-await (same rule as SceneHandler).
static func _finish_variables_deferred(connection: McpConnection, request_id: String, frame: int) -> void:
	var work := ScriptWork.begin("debugger_variables")
	await _settle_variables(connection, request_id, frame)
	ScriptWork.finish(work)


static func _settle_variables(connection: McpConnection, request_id: String, frame: int) -> void:
	if not is_instance_valid(connection):
		return
	var tree := connection.get_tree()
	if tree == null:
		return
	await tree.process_frame
	var deadline := Time.get_ticks_msec() + SETTLE_MAX_MSEC
	var last_count := -1
	var stable_since := Time.get_ticks_msec()
	var payload := {}
	var complete := false
	while Time.get_ticks_msec() < deadline:
		payload = read_frame_variables(find_debugger_parts().get("inspector"))
		var count := _variable_count(payload)
		if count != last_count:
			last_count = count
			stable_since = Time.get_ticks_msec()
		elif Time.get_ticks_msec() - stable_since >= VARIABLES_STABLE_MSEC:
			complete = true
			break
		await tree.process_frame
	if not is_instance_valid(connection):
		return
	payload["frame"] = frame
	payload["complete"] = complete
	connection.send_deferred_response(request_id, {"data": payload})


static func _finish_control_deferred(
	connection: McpConnection, request_id: String, plugin: McpDebuggerPlugin,
	action: String, serial_before: int,
) -> void:
	var work := ScriptWork.begin("debugger_control")
	await _settle_control(connection, request_id, plugin, action, serial_before)
	ScriptWork.finish(work)


## Wait for a break newer than `serial_before` whose stack has been dumped.
static func _settle_control(
	connection: McpConnection, request_id: String, plugin: McpDebuggerPlugin,
	action: String, serial_before: int,
) -> void:
	if not is_instance_valid(connection):
		return
	var tree := connection.get_tree()
	if tree == null:
		return
	await tree.process_frame
	var deadline := Time.get_ticks_msec() + SETTLE_MAX_MSEC
	var new_break_msec := -1
	while Time.get_ticks_msec() < deadline:
		if not is_instance_valid(plugin) or not EditorInterface.is_playing_scene():
			break
		var snapshot := plugin.get_break_snapshot()
		if snapshot.active and int(snapshot.serial) != serial_before:
			if not plugin.scrape_stack_frames().is_empty():
				break
			## A pause outside script code never gets a stack dump; give the
			## dock a short window, then report the frameless break.
			if new_break_msec < 0:
				new_break_msec = Time.get_ticks_msec()
			elif Time.get_ticks_msec() - new_break_msec >= FRAMELESS_BREAK_MSEC:
				break
		await tree.process_frame
	if not is_instance_valid(connection):
		return
	var payload := _state_payload(plugin) if is_instance_valid(plugin) else {}
	payload["action"] = action
	if not payload.get("breaked", false):
		payload["settle"] = "running" if EditorInterface.is_playing_scene() else "stopped"
	connection.send_deferred_response(request_id, {"data": payload})
