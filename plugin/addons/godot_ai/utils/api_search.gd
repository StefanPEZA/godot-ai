@tool
extends RefCounted

## Ranked search over the connected engine's API: ClassDB classes and their
## methods, properties, signals, constants and enums, plus project script
## classes and Godot 3 -> 4 renames.
##
## Answers "which class/method does X" against the running engine, so results
## always match the installed version. The member index is built once per
## editor session (and again if the class count changes, e.g. a GDExtension
## loads) and cached statically; each search is a linear scan over it.

const Renames := preload("res://addons/godot_ai/utils/godot3_renames.gd")

const KINDS: Array[String] = ["class", "method", "property", "signal", "constant", "enum"]
const DEFAULT_LIMIT := 20
const MAX_LIMIT := 100
## Fuzzy (typo-tolerant) matching only runs when substring matching found
## fewer than `limit` results, and only on names of similar length.
const FUZZY_MIN_QUERY := 4
const FUZZY_THRESHOLD := 0.6
const FUZZY_MAX_LENGTH_DIFF := 3

## Everyday words for concepts Godot names differently. A query containing one
## is also searched with the Godot term substituted, ranked below
## literal matches ("play sound" finds AudioStreamPlayer.play).
const SYNONYMS := {
	"sound": "audio", "sounds": "audio", "music": "audio", "sfx": "audio",
	"image": "texture", "picture": "texture",
	"delay": "timer", "wait": "timer", "countdown": "timer",
	"random": "rand", "keyboard": "key",
	"controller": "joy", "gamepad": "joy", "joystick": "joy",
	"web": "http", "download": "http",
	"write": "store", "rotate": "rotation", "spin": "rotation", "teleport": "position",
}
## Synonym matches score at this fraction of a literal match, so they fill in
## below literal results rather than displacing them.
const SYNONYM_WEIGHT := 0.5

const _KIND_CLASS := 0
const _KIND_METHOD := 1
const _KIND_PROPERTY := 2
const _KIND_SIGNAL := 3
const _KIND_CONSTANT := 4
const _KIND_ENUM := 5

## Parallel arrays: one entry per definition (members are indexed on the
## class that declares them, not on every subclass).
static var _kinds := PackedByteArray()
static var _classes := PackedStringArray()
static var _names := PackedStringArray()
## Lowercase name with underscores removed, for matching "global position",
## "globalPosition" and "global_position" alike.
static var _compact := PackedStringArray()
static var _editor_api := {}
## Lowercase member names (every kind but class), for "is this still a valid
## Godot 4 name" checks on rename candidates.
static var _member_names := {}
static var _indexed_class_count := -1


