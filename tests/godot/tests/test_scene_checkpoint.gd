@tool
extends McpTestSuite

const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")
const CheckpointHandler := preload("res://addons/godot_ai/handlers/scene_checkpoint_handler.gd")

## Scene diff logic runs on hand-built scenes and checkpoint round trips use
## files only, so nothing here touches the edited scene. Restoring a scene
## checkpoint reloads the open scene and is covered by the live smoke.

const FIXTURE_PATH := "res://tests/_mcp_checkpoint_fixture.txt"
const CREATED_PATH := "res://tests/_mcp_checkpoint_created.txt"

var _handler: CheckpointHandler
var _created_ids: Array[String] = []


func suite_name() -> String:
	return "scene_checkpoint"


func suite_setup(_ctx: Dictionary) -> void:
	_handler = CheckpointHandler.new()


func suite_teardown() -> void:
	for id: String in _created_ids:
		CheckpointHandler._remove_dir_recursive(CheckpointHandler.checkpoint_dir(id))
	for path in [FIXTURE_PATH, CREATED_PATH]:
		if FileAccess.file_exists(path):
			DirAccess.remove_absolute(path)


func _write(path: String, text: String) -> void:
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string(text)
	file.close()


func _track(result: Dictionary) -> void:
	if result.has("data"):
		for key in ["checkpoint_id", "safety_checkpoint_id"]:
			if result.data.has(key):
				_created_ids.append(str(result.data[key]))


func _build_scene() -> Node3D:
	var root := Node3D.new()
	root.name = "Root"
	var mesh := MeshInstance3D.new()
	mesh.name = "Mesh"
	root.add_child(mesh)
	mesh.owner = root
	return root


func _state_of(root: Node) -> SceneState:
	var packed := PackedScene.new()
	packed.pack(root)
	return packed.get_state()


# ----- compare_states -----

func test_identical_scenes_have_no_changes() -> void:
	var root := _build_scene()
	var diff := CheckpointHandler.compare_states(_state_of(root), _state_of(root))
	root.free()
	assert_eq(diff.change_count, 0)
	assert_eq(diff.added.size(), 0)
	assert_eq(diff.changed.size(), 0)


func test_reports_added_removed_and_changed_nodes() -> void:
	var root := _build_scene()
	var gone := Node.new()
	gone.name = "Gone"
	root.add_child(gone)
	gone.owner = root
	var before := _state_of(root)
	gone.free()
	var extra := Node3D.new()
	extra.name = "Extra"
	root.add_child(extra)
	extra.owner = root
	(root.get_node("Mesh") as Node3D).position = Vector3(1, 2, 3)
	var diff := CheckpointHandler.compare_states(before, _state_of(root))
	root.free()
	assert_eq(diff.added, [{"path": "Extra", "type": "Node3D"}])
	assert_eq(diff.removed, [{"path": "Gone", "type": "Node"}])
	assert_eq(diff.changed.size(), 1)
	var change: Dictionary = diff.changed[0]
	assert_eq(change.path, "Mesh")
	## Node3D stores `transform`, not `position`: the diff reports saved data.
	assert_eq(change.properties[0].name, "transform")
	assert_eq(change.properties[0].old, "<default>")
	assert_eq(change.properties[0].new.origin, {"x": 1.0, "y": 2.0, "z": 3.0})
	assert_eq(diff.change_count, 3)


func test_reports_root_rename_groups_and_connections() -> void:
	var root := _build_scene()
	var before := _state_of(root)
	root.name = "Renamed"
	var mesh := root.get_node("Mesh")
	mesh.add_to_group("enemies", true)
	mesh.connect("visibility_changed", Callable(root, "queue_free"), CONNECT_PERSIST)
	var diff := CheckpointHandler.compare_states(before, _state_of(root))
	root.free()
	var by_path := {}
	for change: Dictionary in diff.changed:
		by_path[change.path] = change
	assert_eq(by_path["."].name, {"old": "Root", "new": "Renamed"})
	assert_eq(by_path["Mesh"].groups_added, ["enemies"])
	assert_eq(diff.connections_added.size(), 1)
	assert_eq(diff.connections_added[0].signal, "visibility_changed")
	assert_eq(diff.connections_added[0].source, "Mesh")
	assert_eq(diff.connections_added[0].target, ".")


func test_built_in_resource_copies_compare_by_content() -> void:
	var box := BoxMesh.new()
	box.size = Vector3(2, 2, 2)
	var copy: BoxMesh = box.duplicate()
	var depth := CheckpointHandler.RESOURCE_SIGNATURE_DEPTH
	assert_eq(CheckpointHandler.resource_signature(box, depth), CheckpointHandler.resource_signature(copy, depth),
		"a reloaded snapshot's sub-resource must match the live one it was saved from")
	copy.size = Vector3(3, 2, 2)
	assert_ne(CheckpointHandler.resource_signature(box, depth), CheckpointHandler.resource_signature(copy, depth))


