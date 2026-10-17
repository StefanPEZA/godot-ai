@tool
extends McpTestSuite

const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")
const ApiHandler := preload("res://addons/godot_ai/handlers/api_handler.gd")
const ApiSearch := preload("res://addons/godot_ai/utils/api_search.gd")
const Renames := preload("res://addons/godot_ai/utils/godot3_renames.gd")

var _handler: ApiHandler


func suite_name() -> String:
	return "api_search"


func suite_setup(_ctx: Dictionary) -> void:
	_handler = ApiHandler.new()


func _search(params: Dictionary) -> Dictionary:
	var result := _handler.search_api(params)
	assert_has_key(result, "data")
	return result.get("data", {})


func _has_result(results: Array, cls: String, name: String) -> bool:
	for entry: Dictionary in results:
		if entry.get("class", "") == cls and entry.name == name:
			return true
	return false


# ----- ranking -----

func test_exact_class_name_ranks_first() -> void:
	var data := _search({"query": "CharacterBody3D"})
	assert_eq(data.results[0].kind, "class")
	assert_eq(data.results[0].name, "CharacterBody3D")
	assert_eq(data.results[0].inherits, "PhysicsBody3D")


func test_words_find_snake_case_members() -> void:
	var data := _search({"query": "global position", "kinds": ["property"], "limit": 10})
	assert_true(_has_result(data.results, "Node3D", "global_position"))
	assert_true(_has_result(data.results, "Node2D", "global_position"))


func test_class_prefix_scopes_to_ancestors() -> void:
	var data := _search({"query": "Sprite2D.modulate"})
	assert_eq(data.scope_class, "Sprite2D")
	assert_eq(data.results[0].class, "CanvasItem")
	assert_eq(data.results[0].name, "modulate")
	assert_eq(data.results[0].type, "Color")
	for entry: Dictionary in data.results:
		assert_true(entry.class in ["Sprite2D", "Node2D", "CanvasItem", "Node", "Object"],
			"scoped results come from Sprite2D's ancestry only")


func test_kinds_filter() -> void:
	var data := _search({"query": "process", "kinds": "signal"})
	assert_gt(data.results.size(), 0)
	for entry: Dictionary in data.results:
		assert_eq(entry.kind, "signal")


func test_typo_falls_back_to_fuzzy_match() -> void:
	var data := _search({"query": "intantiate", "kinds": ["method"]})
	assert_true(_has_result(data.results, "PackedScene", "instantiate"))


func test_method_results_carry_signatures() -> void:
	var data := _search({"query": "tween_property", "kinds": ["method"], "limit": 3})
	assert_eq(data.results[0].class, "Tween")
	assert_true(str(data.results[0].signature).begins_with("tween_property(object: Object, property: NodePath"))
	assert_true(str(data.results[0].signature).ends_with("-> PropertyTweener"))


func test_constant_results_carry_value_and_enum() -> void:
	var data := _search({"query": "Node.PROCESS_MODE_ALWAYS", "kinds": ["constant"], "limit": 1})
	assert_eq(data.results[0].value, Node.PROCESS_MODE_ALWAYS)
	assert_eq(data.results[0].enum, "ProcessMode")


func test_editor_api_is_flagged() -> void:
	var data := _search({"query": "EditorInterface", "kinds": ["class"], "limit": 1})
	assert_eq(data.results[0].name, "EditorInterface")
	assert_true(data.results[0].get("editor_only", false))


func test_limit_truncates() -> void:
	var data := _search({"query": "get", "kinds": ["method"], "limit": 5})
	assert_eq(data.results.size(), 5)
	assert_true(data.truncated)


func test_project_script_classes_are_searched() -> void:
	var classes := ProjectSettings.get_global_class_list()
	if classes.is_empty():
		skip("no project script classes")
		return
	var name := str(classes[0]["class"])
	var data := _search({"query": name, "limit": 50})
	var found := false
	for entry: Dictionary in data.results:
		if entry.kind == "script_class" and entry.name == name:
			found = true
	assert_true(found, "%s should be found as a script_class" % name)


func test_everyday_words_map_to_godot_terms() -> void:
	## Godot says "audio", not "sound".
	var data := _search({"query": "play sound", "kinds": ["method"], "limit": 10})
	assert_true(_has_result(data.results, "AudioStreamPlayer", "play"))


func test_literal_matches_outrank_synonym_matches() -> void:
	var data := _search({"query": "sound", "limit": 50})
	var literal_score := -1.0
	var synonym_score := -1.0
	for entry: Dictionary in data.results:
		if entry.name.to_lower().contains("sound") and literal_score < 0.0:
			literal_score = entry.score
		if entry.name.to_lower().contains("audio") and not entry.name.to_lower().contains("sound") and synonym_score < 0.0:
			synonym_score = entry.score
	assert_gt(literal_score, 0.0)
	assert_gt(literal_score, synonym_score)


# ----- renames -----

func test_spaced_query_matches_rename() -> void:
	var data := _search({"query": "move and slide"})
	var olds := []
	for hint: Dictionary in data.renames:
		olds.append(hint.godot3)
	assert_contains(olds, "move_and_slide")

func test_godot3_class_name_returns_rename() -> void:
	var data := _search({"query": "KinematicBody"})
	assert_eq(data.renames.size(), 1)
	assert_eq(data.renames[0].godot4, "CharacterBody3D")
	assert_true(data.renames[0].verified)


