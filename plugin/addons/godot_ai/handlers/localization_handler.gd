@tool
extends "res://addons/godot_ai/handlers/command_handler.gd"

## Localization: translation CSVs, the project's registered translations, and
## the test/fallback locales.
##
## Godot imports a translation CSV (header `keys,<locale>,...`, one row per
## key) into one `.translation` file per locale, and loads the files listed in
## `internationalization/locale/translations` at startup. `.po` files are
## loaded as translations directly. Project settings are saved to disk and
## are not editor-undoable, like project_manage(op="settings_set").

const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")

const TRANSLATIONS_KEY := "internationalization/locale/translations"
const TEST_LOCALE_KEY := "internationalization/locale/test"
const FALLBACK_LOCALE_KEY := "internationalization/locale/fallback"
const CSV_IMPORTER := "csv_translation"
const MAX_ENTRIES := 5000
const MAX_CSV_SOURCES := 200


# ----- read -----

func get_localization(_params: Dictionary) -> Dictionary:
	var translations: Array = []
	for path: String in registered_translations():
		var entry := {"path": path, "exists": ResourceLoader.exists(path)}
		if entry.exists:
			var translation := ResourceLoader.load(path) as Translation
			if translation != null:
				entry["locale"] = translation.locale
				## The CSV importer compresses by default: an OptimizedTranslation
				## keeps only hashes, so it translates but cannot list or count
				## its messages.
				if translation is OptimizedTranslation:
					entry["compressed"] = true
				else:
					entry["message_count"] = translation.get_message_count()
		translations.append(entry)
	var sources: Array = []
	_collect_csv_sources(EditorInterface.get_resource_filesystem().get_filesystem() if EditorInterface.get_resource_filesystem() != null else null, sources)
	return {
		"data": {
			"translations": translations,
			"test_locale": str(ProjectSettings.get_setting(TEST_LOCALE_KEY, "")),
			"fallback_locale": str(ProjectSettings.get_setting(FALLBACK_LOCALE_KEY, "en")),
			"csv_sources": sources,
		}
	}


static func registered_translations() -> PackedStringArray:
	return PackedStringArray(ProjectSettings.get_setting(TRANSLATIONS_KEY, PackedStringArray()))


static func _collect_csv_sources(dir: EditorFileSystemDirectory, out: Array) -> void:
	if dir == null or out.size() >= MAX_CSV_SOURCES:
		return
	for i: int in dir.get_file_count():
		var path := dir.get_file_path(i)
		if path.get_extension().to_lower() != "csv":
			continue
		var info := csv_import_info(path)
		if info.importer == CSV_IMPORTER:
			out.append({"path": path, "translations": info.dest_files})
	for i: int in dir.get_subdir_count():
		_collect_csv_sources(dir.get_subdir(i), out)


## {importer, dest_files} from a CSV's `.import` sidecar (empty when absent).
static func csv_import_info(path: String) -> Dictionary:
	var config := ConfigFile.new()
	if config.load(path + ".import") != OK:
		return {"importer": "", "dest_files": []}
	return {
		"importer": str(config.get_value("remap", "importer", "")),
		"dest_files": Array(config.get_value("deps", "dest_files", [])),
	}


# ----- CSV authoring -----

