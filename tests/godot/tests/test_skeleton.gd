@tool
extends McpTestSuite

const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")
const SkeletonHandler := preload("res://addons/godot_ai/handlers/skeleton_handler.gd")

## Skeleton ops against a hand-built Skeleton3D under the edited scene:
## Hips -> Spine -> Head, plus Hips -> Hand_L.

const SKELETON_NAME := "McpTestSkeleton"
const PROP_NAME := "McpTestProp"

var _handler: SkeletonHandler
var _undo_redo: EditorUndoRedoManager
var _skeleton: Skeleton3D
var _prop: Node3D


func suite_name() -> String:
	return "skeleton"


func suite_setup(ctx: Dictionary) -> void:
	var scene_root := EditorInterface.get_edited_scene_root()
	if scene_root == null:
		fail_setup("current_scene required")
		return
	_undo_redo = ctx.get("undo_redo")
	_handler = SkeletonHandler.new(_undo_redo)
	_skeleton = Skeleton3D.new()
	_skeleton.name = SKELETON_NAME
	var hips := _skeleton.add_bone("Hips")
	var spine := _skeleton.add_bone("Spine")
	var head := _skeleton.add_bone("Head")
	var hand := _skeleton.add_bone("Hand_L")
	_skeleton.set_bone_parent(spine, hips)
	_skeleton.set_bone_parent(head, spine)
	_skeleton.set_bone_parent(hand, hips)
	_skeleton.set_bone_rest(spine, Transform3D(Basis(), Vector3(0, 0.5, 0)))
	_skeleton.set_bone_rest(head, Transform3D(Basis(), Vector3(0, 0.4, 0)))
	_skeleton.set_bone_rest(hand, Transform3D(Basis(), Vector3(0.6, 0.3, 0)))
	_skeleton.reset_bone_poses()
	scene_root.add_child(_skeleton)
	_skeleton.owner = scene_root
	_prop = Node3D.new()
	_prop.name = PROP_NAME
	scene_root.add_child(_prop)
	_prop.owner = scene_root


func suite_teardown() -> void:
	for node in [_prop, _skeleton]:
		if is_instance_valid(node):
			node.get_parent().remove_child(node)
			node.free()


func _path() -> String:
	return "/Main/%s" % SKELETON_NAME


# ----- read -----

func test_bones_lists_hierarchy_and_rest() -> void:
	var result := _handler.get_bones({"path": _path()})
	assert_has_key(result, "data")
	assert_eq(result.data.bone_count, 4)
	var head: Dictionary = result.data.bones[2]
	assert_eq(head.name, "Head")
	assert_eq(head.parent, "Spine")
	assert_true(absf(head.rest.position.y - 0.4) < 0.0001, "rest offset from Spine")
	assert_false(head.posed)
	assert_eq(result.data.bones[0].parent_index, -1)


func test_bones_paginates() -> void:
	var result := _handler.get_bones({"path": _path(), "offset": 1, "limit": 2, "include_pose": false})
	assert_eq(result.data.bones.size(), 2)
	assert_eq(result.data.bones[0].name, "Spine")
	assert_false(result.data.bones[0].has("pose"))
	assert_true(result.data.truncated)


func test_rejects_non_skeleton() -> void:
	assert_is_error(_handler.get_bones({"path": "/Main/%s" % PROP_NAME}), ErrorCodes.WRONG_TYPE)


