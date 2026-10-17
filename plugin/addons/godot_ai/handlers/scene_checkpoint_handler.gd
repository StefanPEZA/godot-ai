@tool
extends "res://addons/godot_ai/handlers/command_handler.gd"

## Scene checkpoints and diffs.
##
## A checkpoint is a snapshot an agent takes before a risky multi-step edit:
## the edited scene's current in-memory state (packed and saved as a .tscn)
## plus copies of any files it names, such as scripts it is about to patch
## through tools the editor cannot undo. `checkpoint_restore` puts all of it
## back. The editor's undo history cannot be driven from scripts
## (EditorUndoRedoManager exposes no undo()), so restore writes the snapshot
## to the scene file and reloads the scene; it first takes a safety
## checkpoint of the current state, so a restore can itself be restored.
##
## `diff_scene` compares SceneStates: what would be saved, not live runtime
## state. Nodes are keyed by their path relative to the scene root, so a
## rename reads as one node removed and another added.

const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")
const VariantSerializer := preload("res://addons/godot_ai/utils/variant_serializer.gd")
const SceneHandler := preload("res://addons/godot_ai/handlers/scene_handler.gd")

const CHECKPOINT_ROOT := "user://godot_ai/checkpoints"
const MANIFEST_FILE := "manifest.json"
const SCENE_FILE := "scene.tscn"
const MAX_CHECKPOINTS := 20
const MAX_FILES := 64
const MAX_TOTAL_FILE_BYTES := 32 * 1024 * 1024
const MAX_CHANGED_NODES := 200
const MAX_PROPERTIES_PER_NODE := 50
const MAX_VALUE_JSON_CHARS := 2000
const VALUE_PREVIEW_CHARS := 200
## Built-in sub-resources are compared by content down to this depth.
const RESOURCE_SIGNATURE_DEPTH := 4

var _connection: McpConnection


func _init(connection: McpConnection = null) -> void:
	_connection = connection


# ----- checkpoint -----

func create_checkpoint(params: Dictionary) -> Dictionary:
	var files_param: Variant = params.get("files", [])
	if files_param == null:
		files_param = []
	if not files_param is Array:
		return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "files must be an array of res:// paths")
	var include_scene: bool = params.get("include_scene", true)
	var root: Node = EditorInterface.get_edited_scene_root() if include_scene else null
	if include_scene and root == null:
		return ErrorCodes.make_not_ready(ErrorCodes.SUB_EDITOR_NO_SCENE,
			"No scene is open to checkpoint; open one, or pass include_scene=false with files", false)
	if root != null and root.scene_file_path.is_empty():
		return ErrorCodes.make(ErrorCodes.INVALID_PARAMS,
			"The edited scene has never been saved, so there is no file to restore into; call scene_manage(op='save_as') first.")
	var file_err := validate_checkpoint_files(files_param)
	if file_err != null:
		return file_err
	if root == null and (files_param as Array).is_empty():
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM,
			"Nothing to checkpoint: include_scene=false needs a non-empty files list")
	var written := write_checkpoint(root, files_param, str(params.get("name", "")))
	if written.has("error"):
		return written
	return {"data": _manifest_summary(written.manifest)}


func list_checkpoints(_params: Dictionary) -> Dictionary:
	var out: Array = []
	for manifest: Dictionary in read_all_manifests():
		out.append(_manifest_summary(manifest))
	return {"data": {"checkpoints": out, "count": out.size(), "storage": CHECKPOINT_ROOT}}


## Returns an error dict, or null when every path is a checkpointable file.
static func validate_checkpoint_files(files: Array) -> Variant:
	if files.size() > MAX_FILES:
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE,
			"files: at most %d paths per checkpoint (got %d)" % [MAX_FILES, files.size()])
	var total := 0
	for file_variant in files:
		var path := str(file_variant)
		var path_err: Variant = McpPathValidator.path_error(path, "files", true)
		if path_err != null:
			return path_err
		if DirAccess.dir_exists_absolute(path):
			return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE,
				"files: %s is a directory; list the files inside it instead" % path)
		if FileAccess.file_exists(path):
			var handle := FileAccess.open(path, FileAccess.READ)
			if handle != null:
				total += handle.get_length()
				handle.close()
	if total > MAX_TOTAL_FILE_BYTES:
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE,
			"files: %d bytes in total, above the %d byte checkpoint limit" % [total, MAX_TOTAL_FILE_BYTES])
	return null


