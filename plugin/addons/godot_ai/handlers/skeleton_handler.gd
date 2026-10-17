@tool
extends "res://addons/godot_ai/handlers/command_handler.gd"

## Skeleton3D bones: list, pose, reset to rest, and attach nodes to bones.
##
## Bone poses are saved with the scene (Skeleton3D stores them as
## `bones/<i>/position|rotation|scale`), so posing here is a real, undoable
## scene edit. An AnimationPlayer playing in the editor overwrites poses on
## its next update.

const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")
const VariantSerializer := preload("res://addons/godot_ai/utils/variant_serializer.gd")
const FuzzySuggestions := preload("res://addons/godot_ai/utils/fuzzy_suggestions.gd")

const DEFAULT_BONE_LIMIT := 256
const MAX_BONE_LIMIT := 1024

var _undo_redo: EditorUndoRedoManager


func _init(undo_redo: EditorUndoRedoManager = null) -> void:
	_undo_redo = undo_redo


# ----- read -----

func get_bones(params: Dictionary) -> Dictionary:
	var resolved := _resolve_skeleton(params)
	if resolved.has("error"):
		return resolved
	var skeleton: Skeleton3D = resolved.skeleton
	var include_pose: bool = params.get("include_pose", true)
	var offset := maxi(int(params.get("offset", 0)), 0)
	var limit := clampi(int(params.get("limit", DEFAULT_BONE_LIMIT)), 1, MAX_BONE_LIMIT)
	var bones: Array = []
	var count := skeleton.get_bone_count()
	for index: int in range(offset, mini(offset + limit, count)):
		bones.append(describe_bone(skeleton, index, include_pose))
	return {
		"data": {
			"path": resolved.path,
			"bone_count": count,
			"bones": bones,
			"offset": offset,
			"truncated": offset + bones.size() < count,
			"attachments": _attachments(skeleton, resolved.scene_root),
		}
	}


static func describe_bone(skeleton: Skeleton3D, index: int, include_pose: bool) -> Dictionary:
	var parent := skeleton.get_bone_parent(index)
	var entry := {
		"index": index,
		"name": skeleton.get_bone_name(index),
		"parent": skeleton.get_bone_name(parent) if parent >= 0 else "",
		"parent_index": parent,
		"rest": transform_info(skeleton.get_bone_rest(index)),
	}
	if include_pose:
		entry["pose"] = {
			"position": VariantSerializer.serialize(skeleton.get_bone_pose_position(index)),
			"rotation_degrees": VariantSerializer.serialize(_degrees(skeleton.get_bone_pose_rotation(index))),
			"scale": VariantSerializer.serialize(skeleton.get_bone_pose_scale(index)),
		}
		entry["posed"] = not skeleton.get_bone_pose(index).is_equal_approx(skeleton.get_bone_rest(index))
	if not skeleton.is_bone_enabled(index):
		entry["enabled"] = false
	return entry


static func transform_info(xform: Transform3D) -> Dictionary:
	return {
		"position": VariantSerializer.serialize(xform.origin),
		"rotation_degrees": VariantSerializer.serialize(_degrees(xform.basis.get_rotation_quaternion())),
		"scale": VariantSerializer.serialize(xform.basis.get_scale()),
	}


static func _degrees(rotation: Quaternion) -> Vector3:
	var euler := rotation.get_euler()
	return Vector3(rad_to_deg(euler.x), rad_to_deg(euler.y), rad_to_deg(euler.z))


static func _attachments(skeleton: Skeleton3D, scene_root: Node) -> Array:
	var out: Array = []
	for child in skeleton.get_children():
		if child is BoneAttachment3D:
			var attachment: BoneAttachment3D = child
			out.append({
				"path": McpScenePath.from_node(attachment, scene_root),
				"bone": attachment.bone_name,
				"child_count": attachment.get_child_count(),
			})
	return out


# ----- pose -----

