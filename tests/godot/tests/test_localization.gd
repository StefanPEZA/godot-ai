@tool
extends McpTestSuite

const ErrorCodes := preload("res://addons/godot_ai/utils/error_codes.gd")
const LocalizationHandler := preload("res://addons/godot_ai/handlers/localization_handler.gd")

const CSV_PATH := "res://tests/_mcp_loc_fixture.csv"

var _handler: LocalizationHandler
var _saved_translations: PackedStringArray
var _saved_test_locale: String


func suite_name() -> String:
	return "localization"


func suite_setup(_ctx: Dictionary) -> void:
	_handler = LocalizationHandler.new()
	_saved_translations = LocalizationHandler.registered_translations()
	_saved_test_locale = str(ProjectSettings.get_setting(LocalizationHandler.TEST_LOCALE_KEY, ""))


func suite_teardown() -> void:
	ProjectSettings.set_setting(LocalizationHandler.TRANSLATIONS_KEY, _saved_translations)
	ProjectSettings.set_setting(LocalizationHandler.TEST_LOCALE_KEY, _saved_test_locale)
	ProjectSettings.save()
	_remove_fixture()


func _remove_fixture() -> void:
	var info := LocalizationHandler.csv_import_info(CSV_PATH)
	for path in info.dest_files + [CSV_PATH, CSV_PATH + ".import"]:
		if FileAccess.file_exists(str(path)):
			DirAccess.remove_absolute(str(path))
	var efs := EditorInterface.get_resource_filesystem()
	if efs != null:
		efs.update_file(CSV_PATH)


# ----- CSV merge (pure) -----

func test_merge_adds_keys_and_locale_columns() -> void:
	var table := {"header_key": "keys", "locales": ["en"], "rows": [["HELLO", "Hello"]]}
	var merged := LocalizationHandler.merge_entries(table, {
		"HELLO": {"fr": "Bonjour"},
		"BYE": {"en": "Bye", "fr": "Au revoir"},
	})
	assert_eq(merged.table.locales, ["en", "fr"])
	assert_eq(merged.table.rows, [["HELLO", "Hello", "Bonjour"], ["BYE", "Bye", "Au revoir"]])
	assert_eq(merged.added, ["BYE"])
	assert_eq(merged.updated, ["HELLO"])


func test_merge_unchanged_cells_are_not_updates() -> void:
	var table := {"header_key": "keys", "locales": ["en"], "rows": [["HELLO", "Hello"]]}
	var merged := LocalizationHandler.merge_entries(table, {"HELLO": {"en": "Hello"}})
	assert_eq(merged.updated, [])
	assert_eq(merged.added, [])


func test_csv_round_trip_keeps_commas_quotes_and_newlines() -> void:
	var path := "res://tests/_mcp_loc_roundtrip.csv"
	var table := {"header_key": "keys", "locales": ["en"], "rows": [["TRICKY", "a, \"quoted\"\nline"]]}
	assert_eq(LocalizationHandler.write_table(path, table), OK)
	var read := LocalizationHandler.read_csv(path)
	DirAccess.remove_absolute(path)
	assert_eq(read.rows, [["TRICKY", "a, \"quoted\"\nline"]])


# ----- write + register -----

func test_write_csv_imports_and_registers_translations() -> void:
	_remove_fixture()
	var result := _handler.write_csv({
		"path": CSV_PATH,
		"entries": {"MCP_HELLO": {"en": "Hello", "fr": "Bonjour"}},
	})
	assert_has_key(result, "data")
	assert_eq(result.data.importer, "csv_translation")
	assert_eq(result.data.keys_added, ["MCP_HELLO"])
	assert_eq(result.data.translations.size(), 2, "one .translation per locale")
	assert_eq(result.data.registered.size(), 2)
	for path: String in result.data.translations:
		assert_true(LocalizationHandler.registered_translations().has(path))
	var fr_path := ""
	for path: String in result.data.translations:
		if path.contains(".fr."):
			fr_path = path
	var fr := ResourceLoader.load(fr_path, "", ResourceLoader.CACHE_MODE_IGNORE) as Translation
	assert_eq(fr.locale, "fr")
	assert_eq(String(fr.get_message("MCP_HELLO")), "Bonjour")

	var listed := _handler.get_localization({})
	var listed_paths := []
	for entry: Dictionary in listed.data.translations:
		listed_paths.append(entry.path)
	assert_contains(listed_paths, fr_path)

	var removed := _handler.register_translations({"paths": result.data.translations, "enabled": false})
	assert_eq(removed.data.changed.size(), 2)
	assert_false(LocalizationHandler.registered_translations().has(fr_path))


func test_write_csv_validation() -> void:
	assert_is_error(_handler.write_csv({"path": "res://tests/x.txt", "entries": {"A": {"en": "a"}}}),
		ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_is_error(_handler.write_csv({"path": CSV_PATH, "entries": {}}), ErrorCodes.MISSING_REQUIRED_PARAM)
	assert_is_error(_handler.write_csv({"path": CSV_PATH, "entries": {"A": "a"}}), ErrorCodes.WRONG_TYPE)
	assert_is_error(_handler.write_csv({"path": CSV_PATH, "entries": {"A": {"en us": "a"}}}),
		ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_is_error(_handler.write_csv({"path": "res://../x.csv", "entries": {"A": {"en": "a"}}}),
		ErrorCodes.VALUE_OUT_OF_RANGE)


func test_register_rejects_csv_and_missing_files() -> void:
	_handler.write_csv({"path": CSV_PATH, "entries": {"MCP_X": {"en": "x"}}, "register": false})
	assert_is_error(_handler.register_translations({"paths": [CSV_PATH]}), ErrorCodes.WRONG_TYPE)
	assert_is_error(_handler.register_translations({"paths": ["res://tests/_mcp_none.translation"]}),
		ErrorCodes.RESOURCE_NOT_FOUND)
	assert_is_error(_handler.register_translations({"paths": []}), ErrorCodes.MISSING_REQUIRED_PARAM)


# ----- locales -----

func test_set_test_locale_and_clear() -> void:
	var result := _handler.set_locale({"locale": "fr"})
	assert_eq(result.data.setting, LocalizationHandler.TEST_LOCALE_KEY)
	assert_eq(ProjectSettings.get_setting(LocalizationHandler.TEST_LOCALE_KEY), "fr")
	var cleared := _handler.set_locale({"locale": ""})
	assert_eq(cleared.data.previous, "fr")
	assert_eq(ProjectSettings.get_setting(LocalizationHandler.TEST_LOCALE_KEY), "")


func test_set_locale_validation() -> void:
	assert_is_error(_handler.set_locale({"locale": "fr", "setting": "editor"}), ErrorCodes.VALUE_OUT_OF_RANGE)
	assert_is_error(_handler.set_locale({"locale": "", "setting": "fallback"}), ErrorCodes.MISSING_REQUIRED_PARAM)
	assert_is_error(_handler.set_locale({"locale": "fr;rm"}), ErrorCodes.VALUE_OUT_OF_RANGE)