## Snapshot `root` (may be null) and `file_paths` under a new checkpoint id.
## Returns {"manifest": Dictionary} or an error dict.
static func write_checkpoint(root: Node, file_paths: Array, label: String, keep_id: String = "") -> Dictionary:
	var id := _new_checkpoint_id()
	var dir := checkpoint_dir(id)
	if DirAccess.make_dir_recursive_absolute(dir + "/files") != OK:
		return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Failed to create checkpoint directory %s" % dir)
	var manifest := {
		"id": id,
		"name": label,
		"created_at": Time.get_datetime_string_from_system(true),
		"created_msec": int(Time.get_unix_time_from_system() * 1000.0),
		"has_scene": root != null,
		"scene_path": root.scene_file_path if root != null else "",
		"files": [],
	}
	if root != null:
		var packed := PackedScene.new()
		var pack_err := packed.pack(root)
		if pack_err != OK:
			_remove_dir_recursive(dir)
			return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR,
				"Failed to pack the edited scene: %s" % error_string(pack_err))
		var save_err := ResourceSaver.save(packed, dir + "/" + SCENE_FILE)
		if save_err != OK:
			_remove_dir_recursive(dir)
			return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR,
				"Failed to save the scene snapshot: %s" % error_string(save_err))
	var index := 0
	for file_variant in file_paths:
		var path := str(file_variant)
		var entry := {"path": path, "existed": FileAccess.file_exists(path), "size": 0, "blob": ""}
		if entry.existed:
			var bytes := FileAccess.get_file_as_bytes(path)
			entry.blob = "files/%d.bin" % index
			entry.size = bytes.size()
			var blob := FileAccess.open(dir + "/" + entry.blob, FileAccess.WRITE)
			if blob == null:
				_remove_dir_recursive(dir)
				return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Failed to back up %s" % path)
			blob.store_buffer(bytes)
			blob.close()
		manifest.files.append(entry)
		index += 1
	var manifest_file := FileAccess.open(dir + "/" + MANIFEST_FILE, FileAccess.WRITE)
	if manifest_file == null:
		_remove_dir_recursive(dir)
		return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Failed to write the checkpoint manifest")
	manifest_file.store_string(JSON.stringify(manifest, "\t"))
	manifest_file.close()
	_prune_checkpoints(keep_id)
	return {"manifest": manifest}


# ----- restore -----