func set_bone_pose(params: Dictionary) -> Dictionary:
	var resolved := _resolve_skeleton(params)
	if resolved.has("error"):
		return resolved
	var skeleton: Skeleton3D = resolved.skeleton
	var bone := resolve_bone(skeleton, params.get("bone"))
	if bone.has("error"):
		return bone
	var index: int = bone.index
	var updates := {}
	if params.has("position") and params.position != null:
		var position: Variant = McpJsonValues.parse_vector3(params.position)
		if position == null:
			return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "position must be {x,y,z} or [x,y,z]")
		updates["position"] = position
	if params.has("rotation") and params.rotation != null:
		var rotation: Variant = McpJsonValues.parse_quaternion(params.rotation)
		if rotation == null:
			return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "rotation must be a quaternion {x,y,z,w} or [x,y,z,w]")
		if (rotation as Quaternion).length_squared() == 0.0:
			return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "rotation is a zero-length quaternion")
		updates["rotation"] = (rotation as Quaternion).normalized()
	if params.has("rotation_degrees") and params.rotation_degrees != null:
		if updates.has("rotation"):
			return ErrorCodes.make(ErrorCodes.INVALID_PARAMS, "Pass rotation or rotation_degrees, not both")
		var degrees: Variant = McpJsonValues.parse_vector3(params.rotation_degrees)
		if degrees == null:
			return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "rotation_degrees must be {x,y,z} or [x,y,z] Euler degrees")
		var radians := Vector3(deg_to_rad(degrees.x), deg_to_rad(degrees.y), deg_to_rad(degrees.z))
		updates["rotation"] = Quaternion.from_euler(radians)
	if params.has("scale") and params.scale != null:
		var scale: Variant = McpJsonValues.parse_vector3(params.scale)
		if scale == null:
			return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "scale must be {x,y,z} or [x,y,z]")
		updates["scale"] = scale
	if updates.is_empty():
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM,
			"Pass at least one of position, rotation (quaternion), rotation_degrees, scale")

	_undo_redo.create_action("MCP: Pose bone %s" % bone.name)
	_add_pose_actions(skeleton, index, updates)
	_undo_redo.commit_action()
	var entry := describe_bone(skeleton, index, true)
	entry["path"] = resolved.path
	entry["undoable"] = true
	return {"data": entry}


## Reset one bone (or every bone) to its rest pose.
func reset_pose(params: Dictionary) -> Dictionary:
	var resolved := _resolve_skeleton(params)
	if resolved.has("error"):
		return resolved
	var skeleton: Skeleton3D = resolved.skeleton
	var indices: Array[int] = []
	var raw_bone: Variant = params.get("bone", "")
	if raw_bone == null or str(raw_bone).is_empty():
		for index: int in skeleton.get_bone_count():
			indices.append(index)
	else:
		var bone := resolve_bone(skeleton, raw_bone)
		if bone.has("error"):
			return bone
		indices.append(int(bone.index))
	var posed: Array[int] = []
	for index: int in indices:
		if not skeleton.get_bone_pose(index).is_equal_approx(skeleton.get_bone_rest(index)):
			posed.append(index)
	var reset: Array = []
	## Bones already at rest add nothing, and an all-at-rest call commits no
	## (empty) undo entry.
	if not posed.is_empty():
		_undo_redo.create_action("MCP: Reset bone pose")
		for index: int in posed:
			var rest := skeleton.get_bone_rest(index)
			_add_pose_actions(skeleton, index, {
				"position": rest.origin,
				"rotation": rest.basis.get_rotation_quaternion(),
				"scale": rest.basis.get_scale(),
			})
			reset.append(skeleton.get_bone_name(index))
		_undo_redo.commit_action()
	return {"data": {"path": resolved.path, "reset": reset, "reset_count": reset.size(), "undoable": not reset.is_empty()}}


func _add_pose_actions(skeleton: Skeleton3D, index: int, updates: Dictionary) -> void:
	if updates.has("position"):
		_undo_redo.add_do_method(skeleton, "set_bone_pose_position", index, updates.position)
		_undo_redo.add_undo_method(skeleton, "set_bone_pose_position", index, skeleton.get_bone_pose_position(index))
	if updates.has("rotation"):
		_undo_redo.add_do_method(skeleton, "set_bone_pose_rotation", index, updates.rotation)
		_undo_redo.add_undo_method(skeleton, "set_bone_pose_rotation", index, skeleton.get_bone_pose_rotation(index))
	if updates.has("scale"):
		_undo_redo.add_do_method(skeleton, "set_bone_pose_scale", index, updates.scale)
		_undo_redo.add_undo_method(skeleton, "set_bone_pose_scale", index, skeleton.get_bone_pose_scale(index))


# ----- attach -----

