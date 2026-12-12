extends SceneTree
## Headless repro/verification harness for the ScriptRuntime tick path.
## Drives GameSingleton through: set roots -> load defines -> setup bookmark 0 -> start session
## -> repeated update_clock() (which runs InstanceManager::tick -> ScriptRuntime::tick).
## A tick used to SIGSEGV in ScriptRuntime::queue_on_action_event because it read
## InstanceManager::definition_manager before that member was initialised.

var _gs: Object = null
var _ticks: int = 0
var _failed: bool = false

func _initialize() -> void:
	_gs = Engine.get_singleton(&"GameSingleton")
	if _gs == null:
		_fail("GameSingleton singleton not registered")
		return
	var vic2 := OS.get_environment("VIC2_DIR")
	if vic2.is_empty():
		_fail("VIC2_DIR not set")
		return
	if int(_gs.call("set_compatibility_mode_roots", vic2)) != OK:
		_fail("set_compatibility_mode_roots failed")
		return
	if int(_gs.call("load_defines_compatibility_mode", PackedStringArray())) != OK:
		_fail("load_defines_compatibility_mode failed")
		return
	var bookmarks: Array = _gs.call("get_bookmark_info")
	print("HARNESS: bookmarks=", bookmarks.size())
	if bookmarks.is_empty():
		_fail("no bookmarks loaded")
		return
	if int(_gs.call("setup_game", 0)) != OK:
		_fail("setup_game(0) failed")
		return
	if int(_gs.call("start_game_session")) != OK:
		_fail("start_game_session failed")
		return
	print("HARNESS: session started; ticking...")

func _fail(message: String) -> void:
	_failed = true
	print("HARNESS_FAIL: ", message)
	quit(2)

func _process(_delta: float) -> bool:
	if _failed or _gs == null:
		return true
	_gs.call("force_tick_and_update")
	_ticks += 1
	if _ticks == 1:
		print("HARNESS: survived first forced tick (#1)")
	if _ticks >= 120:
		print("HARNESS_OK: survived ", _ticks, " forced day ticks (no crash)")
		quit(0)
		return true
	OS.delay_msec(15)
	return false