func restore_checkpoint(params: Dictionary) -> Dictionary:
	var id := str(params.get("checkpoint_id", ""))
	if id.is_empty():
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM, "Missing required param: checkpoint_id")
	var manifest := read_manifest(id)
	if manifest.is_empty():
		return ErrorCodes.make(ErrorCodes.RESOURCE_NOT_FOUND,
			"No checkpoint '%s'; scene_manage(op='checkpoint_list') shows the available ids" % id)
	var dir := checkpoint_dir(id)
	var scene_path: String = manifest.get("scene_path", "")
	var has_scene: bool = manifest.get("has_scene", false)
	var snapshot: PackedScene = null
	if has_scene:
		snapshot = ResourceLoader.load(dir + "/" + SCENE_FILE, "PackedScene", ResourceLoader.CACHE_MODE_IGNORE) as PackedScene
		if snapshot == null:
			return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Checkpoint %s has an unreadable scene snapshot" % id)

	## Safety checkpoint of everything this restore overwrites. A scene that is
	## open in the editor is packed with its unsaved edits; one that is not is
	## backed up as a plain file.
	var root := EditorInterface.get_edited_scene_root()
	var scene_is_edited := has_scene and root != null and root.scene_file_path == scene_path
	var safety_files: Array = []
	for entry: Dictionary in manifest.get("files", []):
		safety_files.append(entry.path)
	if has_scene and not scene_is_edited:
		safety_files.append(scene_path)
	var safety := write_checkpoint(root if scene_is_edited else null, safety_files, "before restoring %s" % id, id)
	if safety.has("error"):
		return safety

	var efs := EditorInterface.get_resource_filesystem()
	if has_scene:
		var prior_uid := ResourceLoader.get_resource_uid(scene_path) if FileAccess.file_exists(scene_path) else ResourceUID.INVALID_ID
		var save_err := ResourceSaver.save(snapshot, scene_path)
		if save_err == OK:
			save_err = McpResourceIO.ensure_uid(scene_path, prior_uid)
		if save_err != OK:
			return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR,
				"Failed to write %s: %s (safety checkpoint %s holds the previous state)" % [
					scene_path, error_string(save_err), safety.manifest.id])
		if efs != null:
			efs.update_file(scene_path)

	var restored_files := restore_files(dir, manifest.get("files", []), efs)
	var payload := {
		"checkpoint_id": id,
		"safety_checkpoint_id": safety.manifest.id,
		"scene_path": scene_path,
		"scene_restored": has_scene,
		"files": restored_files,
		"undoable": false,
		"reason": "Restore rewrites files on disk; restore safety_checkpoint_id to go back",
	}
	if not has_scene:
		return {"data": payload}

	var open_scenes := Array(EditorInterface.get_open_scenes())
	payload["reloaded"] = scene_path in open_scenes
	if not payload.reloaded:
		## Not in a tab, but other scenes may instance it from the cache.
		if ResourceLoader.has_cached(scene_path):
			ResourceLoader.load(scene_path, "", ResourceLoader.CACHE_MODE_REPLACE)
		return {"data": payload}
	var prev_root_id := root.get_instance_id() if scene_is_edited else 0
	EditorInterface.reload_scene_from_path(scene_path)
	var request_id: String = params.get("_request_id", "")
	if scene_is_edited and _connection != null and not request_id.is_empty():
		SceneHandler._finish_open_scene_deferred(_connection, request_id, scene_path, prev_root_id, payload)
		return McpDispatcher.DEFERRED_RESPONSE
	return {"data": payload}


## Write each backed-up file back, and delete the ones that did not exist when
## the checkpoint was taken. Cached resources (scripts, shaders) reload in
## place so editors and later loads see the restored content.
static func restore_files(dir: String, entries: Array, efs: EditorFileSystem) -> Array:
	var out: Array = []
	for entry: Dictionary in entries:
		var path: String = entry.path
		var status := "unchanged"
		if entry.get("existed", false):
			var bytes := FileAccess.get_file_as_bytes(dir + "/" + str(entry.blob))
			var current := FileAccess.get_file_as_bytes(path) if FileAccess.file_exists(path) else PackedByteArray()
			if not FileAccess.file_exists(path) or current != bytes:
				DirAccess.make_dir_recursive_absolute(path.get_base_dir())
				var handle := FileAccess.open(path, FileAccess.WRITE)
				if handle == null:
					out.append({"path": path, "status": "failed"})
					continue
				handle.store_buffer(bytes)
				handle.close()
				status = "restored"
		elif FileAccess.file_exists(path):
			DirAccess.remove_absolute(path)
			status = "removed"
		if status != "unchanged":
			if efs != null:
				efs.update_file(path)
			if status == "restored" and ResourceLoader.has_cached(path):
				ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_REPLACE)
		out.append({"path": path, "status": status})
	return out


# ----- diff -----