## Create a BoneAttachment3D for `bone` under the skeleton (or reuse the one
## already there) and optionally move `node_path` under it, as one undo step.
## The moved node keeps its local transform, so it sits at the bone plus its
## own offset; keep_global=true keeps its world transform instead.
func attach_to_bone(params: Dictionary) -> Dictionary:
	var resolved := _resolve_skeleton(params)
	if resolved.has("error"):
		return resolved
	var skeleton: Skeleton3D = resolved.skeleton
	var scene_root: Node = resolved.scene_root
	var bone := resolve_bone(skeleton, params.get("bone"))
	if bone.has("error"):
		return bone

	var node: Node = null
	var node_path := str(params.get("node_path", ""))
	if not node_path.is_empty():
		node = McpScenePath.resolve(node_path, scene_root)
		if node == null:
			return ErrorCodes.make(ErrorCodes.NODE_NOT_FOUND, McpScenePath.format_node_error(node_path, scene_root))
		if node == scene_root or node == skeleton or node.is_ancestor_of(skeleton):
			return ErrorCodes.make(ErrorCodes.INVALID_PARAMS,
				"%s cannot move under its own skeleton's bone (it is the scene root, the skeleton, or one of its ancestors)" % node_path)

	var attachment: BoneAttachment3D = null
	for child in skeleton.get_children():
		if child is BoneAttachment3D and (child as BoneAttachment3D).bone_name == bone.name:
			attachment = child
			break
	var created := attachment == null
	if created:
		attachment = BoneAttachment3D.new()
		var requested := str(params.get("name", ""))
		attachment.name = requested if not requested.is_empty() else "%sAttachment" % _safe_node_name(bone.name)
		attachment.bone_name = bone.name

	_undo_redo.create_action("MCP: Attach to bone %s" % bone.name)
	if created:
		_undo_redo.add_do_method(skeleton, "add_child", attachment, true)
		_undo_redo.add_do_method(attachment, "set_owner", scene_root)
		_undo_redo.add_do_reference(attachment)
		_undo_redo.add_undo_method(skeleton, "remove_child", attachment)
	if node != null and node.get_parent() != attachment:
		_add_move_actions(node, attachment, scene_root, bool(params.get("keep_global", false)))
	_undo_redo.commit_action()

	var data := {
		"skeleton": resolved.path,
		"bone": bone.name,
		"attachment_path": McpScenePath.from_node(attachment, scene_root),
		"created": created,
		"undoable": true,
	}
	if node != null:
		data["node_path"] = McpScenePath.from_node(node, scene_root)
	return {"data": data}


## Same owner bookkeeping as NodeHandler.reparent_node (#904, #1118): owners
## outside the moved subtree are cleared by remove_child and must be restored
## on both do and undo; instance-internal owners are left alone.
func _add_move_actions(node: Node, new_parent: Node, scene_root: Node, keep_global: bool) -> void:
	var old_parent := node.get_parent()
	var old_index := node.get_index()
	var descendants: Array[Node] = []
	_collect_descendants(node, descendants)
	var global_xform: Variant = null
	if keep_global and node is Node3D:
		global_xform = (node as Node3D).global_transform
	_undo_redo.add_do_method(old_parent, "remove_child", node)
	_undo_redo.add_do_method(new_parent, "add_child", node, true)
	_undo_redo.add_do_method(node, "set_owner", scene_root)
	if global_xform != null:
		_undo_redo.add_do_method(node, "set_global_transform", global_xform)
	for child in descendants:
		var prior_owner: Node = child.owner
		if prior_owner == null or prior_owner == node or node.is_ancestor_of(prior_owner):
			continue
		_undo_redo.add_do_method(child, "set_owner", scene_root)
	## No add_do_reference / add_undo_reference for `node`: UndoRedo frees a
	## referenced object when that side's history is discarded, and a moved
	## node lives in the scene in both states (only created or deleted nodes
	## take a reference).
	_undo_redo.add_undo_method(new_parent, "remove_child", node)
	_undo_redo.add_undo_method(old_parent, "add_child", node, true)
	_undo_redo.add_undo_method(old_parent, "move_child", node, old_index)
	_undo_redo.add_undo_method(node, "set_owner", scene_root)
	if node is Node3D:
		_undo_redo.add_undo_method(node, "set_transform", (node as Node3D).transform)
	for child in descendants:
		_undo_redo.add_undo_method(child, "set_owner", child.owner)


static func _collect_descendants(node: Node, out: Array[Node]) -> void:
	for child in node.get_children():
		out.append(child)
		_collect_descendants(child, out)


static func _safe_node_name(bone_name: String) -> String:
	return bone_name.validate_node_name().replace(".", "_")


# ----- lookup -----

func _resolve_skeleton(params: Dictionary) -> Dictionary:
	var resolved := McpNodeValidator.resolve_or_error(params.get("path", ""), "path", params.get("scene_file", ""))
	if resolved.has("error"):
		return resolved
	if not resolved.node is Skeleton3D:
		return ErrorCodes.make(ErrorCodes.WRONG_TYPE,
			"%s is a %s, not a Skeleton3D" % [resolved.path, (resolved.node as Node).get_class()])
	resolved["skeleton"] = resolved.node
	return resolved


## Bone by name or index. Returns {index, name} or an error with suggestions.
static func resolve_bone(skeleton: Skeleton3D, raw: Variant) -> Dictionary:
	if raw == null or (raw is String and (raw as String).is_empty()):
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM, "Missing required param: bone (name or index)")
	var index := -1
	if raw is int or raw is float:
		index = int(raw)
		if index < 0 or index >= skeleton.get_bone_count():
			return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE,
				"Bone index %d out of range (skeleton has %d bones)" % [index, skeleton.get_bone_count()])
	else:
		index = skeleton.find_bone(str(raw))
		if index < 0:
			var names: Array = []
			for i: int in skeleton.get_bone_count():
				names.append(skeleton.get_bone_name(i))
			var err := ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "No bone named '%s'" % raw)
			err.error["data"] = {"suggestions": FuzzySuggestions.rank(str(raw), names)}
			return err
	return {"index": index, "name": skeleton.get_bone_name(index)}