func test_godot3_member_with_class_prefix_returns_rename() -> void:
	var data := _search({"query": "PackedScene.instance()"})
	var godot4 := []
	for hint: Dictionary in data.renames:
		godot4.append(hint.godot4)
	assert_contains(godot4, "instantiate()")


func test_moved_member_matches_bare_name() -> void:
	var data := _search({"query": "OS.get_ticks_msec"})
	assert_eq(data.renames[0].godot4, "Time.get_ticks_msec()")


func _godot3_names(renames: Array) -> Array:
	var out := []
	for hint: Dictionary in renames:
		out.append(hint.godot3)
	return out


func test_mixed_godot3_query_gets_per_word_renames_and_results() -> void:
	var data := _search({"query": "KinematicBody2D move_and_slide", "limit": 5})
	var olds := _godot3_names(data.renames)
	assert_contains(olds, "KinematicBody2D")
	assert_contains(olds, "move_and_slide")
	assert_eq(data.rewritten_query, "CharacterBody2D move_and_slide")
	assert_eq(data.results[0].class, "CharacterBody2D")
	assert_eq(data.results[0].name, "move_and_slide")


func test_dotted_godot3_query_scopes_to_the_renamed_class() -> void:
	var data := _search({"query": "KinematicBody2D.move_and_slide()", "limit": 3})
	assert_eq(data.scope_class, "CharacterBody2D")
	assert_eq(data.results[0].name, "move_and_slide")
	assert_eq(data.results[0].class, "CharacterBody2D")


func test_moved_member_is_rewritten_to_its_new_class() -> void:
	assert_eq(ApiSearch.rewrite_godot3("OS.get_ticks_msec"), "Time.get_ticks_msec")
	var data := _search({"query": "OS.get_ticks_msec", "limit": 1})
	assert_eq(data.results[0].class, "Time")
	assert_eq(data.results[0].name, "get_ticks_msec")


func test_valid_godot4_names_are_not_hijacked() -> void:
	## Window.mode is Window's real property, not RigidBody's old `mode`.
	var data := _search({"query": "Window.mode", "limit": 3})
	assert_false("mode" in _godot3_names(data.renames))
	assert_false(data.has("rewritten_query"))
	assert_eq(data.results[0].class, "Window")
	assert_eq(ApiSearch.rewrite_godot3("Window.mode"), "Window.mode")


func test_prose_words_do_not_trigger_renames() -> void:
	var data := _search({"query": "camera follow player"})
	assert_eq(data.renames, [])
	assert_false(data.has("rewritten_query"))


func test_literal_results_still_outrank_rewrites() -> void:
	## A query that is already valid Godot 4 keeps its literal ranking.
	var data := _search({"query": "CharacterBody2D move_and_slide", "limit": 1})
	assert_false(data.has("rewritten_query"))
	assert_eq(data.results[0].name, "move_and_slide")


func test_every_rename_target_exists_in_this_engine() -> void:
	var missing := []
	for entry: Dictionary in Renames.RENAMES:
		if not ApiSearch.rename_target_exists(entry):
			missing.append(entry.old)
	assert_eq(missing, [], "rename targets missing from ClassDB")


func test_every_rename_example_compiles() -> void:
	var broken := []
	for entry: Dictionary in Renames.RENAMES:
		var source := ""
		if entry.has("example"):
			source = "extends Node\n\nfunc _mcp_check() -> void:\n\t%s\n" % str(entry.example).replace("\n", "\n\t")
		elif entry.has("example_class"):
			source = "extends Node\n\n%s\n" % entry.example_class
		else:
			continue
		var script := GDScript.new()
		script.source_code = source
		if script.reload() != OK:
			broken.append(entry.old)
	assert_eq(broken, [], "rename examples that do not compile")


func test_every_rename_has_required_fields() -> void:
	for entry: Dictionary in Renames.RENAMES:
		assert_true(entry.has("old") and entry.has("new") and entry.has("kind"), str(entry))
		if entry.kind in ["global", "syntax"]:
			assert_false(entry.has("class"), "%s: GDScript-level entries are verified by example" % entry.old)
		else:
			assert_true(entry.has("class"), "%s: ClassDB entries need a class" % entry.old)


# ----- validation -----

func test_requires_query() -> void:
	assert_is_error(_handler.search_api({"query": "  "}), ErrorCodes.MISSING_REQUIRED_PARAM)


func test_rejects_unknown_kind() -> void:
	var result := _handler.search_api({"query": "x", "kinds": ["methods"]})
	assert_is_error(result, ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_contains(result.error.data.suggestions, "method")


func test_rejects_out_of_range_limit() -> void:
	assert_is_error(_handler.search_api({"query": "x", "limit": 0}), ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_is_error(_handler.search_api({"query": "x", "limit": 101}), ErrorCodes.VALUE_OUT_OF_RANGE)


func test_rejects_unknown_scope_class() -> void:
	assert_is_error(_handler.search_api({"query": "x", "class_name": "KinematicBody"}), ErrorCodes.VALUE_OUT_OF_RANGE)


func test_index_covers_members() -> void:
	assert_gt(ApiSearch.index_size(), 10000, "the index should hold every class and member")