func diff_scene(params: Dictionary) -> Dictionary:
	var scene_check := McpNodeValidator.require_scene_or_error()
	if scene_check.has("error"):
		return scene_check
	var root: Node = scene_check.scene_root
	var id := str(params.get("checkpoint_id", ""))
	var baseline: PackedScene = null
	var data := {"scene_path": root.scene_file_path}
	var manifest := {}
	if id.is_empty():
		if root.scene_file_path.is_empty() or not FileAccess.file_exists(root.scene_file_path):
			return ErrorCodes.make(ErrorCodes.RESOURCE_NOT_FOUND,
				"The edited scene has no saved file to diff against; save it, or pass a checkpoint_id")
		baseline = ResourceLoader.load(root.scene_file_path, "PackedScene", ResourceLoader.CACHE_MODE_IGNORE) as PackedScene
		data["baseline"] = "saved"
	else:
		manifest = read_manifest(id)
		if manifest.is_empty():
			return ErrorCodes.make(ErrorCodes.RESOURCE_NOT_FOUND,
				"No checkpoint '%s'; scene_manage(op='checkpoint_list') shows the available ids" % id)
		data["baseline"] = "checkpoint"
		data["checkpoint_id"] = id
		if manifest.get("has_scene", false):
			baseline = ResourceLoader.load(checkpoint_dir(id) + "/" + SCENE_FILE, "PackedScene", ResourceLoader.CACHE_MODE_IGNORE) as PackedScene
			if manifest.get("scene_path", "") != root.scene_file_path:
				data["warning"] = "Checkpoint %s is of %s, not the edited scene" % [id, manifest.scene_path]
		data["files"] = diff_files(checkpoint_dir(id), manifest.get("files", []))
	if baseline == null and (id.is_empty() or manifest.get("has_scene", false)):
		return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Could not load the baseline scene for the diff")
	var current := PackedScene.new()
	var pack_err := current.pack(root)
	if pack_err != OK:
		return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Failed to pack the edited scene: %s" % error_string(pack_err))
	if baseline != null:
		data.merge(compare_states(baseline.get_state(), current.get_state()))
	var files_changed := 0
	for entry: Dictionary in data.get("files", []):
		if entry.status != "unchanged":
			files_changed += 1
	data["has_changes"] = int(data.get("change_count", 0)) > 0 or files_changed > 0
	return {"data": data}


static func diff_files(dir: String, entries: Array) -> Array:
	var out: Array = []
	for entry: Dictionary in entries:
		var path: String = entry.path
		var exists := FileAccess.file_exists(path)
		var status := "unchanged"
		if not entry.get("existed", false):
			status = "created" if exists else "unchanged"
		elif not exists:
			status = "deleted"
		elif FileAccess.get_file_as_bytes(path) != FileAccess.get_file_as_bytes(dir + "/" + str(entry.blob)):
			status = "modified"
		out.append({"path": path, "status": status})
	return out


## Compare two SceneStates. Paths in the result are relative to the scene
## root ("." is the root itself).
static func compare_states(before: SceneState, after: SceneState) -> Dictionary:
	var a := _index_state(before)
	var b := _index_state(after)
	var added: Array = []
	var removed: Array = []
	var changed: Array = []
	var truncated := false
	for path: String in b.nodes:
		if not a.nodes.has(path):
			added.append(_node_label(path, b.nodes[path]))
	for path: String in a.nodes:
		if not b.nodes.has(path):
			removed.append(_node_label(path, a.nodes[path]))
	for path: String in b.nodes:
		if not a.nodes.has(path):
			continue
		var change := _compare_node(path, a.nodes[path], b.nodes[path])
		if change.is_empty():
			continue
		if changed.size() >= MAX_CHANGED_NODES:
			truncated = true
			break
		changed.append(change)
	var connections_added: Array = []
	var connections_removed: Array = []
	for key: String in b.connections:
		if not a.connections.has(key):
			connections_added.append(b.connections[key])
	for key: String in a.connections:
		if not b.connections.has(key):
			connections_removed.append(a.connections[key])
	var change_count := added.size() + removed.size() + changed.size() + connections_added.size() + connections_removed.size()
	return {
		"added": added,
		"removed": removed,
		"changed": changed,
		"connections_added": connections_added,
		"connections_removed": connections_removed,
		"change_count": change_count,
		"truncated": truncated,
	}