## Create or update a translation CSV. `entries` is {key: {locale: text}};
## existing keys are updated cell by cell, new keys appended, new locales
## added as columns. Reimports the CSV and, with register=true, adds the
## generated .translation files to the project.
func write_csv(params: Dictionary) -> Dictionary:
	var path := str(params.get("path", ""))
	var path_err: Variant = McpPathValidator.path_error(path, "path", true)
	if path_err != null:
		return path_err
	if path.get_extension().to_lower() != "csv":
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "path must be a .csv file")
	var entries: Variant = params.get("entries", {})
	if not entries is Dictionary or (entries as Dictionary).is_empty():
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM,
			"Missing required param: entries ({key: {locale: text}}, non-empty)")
	if (entries as Dictionary).size() > MAX_ENTRIES:
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "entries: at most %d keys per call" % MAX_ENTRIES)
	for key in entries:
		if str(key).is_empty():
			return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "entries: keys must be non-empty")
		if not entries[key] is Dictionary:
			return ErrorCodes.make(ErrorCodes.WRONG_TYPE, "entries['%s'] must be an object of locale -> text" % key)
		for locale in entries[key]:
			if not _valid_locale_code(str(locale)):
				return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE,
					"entries['%s']: '%s' is not a locale code (e.g. en, fr, pt_BR)" % [key, locale])

	var table := read_csv(path)
	if table.has("error"):
		return table
	var merged := merge_entries(table, entries)
	var write_err := write_table(path, merged.table)
	if write_err != OK:
		return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Failed to write %s: %s" % [path, error_string(write_err)])

	var data := {
		"path": path,
		"locales": merged.table.locales,
		"key_count": merged.table.rows.size(),
		"keys_added": merged.added,
		"keys_updated": merged.updated,
		"undoable": false,
		"reason": "Translation CSVs and project settings are written to disk",
	}
	var efs := EditorInterface.get_resource_filesystem()
	if efs != null:
		efs.update_file(path)
		efs.reimport_files(PackedStringArray([path]))
	var info := csv_import_info(path)
	data["importer"] = info.importer
	data["translations"] = info.dest_files
	if info.importer != CSV_IMPORTER:
		data["hint"] = "%s is not imported as a translation (importer '%s'); set it with filesystem_manage(op=\"import_set\") or the Import dock." % [path, info.importer]
		return {"data": data}
	if params.get("register", true):
		var registered := register_paths(info.dest_files, true)
		if registered.has("error"):
			return registered
		data["registered"] = registered.changed
	return {"data": data}


## {locales: [...], rows: [[key, cell...]], header_key: String} or an error.
static func read_csv(path: String) -> Dictionary:
	var table := {"header_key": "keys", "locales": [], "rows": []}
	if not FileAccess.file_exists(path):
		return table
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Failed to open %s" % path)
	var header := file.get_csv_line()
	if header.is_empty() or (header.size() == 1 and header[0].is_empty()):
		return table
	table.header_key = header[0]
	table.locales = Array(header.slice(1))
	while not file.eof_reached():
		var line := file.get_csv_line()
		if line.is_empty() or (line.size() == 1 and line[0].is_empty()):
			continue
		var row := Array(line)
		while row.size() < table.locales.size() + 1:
			row.append("")
		table.rows.append(row)
	return table


static func merge_entries(table: Dictionary, entries: Dictionary) -> Dictionary:
	var locales: Array = table.locales.duplicate()
	var rows: Array = table.rows.duplicate(true)
	var row_by_key := {}
	for r: int in rows.size():
		row_by_key[str(rows[r][0])] = r
	var added: Array = []
	var updated: Array = []
	for key in entries:
		for locale in entries[key]:
			if not str(locale) in locales:
				locales.append(str(locale))
				for row: Array in rows:
					row.append("")
		var key_text := str(key)
		var row_index: int = row_by_key.get(key_text, -1)
		if row_index < 0:
			var row := [key_text]
			for i: int in locales.size():
				row.append("")
			rows.append(row)
			row_index = rows.size() - 1
			row_by_key[key_text] = row_index
			added.append(key_text)
		var changed := false
		for locale in entries[key]:
			var column := locales.find(str(locale)) + 1
			var text := str(entries[key][locale])
			if rows[row_index][column] != text:
				rows[row_index][column] = text
				changed = true
		if changed and not key_text in added:
			updated.append(key_text)
	return {
		"table": {"header_key": table.header_key, "locales": locales, "rows": rows},
		"added": added,
		"updated": updated,
	}


static func write_table(path: String, table: Dictionary) -> Error:
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		return FileAccess.get_open_error()
	var header := PackedStringArray([table.header_key])
	header.append_array(PackedStringArray(table.locales))
	file.store_csv_line(header)
	for row: Array in table.rows:
		file.store_csv_line(PackedStringArray(row))
	file.close()
	return OK


static func _valid_locale_code(locale: String) -> bool:
	if locale.is_empty() or locale.length() > 16:
		return false
	for c in locale:
		if not (c == "_" or c == "-" or c == "@" or (c >= "a" and c <= "z") or (c >= "A" and c <= "Z") or (c >= "0" and c <= "9")):
			return false
	return true