func test_unknown_bone_suggests_names() -> void:
	var result := _handler.set_bone_pose({"path": _path(), "bone": "head_bone", "position": [0, 1, 0]})
	assert_is_error(result, ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_contains(result.error.data.suggestions, "Head")


func test_bone_index_out_of_range() -> void:
	assert_is_error(_handler.set_bone_pose({"path": _path(), "bone": 9, "position": [0, 1, 0]}),
		ErrorCodes.VALUE_OUT_OF_RANGE)


# ----- pose -----

func test_set_pose_by_euler_and_undo() -> void:
	var result := _handler.set_bone_pose({"path": _path(), "bone": "Head", "rotation_degrees": {"x": 0, "y": 90, "z": 0}})
	assert_has_key(result, "data")
	assert_true(result.data.posed)
	assert_true(absf(result.data.pose.rotation_degrees.y - 90.0) < 0.01)
	var head := _skeleton.find_bone("Head")
	assert_true(_skeleton.get_bone_pose_rotation(head).is_equal_approx(Quaternion.from_euler(Vector3(0, PI / 2, 0))))
	assert_true(editor_undo(_undo_redo))
	assert_true(_skeleton.get_bone_pose_rotation(head).is_equal_approx(Quaternion.IDENTITY), "undo restores the pose")


func test_set_pose_by_index_with_quaternion_position_scale() -> void:
	var result := _handler.set_bone_pose({
		"path": _path(), "bone": 1,
		"rotation": [0, 0, 0.7071068, 0.7071068], "position": [0, 0.6, 0], "scale": [2, 2, 2],
	})
	assert_has_key(result, "data")
	assert_eq(_skeleton.get_bone_pose_position(1), Vector3(0, 0.6, 0))
	assert_eq(_skeleton.get_bone_pose_scale(1), Vector3(2, 2, 2))
	assert_true(editor_undo(_undo_redo))
	assert_eq(_skeleton.get_bone_pose_position(1), Vector3(0, 0.5, 0))


func test_set_pose_validation() -> void:
	assert_is_error(_handler.set_bone_pose({"path": _path(), "bone": "Head"}), ErrorCodes.MISSING_REQUIRED_PARAM)
	assert_is_error(_handler.set_bone_pose({"path": _path(), "bone": "Head", "rotation": [0, 0, 0, 0]}),
		ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_is_error(_handler.set_bone_pose({"path": _path(), "bone": "Head", "position": "up"}), ErrorCodes.WRONG_TYPE)
	assert_is_error(_handler.set_bone_pose({
		"path": _path(), "bone": "Head", "rotation": [0, 0, 0, 1], "rotation_degrees": [0, 0, 0]}),
		ErrorCodes.INVALID_PARAMS)


func test_reset_pose_restores_rest_and_undoes() -> void:
	_handler.set_bone_pose({"path": _path(), "bone": "Spine", "position": [1, 1, 1]})
	_handler.set_bone_pose({"path": _path(), "bone": "Head", "scale": [3, 3, 3]})
	var result := _handler.reset_pose({"path": _path()})
	assert_eq(result.data.reset_count, 2)
	assert_eq(_skeleton.get_bone_pose_position(1), Vector3(0, 0.5, 0))
	assert_eq(_skeleton.get_bone_pose_scale(2), Vector3.ONE)
	assert_true(editor_undo(_undo_redo), "undo the reset")
	assert_eq(_skeleton.get_bone_pose_position(1), Vector3(1, 1, 1))
	## Unwind the two pose edits.
	assert_true(editor_undo(_undo_redo))
	assert_true(editor_undo(_undo_redo))


func test_reset_pose_at_rest_is_a_no_op() -> void:
	var result := _handler.reset_pose({"path": _path(), "bone": "Hips"})
	assert_eq(result.data.reset_count, 0)
	assert_false(result.data.undoable, "nothing changed, so no undo entry")


# ----- attach -----

func test_attach_creates_attachment_moves_node_and_undoes_in_one_step() -> void:
	_prop.position = Vector3(0, 0, 0.1)
	var result := _handler.attach_to_bone({"path": _path(), "bone": "Hand_L", "node_path": "/Main/%s" % PROP_NAME})
	assert_has_key(result, "data")
	assert_true(result.data.created)
	assert_eq(result.data.attachment_path, "/Main/%s/Hand_LAttachment" % SKELETON_NAME)
	assert_eq(result.data.node_path, "/Main/%s/Hand_LAttachment/%s" % [SKELETON_NAME, PROP_NAME])
	var attachment := _skeleton.get_node("Hand_LAttachment") as BoneAttachment3D
	assert_eq(attachment.bone_name, "Hand_L")
	assert_eq(_prop.get_parent(), attachment)
	assert_eq(_prop.owner, EditorInterface.get_edited_scene_root())
	assert_eq(_prop.position, Vector3(0, 0, 0.1), "local transform is kept as the offset from the bone")
	assert_true(editor_undo(_undo_redo))
	assert_eq(_prop.get_parent(), EditorInterface.get_edited_scene_root(), "one undo restores the prop")
	assert_eq(String(_prop.name), PROP_NAME, "undo keeps the name")
	assert_eq(_prop.owner, EditorInterface.get_edited_scene_root(), "undo keeps the owner")
	assert_false(_skeleton.has_node("Hand_LAttachment"), "and removes the attachment")


func test_moved_node_survives_undo_then_a_new_action() -> void:
	## Regression: a do-reference on the moved node made UndoRedo free it when
	## the next action discarded the redo history, while it was back in the
	## scene.
	_handler.attach_to_bone({"path": _path(), "bone": "Spine", "node_path": "/Main/%s" % PROP_NAME})
	assert_true(editor_undo(_undo_redo))
	var other := _handler.set_bone_pose({"path": _path(), "bone": "Hips", "position": [0, 0.1, 0]})
	assert_has_key(other, "data")
	assert_true(is_instance_valid(_prop), "the prop must not be freed by the discarded redo entry")
	assert_true(editor_undo(_undo_redo))


func test_attach_reuses_existing_attachment() -> void:
	var first := _handler.attach_to_bone({"path": _path(), "bone": "Head"})
	var second := _handler.attach_to_bone({"path": _path(), "bone": "Head", "node_path": "/Main/%s" % PROP_NAME})
	assert_true(first.data.created)
	assert_false(second.data.created)
	assert_eq(second.data.attachment_path, first.data.attachment_path)
	var listed := _handler.get_bones({"path": _path(), "include_pose": false})
	assert_eq(listed.data.attachments.size(), 1)
	assert_eq(listed.data.attachments[0].bone, "Head")
	assert_true(editor_undo(_undo_redo))
	assert_true(editor_undo(_undo_redo))
	assert_false(_skeleton.has_node("HeadAttachment"))


func test_attach_rejects_moving_the_skeleton_itself() -> void:
	assert_is_error(_handler.attach_to_bone({"path": _path(), "bone": "Head", "node_path": _path()}),
		ErrorCodes.INVALID_PARAMS)
	assert_is_error(_handler.attach_to_bone({"path": _path(), "bone": "Head", "node_path": "/Main"}),
		ErrorCodes.INVALID_PARAMS)
	assert_is_error(_handler.attach_to_bone({"path": _path(), "bone": "Head", "node_path": "/Main/Nope"}),
		ErrorCodes.NODE_NOT_FOUND)