static func _index_state(state: SceneState) -> Dictionary:
	var nodes := {}
	for i: int in state.get_node_count():
		var path := _relative_path(state.get_node_path(i))
		var instance := state.get_node_instance(i)
		var props := {}
		for j: int in state.get_node_property_count(i):
			props[String(state.get_node_property_name(i, j))] = state.get_node_property_value(i, j)
		nodes[path] = {
			"name": String(state.get_node_name(i)),
			"type": String(state.get_node_type(i)),
			"instance": instance.resource_path if instance != null else "",
			"props": props,
			"groups": Array(state.get_node_groups(i)),
		}
	var connections := {}
	for i: int in state.get_connection_count():
		var entry := {
			"source": _relative_path(state.get_connection_source(i)),
			"signal": String(state.get_connection_signal(i)),
			"target": _relative_path(state.get_connection_target(i)),
			"method": String(state.get_connection_method(i)),
			"flags": state.get_connection_flags(i),
		}
		var binds := state.get_connection_binds(i)
		if not binds.is_empty():
			entry["binds"] = VariantSerializer.serialize(binds)
		var key := "%s|%s|%s|%s|%d|%s" % [entry.source, entry.signal, entry.target, entry.method, entry.flags, var_to_str(binds)]
		connections[key] = entry
	return {"nodes": nodes, "connections": connections}


static func _relative_path(path: NodePath) -> String:
	var text := String(path)
	if text.begins_with("./"):
		text = text.substr(2)
	return "." if text.is_empty() else text


static func _node_label(path: String, info: Dictionary) -> Dictionary:
	var label := {"path": path, "type": info.type}
	if not str(info.instance).is_empty():
		label["instance"] = info.instance
	return label


static func _compare_node(path: String, before: Dictionary, after: Dictionary) -> Dictionary:
	var change := {}
	if before.type != after.type:
		change["type"] = {"old": before.type, "new": after.type}
	if before.instance != after.instance:
		change["instance"] = {"old": before.instance, "new": after.instance}
	if path == "." and before.name != after.name:
		change["name"] = {"old": before.name, "new": after.name}
	var properties: Array = []
	var names: Array = before.props.keys()
	for name: String in after.props:
		if not before.props.has(name):
			names.append(name)
	var props_truncated := false
	for name: String in names:
		var has_old: bool = before.props.has(name)
		var has_new: bool = after.props.has(name)
		var old_value: Variant = before.props.get(name)
		var new_value: Variant = after.props.get(name)
		if has_old and has_new and resource_signature(old_value, RESOURCE_SIGNATURE_DEPTH) == resource_signature(new_value, RESOURCE_SIGNATURE_DEPTH):
			continue
		if properties.size() >= MAX_PROPERTIES_PER_NODE:
			props_truncated = true
			break
		## A side without the property stores the class default.
		properties.append({
			"name": name,
			"old": display_value(old_value) if has_old else "<default>",
			"new": display_value(new_value) if has_new else "<default>",
		})
	if not properties.is_empty():
		change["properties"] = properties
	if props_truncated:
		change["properties_truncated"] = true
	var groups_added: Array = []
	var groups_removed: Array = []
	for group in after.groups:
		if not group in before.groups:
			groups_added.append(group)
	for group in before.groups:
		if not group in after.groups:
			groups_removed.append(group)
	if not groups_added.is_empty():
		change["groups_added"] = groups_added
	if not groups_removed.is_empty():
		change["groups_removed"] = groups_removed
	if change.is_empty():
		return {}
	change["path"] = path
	change["node_type"] = after.type
	return change