## Returns {"results": [...], "total_matches": int, "truncated": bool,
## "renames": [...], "scope_class": String}.
static func search(query: String, kinds: Array, scope_class: String, limit: int, include_scripts: bool) -> Dictionary:
	_ensure_index()
	var parsed := parse_query(query)
	var tokens: PackedStringArray = parsed.tokens
	var q_compact: String = parsed.compact
	## Scored query forms: [tokens, compact, weight]. The literal query, its
	## synonym form, and its Godot 4 rewrite (+ that rewrite's synonym form).
	var variants: Array = [[tokens, q_compact, 1.0]]
	var synonyms := synonym_tokens(tokens)
	if not synonyms.is_empty():
		variants.append([synonyms, "".join(synonyms), SYNONYM_WEIGHT])
	var rewritten := rewrite_godot3(query)
	var rewritten_parsed := {}
	if rewritten != query:
		rewritten_parsed = parse_query(rewritten)
		variants.append([rewritten_parsed.tokens, rewritten_parsed.compact, RENAME_WEIGHT])
		var rewritten_synonyms := synonym_tokens(rewritten_parsed.tokens)
		if not rewritten_synonyms.is_empty():
			variants.append([rewritten_synonyms, "".join(rewritten_synonyms), RENAME_WEIGHT * SYNONYM_WEIGHT])
	var scope := scope_class
	if scope.is_empty():
		## A rename that rewrote the class part wins over the literal prefix:
		## "KinematicBody2D.move_and_slide" scopes to CharacterBody2D, and
		## "OS.get_ticks_msec" to Time even though OS still exists.
		if not rewritten_parsed.is_empty() and not rewritten_parsed.class_hint.is_empty():
			scope = rewritten_parsed.class_hint
		elif not parsed.class_hint.is_empty():
			scope = parsed.class_hint
	var allowed_classes := {}
	if not scope.is_empty():
		var current := scope
		while not current.is_empty():
			allowed_classes[current] = true
			current = String(ClassDB.get_parent_class(current))
	var kind_mask := {}
	for kind_name in kinds:
		kind_mask[KINDS.find(str(kind_name))] = true

	var scored: Array = []
	if not q_compact.is_empty():
		for i: int in _names.size():
			if not kind_mask.is_empty() and not kind_mask.has(int(_kinds[i])):
				continue
			if not allowed_classes.is_empty() and not allowed_classes.has(_classes[i]):
				continue
			var score := 0.0
			for variant: Array in variants:
				if str(variant[1]).is_empty():
					continue
				score = maxf(score, _score(i, variant[1], variant[0]) * float(variant[2]))
			if score > 0.0:
				scored.append([score, i])
		if scored.size() < limit and q_compact.length() >= FUZZY_MIN_QUERY:
			var seen := {}
			for pair: Array in scored:
				seen[pair[1]] = true
			for i: int in _names.size():
				if seen.has(i):
					continue
				if not kind_mask.is_empty() and not kind_mask.has(int(_kinds[i])):
					continue
				if not allowed_classes.is_empty() and not allowed_classes.has(_classes[i]):
					continue
				var name_c := _compact[i]
				if absi(name_c.length() - q_compact.length()) > FUZZY_MAX_LENGTH_DIFF:
					continue
				var similarity := q_compact.similarity(name_c)
				if similarity >= FUZZY_THRESHOLD:
					scored.append([similarity * 40.0 + _bias(i), i])
	scored.sort_custom(func(a: Array, b: Array) -> bool:
		if a[0] == b[0]:
			return _names[a[1]].length() < _names[b[1]].length()
		return a[0] > b[0])

	var results: Array = []
	if include_scripts and (kind_mask.is_empty() or kind_mask.has(_KIND_CLASS)) and allowed_classes.is_empty():
		results.append_array(_script_class_matches(q_compact, tokens))
	for pair: Array in scored:
		if results.size() >= limit:
			break
		results.append(describe(int(pair[1]), snapped(float(pair[0]), 0.1)))
	var total: int = scored.size() + results.filter(func(r: Dictionary) -> bool: return r.kind == "script_class").size()
	var out := {
		"results": results.slice(0, limit),
		"total_matches": total,
		"truncated": total > limit,
		"renames": rename_matches(query),
	}
	if not scope.is_empty():
		out["scope_class"] = scope
	if rewritten != query:
		out["rewritten_query"] = rewritten
	return out


## Splits "Class.member", strips call parens, and tokenizes on spaces,
## underscores and dots. `class_hint` is set when the part before a dot is a
## ClassDB class ("Sprite2D.position" searches Sprite2D and its ancestors).
static func parse_query(query: String) -> Dictionary:
	var text := query.strip_edges().replace("()", "").replace("(", " ").replace(")", " ")
	var class_hint := ""
	var dot := text.find(".")
	if dot > 0:
		var head := text.substr(0, dot)
		if ClassDB.class_exists(head):
			class_hint = head
			text = text.substr(dot + 1)
	var tokens := PackedStringArray()
	for raw: String in text.to_lower().replace(".", " ").replace("_", " ").replace("-", " ").split(" ", false):
		tokens.append(raw)
	return {"tokens": tokens, "compact": "".join(tokens), "class_hint": class_hint}


## `tokens` with every SYNONYMS word replaced, or empty when none applies.
static func synonym_tokens(tokens: PackedStringArray) -> PackedStringArray:
	var out := PackedStringArray()
	var changed := false
	for token: String in tokens:
		if SYNONYMS.has(token):
			out.append(SYNONYMS[token])
			changed = true
		else:
			out.append(token)
	return out if changed else PackedStringArray()


static func _score(i: int, q_compact: String, tokens: PackedStringArray) -> float:
	var name_c := _compact[i]
	var diff := mini(absi(name_c.length() - q_compact.length()), 30)
	var score := 0.0
	if name_c == q_compact:
		score = 100.0
	elif name_c.begins_with(q_compact):
		score = 80.0 - diff
	elif name_c.contains(q_compact):
		score = 60.0 - diff
	elif tokens.size() > 1:
		## Every word appears in the class or member name ("tween property",
		## "camera shake" is not required to be contiguous).
		var haystack := (_classes[i] + " " + _names[i]).to_lower()
		var in_name := 0
		var name_l := _names[i].to_lower()
		for token: String in tokens:
			if not haystack.contains(token):
				return 0.0
			if name_l.contains(token):
				in_name += 1
		score = 40.0 + in_name * 4.0 - minf(name_c.length(), 20.0) / 4.0
	if score <= 0.0:
		return 0.0
	return score + _bias(i)