# ----- registration -----

func register_translations(params: Dictionary) -> Dictionary:
	var paths: Variant = params.get("paths", [])
	if paths is String:
		paths = [paths]
	if not paths is Array or (paths as Array).is_empty():
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM, "Missing required param: paths (non-empty list)")
	var enabled: bool = params.get("enabled", true)
	if enabled:
		for raw in paths:
			var path := str(raw)
			var loadable_err: Variant = McpPathValidator.loadable_error(path, "paths")
			if loadable_err != null:
				return loadable_err
			if not ResourceLoader.exists(path):
				return ErrorCodes.make(ErrorCodes.RESOURCE_NOT_FOUND, "Translation not found: %s" % path)
			if not ResourceLoader.load(path) is Translation:
				return ErrorCodes.make(ErrorCodes.WRONG_TYPE,
					"%s is not a Translation (register the generated .translation files or a .po file, not the .csv)" % path)
	var result := register_paths(paths, enabled)
	if result.has("error"):
		return result
	return {"data": {
		"translations": Array(registered_translations()),
		"changed": result.changed,
		"undoable": false,
		"reason": "ProjectSettings changes are saved to disk",
	}}


## Add (enabled) or remove paths from the translations setting and save.
static func register_paths(paths: Array, enabled: bool) -> Dictionary:
	var current := registered_translations()
	var changed: Array = []
	for raw in paths:
		var path := str(raw)
		var present := current.has(path)
		if enabled and not present:
			current.append(path)
			changed.append(path)
		elif not enabled and present:
			current.remove_at(current.find(path))
			changed.append(path)
	if changed.is_empty():
		return {"changed": changed}
	var previous: Variant = ProjectSettings.get_setting(TRANSLATIONS_KEY, PackedStringArray())
	ProjectSettings.set_setting(TRANSLATIONS_KEY, current)
	var err := ProjectSettings.save()
	if err != OK:
		ProjectSettings.set_setting(TRANSLATIONS_KEY, previous)
		return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Failed to save project settings (error %d)" % err)
	return {"changed": changed}


# ----- locales -----

## Set the test locale (what the running game uses; "" clears it) or the
## fallback locale.
func set_locale(params: Dictionary) -> Dictionary:
	var which := str(params.get("setting", "test"))
	if not which in ["test", "fallback"]:
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "setting must be \"test\" or \"fallback\"")
	var locale := str(params.get("locale", ""))
	if which == "fallback" and locale.is_empty():
		return ErrorCodes.make(ErrorCodes.MISSING_REQUIRED_PARAM, "Missing required param: locale (the fallback cannot be empty)")
	if not locale.is_empty() and not _valid_locale_code(locale):
		return ErrorCodes.make(ErrorCodes.VALUE_OUT_OF_RANGE, "'%s' is not a locale code (e.g. en, fr, pt_BR)" % locale)
	var key := TEST_LOCALE_KEY if which == "test" else FALLBACK_LOCALE_KEY
	var previous: Variant = ProjectSettings.get_setting(key, "")
	ProjectSettings.set_setting(key, locale)
	var err := ProjectSettings.save()
	if err != OK:
		ProjectSettings.set_setting(key, previous)
		return ErrorCodes.make(ErrorCodes.INTERNAL_ERROR, "Failed to save project settings (error %d)" % err)
	var data := {
		"setting": key,
		"locale": locale,
		"previous": str(previous),
		"standardized": TranslationServer.standardize_locale(locale) if not locale.is_empty() else "",
		"undoable": false,
		"reason": "ProjectSettings changes are saved to disk",
	}
	if which == "test":
		data["hint"] = "Applies to the next project_run; a running game keeps its locale."
	var available := {}
	for path: String in registered_translations():
		var translation := ResourceLoader.load(path) as Translation if ResourceLoader.exists(path) else null
		if translation != null:
			available[translation.locale] = true
	if not locale.is_empty() and not available.is_empty() and not available.has(locale) \
			and not available.has(TranslationServer.standardize_locale(locale)):
		data["warning"] = "No registered translation has locale '%s' (have: %s)" % [locale, ", ".join(available.keys())]
	return {"data": data}