## Comparable form of a stored value. External resources compare by path;
## built-in ones by class and stored properties, so a snapshot's freshly
## loaded copy matches the live original.
static func resource_signature(value: Variant, depth: int) -> Variant:
	if value is Resource:
		var res: Resource = value
		if not res.resource_path.is_empty() and not res.resource_path.contains("::"):
			return {"__resource": res.resource_path}
		if depth <= 0:
			return {"__class": res.get_class()}
		var props := {}
		for prop: Dictionary in res.get_property_list():
			if (prop.usage & PROPERTY_USAGE_STORAGE) == 0 or prop.name == "resource_path":
				continue
			props[prop.name] = resource_signature(res.get(prop.name), depth - 1)
		return {"__class": res.get_class(), "props": props}
	if value is Array:
		var arr: Array = []
		for item in value:
			arr.append(resource_signature(item, depth))
		return arr
	if value is Dictionary:
		var dict := {}
		for key in value:
			dict[key] = resource_signature(value[key], depth)
		return dict
	if value is Object:
		return {"__object": (value as Object).get_class()}
	return value


static func display_value(value: Variant) -> Variant:
	if value is Resource:
		var res: Resource = value
		var external := not res.resource_path.is_empty() and not res.resource_path.contains("::")
		return {"resource": res.get_class(), "path": res.resource_path if external else "(built-in)"}
	var serialized: Variant = VariantSerializer.serialize(value)
	var text := JSON.stringify(serialized)
	if text.length() > MAX_VALUE_JSON_CHARS:
		return {"preview": text.substr(0, VALUE_PREVIEW_CHARS), "truncated": true, "type": type_string(typeof(value))}
	return serialized


# ----- storage -----

static func checkpoint_dir(id: String) -> String:
	return CHECKPOINT_ROOT + "/" + id


static func read_manifest(id: String) -> Dictionary:
	if id.is_empty() or id.contains("/") or id.contains("\\") or id.contains(".."):
		return {}
	var path := checkpoint_dir(id) + "/" + MANIFEST_FILE
	if not FileAccess.file_exists(path):
		return {}
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	return parsed if parsed is Dictionary else {}


## Newest first.
static func read_all_manifests() -> Array:
	var out: Array = []
	if not DirAccess.dir_exists_absolute(CHECKPOINT_ROOT):
		return out
	for id: String in DirAccess.get_directories_at(CHECKPOINT_ROOT):
		var manifest := read_manifest(id)
		if not manifest.is_empty():
			out.append(manifest)
	out.sort_custom(func(x: Dictionary, y: Dictionary) -> bool:
		return int(x.get("created_msec", 0)) > int(y.get("created_msec", 0)))
	return out


static func _manifest_summary(manifest: Dictionary) -> Dictionary:
	var files: Array = []
	for entry: Dictionary in manifest.get("files", []):
		files.append(entry.path)
	return {
		"checkpoint_id": manifest.get("id", ""),
		"name": manifest.get("name", ""),
		"created_at": manifest.get("created_at", ""),
		"scene_path": manifest.get("scene_path", ""),
		"has_scene": manifest.get("has_scene", false),
		"files": files,
	}


static func _new_checkpoint_id() -> String:
	return "cp_%d_%06x" % [int(Time.get_unix_time_from_system() * 1000.0), randi() % 0xFFFFFF]


## `keep_id` survives pruning: a restore writes its safety checkpoint while it
## still needs the blobs of the checkpoint being restored.
static func _prune_checkpoints(keep_id: String) -> void:
	var manifests := read_all_manifests()
	for i: int in range(MAX_CHECKPOINTS, manifests.size()):
		if str(manifests[i].id) != keep_id:
			_remove_dir_recursive(checkpoint_dir(str(manifests[i].id)))


static func _remove_dir_recursive(dir: String) -> void:
	if not DirAccess.dir_exists_absolute(dir):
		return
	for sub: String in DirAccess.get_directories_at(dir):
		_remove_dir_recursive(dir + "/" + sub)
	for file: String in DirAccess.get_files_at(dir):
		DirAccess.remove_absolute(dir + "/" + file)
	DirAccess.remove_absolute(dir)