## Classes outrank same-named members; editor-only API sinks below runtime API.
static func _bias(i: int) -> float:
	var bias := 0.0
	if _kinds[i] == _KIND_CLASS:
		bias += 5.0
	if _editor_api.has(_classes[i]):
		bias -= 10.0
	return bias


static func _script_class_matches(q_compact: String, tokens: PackedStringArray) -> Array:
	var out: Array = []
	if q_compact.is_empty():
		return out
	for raw_info in ProjectSettings.get_global_class_list():
		var info: Dictionary = raw_info
		var name_c := str(info.get("class", "")).to_lower().replace("_", "")
		if name_c.contains(q_compact) or (tokens.size() > 1 and tokens.size() == _count_contained(name_c, tokens)):
			out.append({
				"kind": "script_class",
				"name": str(info.get("class", "")),
				"base": str(info.get("base", "")),
				"path": str(info.get("path", "")),
				"hint": "Project script class; script_manage(op=\"find_symbols\") lists its members.",
			})
	return out


static func _count_contained(haystack: String, tokens: PackedStringArray) -> int:
	var count := 0
	for token: String in tokens:
		if haystack.contains(token):
			count += 1
	return count


## Kinds whose Godot 4 target is a ClassDB name the search can look up.
const _REWRITABLE_KINDS: Array[String] = ["class", "method", "property", "signal", "constant"]
const RENAME_WEIGHT := 0.9


## Rename hints for the query as a whole ("yield", "move and slide",
## "PackedScene.instance()") and for each identifier-like word in it
## ("KinematicBody2D move_and_slide" -> both renames).
static func rename_matches(query: String) -> Array:
	## "move and slide" and "move_and_slide" name the same Godot 3 member.
	_ensure_index()
	## [term, original-case term, head class] — the whole query is trusted as
	## asked; per-word terms are checked against the Godot 4 API first.
	var terms: Array = [[query.strip_edges().replace("()", "").to_lower().replace(" ", "_"), "", ""]]
	for word: String in _query_words(query):
		if not _is_identifier_like(word):
			continue
		terms.append([word.to_lower(), word, ""])
		if word.contains("."):
			var parts := word.split(".", false)
			for p: int in parts.size():
				terms.append([parts[p].to_lower(), parts[p], parts[0] if p > 0 else ""])
	var matched := {}
	var out: Array = []
	for index: int in Renames.RENAMES.size():
		var entry: Dictionary = Renames.RENAMES[index]
		var old: String = str(entry.old).to_lower()
		var old_member := old.get_slice(".", old.get_slice_count(".") - 1)
		var hit := false
		for term_info: Array in terms:
			var term: String = term_info[0]
			## Whole terms only: a dotted word's member part is its own guarded
			## term, so "Window.mode" is checked against Window first.
			if term != old and term != old_member:
				continue
			if not str(term_info[1]).is_empty() and _still_valid_elsewhere(entry, term_info[1], term_info[2]):
				continue
			hit = true
			break
		if not hit or matched.has(index):
			continue
		matched[index] = true
		var hint := {"godot3": entry.old, "godot4": entry.new, "kind": entry.kind}
		if entry.has("class"):
			hint["class"] = entry["class"]
		if entry.has("member"):
			hint["member"] = entry.member
		if entry.has("note"):
			hint["note"] = entry.note
		if entry.has("example"):
			hint["example"] = entry.example
		elif entry.has("example_class"):
			hint["example"] = entry.example_class
		hint["verified"] = rename_target_exists(entry)
		out.append(hint)
	return out


## The query with identifier-like Godot 3 names replaced by their Godot 4
## ClassDB names: "KinematicBody2D.move_and_slide" ->
## "CharacterBody2D.move_and_slide", "OS.get_ticks_msec" ->
## "Time.get_ticks_msec". Returns the query unchanged when nothing applies.
static func rewrite_godot3(query: String) -> String:
	_ensure_index()
	var words := _query_words(query)
	var changed := false
	for w: int in words.size():
		var word := words[w]
		if not _is_identifier_like(word):
			continue
		var whole := _rewrite_term(word, true)
		if whole != word:
			words[w] = whole
			changed = true
			continue
		var parts := word.split(".")
		var parts_changed := false
		for p: int in parts.size():
			## Members are checked against the (already rewritten) head class.
			var replaced := _rewrite_term(parts[p], false, parts[0] if p > 0 else "")
			if replaced != parts[p]:
				parts[p] = replaced
				parts_changed = true
		if parts_changed:
			words[w] = ".".join(parts)
			changed = true
	return " ".join(words) if changed else query