func test_built_in_resource_edit_shows_as_property_change() -> void:
	var root := _build_scene()
	var mesh_node: MeshInstance3D = root.get_node("Mesh")
	var box := BoxMesh.new()
	mesh_node.mesh = box
	var before := _state_of(root)
	var after_root := _build_scene()
	var edited: BoxMesh = box.duplicate()
	edited.size = Vector3(5, 1, 1)
	(after_root.get_node("Mesh") as MeshInstance3D).mesh = edited
	var diff := CheckpointHandler.compare_states(before, _state_of(after_root))
	root.free()
	after_root.free()
	assert_eq(diff.changed.size(), 1)
	assert_eq(diff.changed[0].properties[0].name, "mesh")
	assert_eq(diff.changed[0].properties[0].new, {"resource": "BoxMesh", "path": "(built-in)"})


func test_display_value_truncates_large_values() -> void:
	var big := PackedStringArray()
	for i: int in 1000:
		big.append("entry_%d" % i)
	var shown: Variant = CheckpointHandler.display_value(big)
	assert_true(shown is Dictionary and shown.get("truncated", false))


# ----- validation -----

func test_checkpoint_rejects_non_array_files() -> void:
	assert_is_error(_handler.create_checkpoint({"files": "res://a.gd", "include_scene": false}), ErrorCodes.WRONG_TYPE)


func test_checkpoint_rejects_directories() -> void:
	assert_is_error(_handler.create_checkpoint({"files": ["res://tests"], "include_scene": false}), ErrorCodes.VALUE_OUT_OF_RANGE)


func test_checkpoint_rejects_traversal() -> void:
	assert_is_error(_handler.create_checkpoint({"files": ["res://../x.txt"], "include_scene": false}), ErrorCodes.VALUE_OUT_OF_RANGE)


func test_checkpoint_rejects_too_many_files() -> void:
	var files := []
	for i: int in CheckpointHandler.MAX_FILES + 1:
		files.append("res://tests/_mcp_none_%d.txt" % i)
	assert_is_error(_handler.create_checkpoint({"files": files, "include_scene": false}), ErrorCodes.VALUE_OUT_OF_RANGE)


func test_checkpoint_without_scene_needs_files() -> void:
	assert_is_error(_handler.create_checkpoint({"include_scene": false}), ErrorCodes.MISSING_REQUIRED_PARAM)


func test_restore_requires_id() -> void:
	assert_is_error(_handler.restore_checkpoint({}), ErrorCodes.MISSING_REQUIRED_PARAM)


func test_restore_rejects_unknown_and_traversal_ids() -> void:
	assert_is_error(_handler.restore_checkpoint({"checkpoint_id": "cp_does_not_exist"}), ErrorCodes.RESOURCE_NOT_FOUND)
	assert_is_error(_handler.restore_checkpoint({"checkpoint_id": "../../etc"}), ErrorCodes.RESOURCE_NOT_FOUND)


# ----- file checkpoint round trip -----

func test_file_checkpoint_restores_modified_and_created_files() -> void:
	_write(FIXTURE_PATH, "original")
	if FileAccess.file_exists(CREATED_PATH):
		DirAccess.remove_absolute(CREATED_PATH)
	var cp := _handler.create_checkpoint({
		"name": "fixture", "files": [FIXTURE_PATH, CREATED_PATH], "include_scene": false})
	_track(cp)
	assert_has_key(cp, "data")
	assert_eq(cp.data.files, [FIXTURE_PATH, CREATED_PATH])

	_write(FIXTURE_PATH, "edited")
	_write(CREATED_PATH, "new file")
	var files := CheckpointHandler.diff_files(
		CheckpointHandler.checkpoint_dir(cp.data.checkpoint_id),
		CheckpointHandler.read_manifest(cp.data.checkpoint_id).files)
	assert_eq(files, [
		{"path": FIXTURE_PATH, "status": "modified"},
		{"path": CREATED_PATH, "status": "created"},
	])

	var restored := _handler.restore_checkpoint({"checkpoint_id": cp.data.checkpoint_id})
	_track(restored)
	assert_has_key(restored, "data")
	assert_eq(FileAccess.get_file_as_string(FIXTURE_PATH), "original")
	assert_false(FileAccess.file_exists(CREATED_PATH), "a file absent at checkpoint time is removed")
	assert_eq(restored.data.files, [
		{"path": FIXTURE_PATH, "status": "restored"},
		{"path": CREATED_PATH, "status": "removed"},
	])
	assert_false(restored.data.scene_restored)

	## The safety checkpoint holds the pre-restore state, so restoring it
	## undoes the restore.
	var undone := _handler.restore_checkpoint({"checkpoint_id": restored.data.safety_checkpoint_id})
	_track(undone)
	assert_eq(FileAccess.get_file_as_string(FIXTURE_PATH), "edited")
	assert_eq(FileAccess.get_file_as_string(CREATED_PATH), "new file")


func test_checkpoint_list_includes_new_checkpoint() -> void:
	_write(FIXTURE_PATH, "listed")
	var cp := _handler.create_checkpoint({"name": "listed", "files": [FIXTURE_PATH], "include_scene": false})
	_track(cp)
	var listed := _handler.list_checkpoints({})
	assert_gt(listed.data.count, 0)
	assert_eq(listed.data.checkpoints[0].checkpoint_id, cp.data.checkpoint_id, "newest first")
	assert_eq(listed.data.checkpoints[0].name, "listed")