## One name -> its Godot 4 ClassDB name. `allow_dotted` matches moved members
## written in full ("OS.get_ticks_msec"); single parts match undotted entries.
static func _rewrite_term(term: String, allow_dotted: bool, head_class: String = "") -> String:
	var lower := term.to_lower()
	for entry: Dictionary in Renames.RENAMES:
		if not str(entry.kind) in _REWRITABLE_KINDS or not rename_target_exists(entry):
			continue
		var old: String = str(entry.old).to_lower()
		if old.contains(".") != allow_dotted or lower != old:
			continue
		if _still_valid_elsewhere(entry, term, head_class):
			continue
		if entry.kind == "class":
			return str(entry["class"])
		if old.contains("."):
			return "%s.%s" % [entry["class"], entry.member]
		return str(entry.member)
	return term


## True when `term` is a working Godot 4 name with its own meaning, so a Godot 3
## rename must not hijack it: "Window.mode" is Window's real property, not
## RigidBody's old `mode`. Renames that keep the name (move_and_slide, whose
## arguments changed) still apply — that change is the point of the hint.
static func _still_valid_elsewhere(entry: Dictionary, term: String, head_class: String) -> bool:
	var target: String = str(entry.get("member", entry.get("class", "")))
	if target.to_lower() == term.to_lower():
		return false
	if entry.kind == "class" or head_class.is_empty() and term != term.to_lower() and not term.contains("_"):
		return ClassDB.class_exists(term)
	if not head_class.is_empty() and ClassDB.class_exists(head_class):
		return _class_has_member(head_class, term)
	return _member_names.has(term.to_lower())


static func _class_has_member(cls: String, member: String) -> bool:
	if ClassDB.class_has_method(cls, member) or ClassDB.class_has_signal(cls, member) \
			or ClassDB.class_has_integer_constant(cls, member):
		return true
	for prop: Dictionary in ClassDB.class_get_property_list(cls):
		if prop.name == member:
			return true
	return false


static func _query_words(query: String) -> PackedStringArray:
	return query.strip_edges().replace("()", "").split(" ", false)


## CamelCase, snake_case, Class.member or call syntax: the query names code.
## Plain lowercase words ("camera follow player") are prose and are left
## alone, so English queries don't collect rename noise.
static func _is_identifier_like(word: String) -> bool:
	return word.contains("_") or word.contains(".") or word.contains("(") or word != word.to_lower()


## Whether a rename's ClassDB target exists in this engine. GDScript-level
## entries (global functions, syntax) are not in ClassDB and report true;
## the test suite compiles their examples instead.
static func rename_target_exists(entry: Dictionary) -> bool:
	var target_class: String = entry.get("class", "")
	if target_class.is_empty():
		return true
	if not ClassDB.class_exists(target_class):
		return false
	var member: String = entry.get("member", "")
	if member.is_empty():
		return true
	match str(entry.kind):
		"method":
			return ClassDB.class_has_method(target_class, member)
		"signal":
			return ClassDB.class_has_signal(target_class, member)
		"constant":
			return ClassDB.class_has_integer_constant(target_class, member)
		_:
			for prop: Dictionary in ClassDB.class_get_property_list(target_class):
				if prop.name == member:
					return true
			return false


# ----- result details -----

static func describe(i: int, score: float) -> Dictionary:
	var cls := _classes[i]
	var name := _names[i]
	var entry := {"kind": KINDS[_kinds[i]], "class": cls, "name": name, "score": score}
	if _editor_api.has(cls):
		entry["editor_only"] = true
	match int(_kinds[i]):
		_KIND_CLASS:
			entry.erase("class")
			entry["inherits"] = String(ClassDB.get_parent_class(name))
			if Engine.has_singleton(name):
				entry["singleton"] = true
			entry["can_instantiate"] = ClassDB.can_instantiate(name)
		_KIND_METHOD:
			for method: Dictionary in ClassDB.class_get_method_list(cls, true):
				if method.name == name:
					entry["signature"] = method_signature(method)
					if method.flags & METHOD_FLAG_VIRTUAL:
						entry["virtual"] = true
					if method.flags & METHOD_FLAG_STATIC:
						entry["static"] = true
					break
		_KIND_PROPERTY:
			for prop: Dictionary in ClassDB.class_get_property_list(cls, true):
				if prop.name == name:
					entry["type"] = type_name(prop)
					if int(prop.hint) in [PROPERTY_HINT_ENUM, PROPERTY_HINT_FLAGS] and not str(prop.hint_string).is_empty():
						entry["options"] = str(prop.hint_string).left(300)
					break
		_KIND_SIGNAL:
			var signal_info := ClassDB.class_get_signal(cls, name)
			if not signal_info.is_empty():
				entry["signature"] = method_signature(signal_info, false)
		_KIND_CONSTANT:
			entry["value"] = ClassDB.class_get_integer_constant(cls, name)
			var enum_name := String(ClassDB.class_get_integer_constant_enum(cls, name, true))
			if not enum_name.is_empty():
				entry["enum"] = enum_name
		_KIND_ENUM:
			var values := ClassDB.class_get_enum_constants(cls, name, true)
			entry["values"] = Array(values.slice(0, 12))
			if values.size() > 12:
				entry["values_truncated"] = true
	return entry


static func method_signature(method: Dictionary, with_return: bool = true) -> String:
	var args := PackedStringArray()
	var arguments: Array = method.get("args", [])
	var defaults: Array = method.get("default_args", [])
	var first_default := arguments.size() - defaults.size()
	for index: int in arguments.size():
		var arg: Dictionary = arguments[index]
		var text := "%s: %s" % [arg.name, type_name(arg)]
		if index >= first_default:
			text += " = %s" % var_to_str(defaults[index - first_default])
		args.append(text)
	if method.get("flags", 0) & METHOD_FLAG_VARARG:
		args.append("...")
	var signature := "%s(%s)" % [method.name, ", ".join(args)]
	if with_return and method.has("return"):
		signature += " -> %s" % type_name(method["return"], true)
	return signature


static func type_name(info: Dictionary, is_return: bool = false) -> String:
	var type: int = info.get("type", TYPE_NIL)
	if type == TYPE_OBJECT:
		var cls := str(info.get("class_name", ""))
		return cls if not cls.is_empty() else "Object"
	if type == TYPE_NIL:
		if int(info.get("usage", 0)) & PROPERTY_USAGE_NIL_IS_VARIANT:
			return "Variant"
		return "void" if is_return else "Variant"
	var enum_name := str(info.get("class_name", ""))
	if type == TYPE_INT and not enum_name.is_empty():
		return enum_name
	if type == TYPE_ARRAY and int(info.get("hint", 0)) == PROPERTY_HINT_ARRAY_TYPE:
		return "Array[%s]" % info.get("hint_string", "")
	return type_string(type)


# ----- index -----

static func _ensure_index() -> void:
	var class_list := ClassDB.get_class_list()
	if class_list.size() == _indexed_class_count:
		return
	_kinds = PackedByteArray()
	_classes = PackedStringArray()
	_names = PackedStringArray()
	_compact = PackedStringArray()
	_editor_api = {}
	_member_names = {}
	for cls: String in class_list:
		if not ClassDB.is_class_exposed(cls):
			continue
		if ClassDB.class_get_api_type(cls) in [ClassDB.API_EDITOR, ClassDB.API_EDITOR_EXTENSION]:
			_editor_api[cls] = true
		_add(_KIND_CLASS, cls, cls)
		for method: Dictionary in ClassDB.class_get_method_list(cls, true):
			_add(_KIND_METHOD, cls, method.name)
		for prop: Dictionary in ClassDB.class_get_property_list(cls, true):
			if int(prop.usage) & (PROPERTY_USAGE_GROUP | PROPERTY_USAGE_SUBGROUP | PROPERTY_USAGE_CATEGORY):
				continue
			_add(_KIND_PROPERTY, cls, prop.name)
		for signal_info: Dictionary in ClassDB.class_get_signal_list(cls, true):
			_add(_KIND_SIGNAL, cls, signal_info.name)
		for enum_name: String in ClassDB.class_get_enum_list(cls, true):
			_add(_KIND_ENUM, cls, enum_name)
		for constant: String in ClassDB.class_get_integer_constant_list(cls, true):
			_add(_KIND_CONSTANT, cls, constant)
	_indexed_class_count = class_list.size()


static func _add(kind: int, cls: String, name: String) -> void:
	_kinds.append(kind)
	_classes.append(cls)
	_names.append(name)
	_compact.append(name.to_lower().replace("_", ""))
	if kind != _KIND_CLASS:
		_member_names[name.to_lower()] = true


static func index_size() -> int:
	_ensure_index()
	return _names.size()
