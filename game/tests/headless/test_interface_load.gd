extends GdUnitTestSuite
## Headless validation of the interface/ loaders (Phase 2, down-scoped).
##
## Runs the same load path as GameStart.gd: point the compatibility-mode roots at a vanilla
## Victoria 2 install (VIC2_DIR) and load the game definitions, which includes every
## interface/*.gfx file, the fixed interface/*.gui scene list, interface/colors.txt and
## interface/sound.sfx. The test skips itself when VIC2_DIR is not set so CI (without game
## data) stays green, while local runs validate the full corpus.

const VIC2_DIR_ENV: String = "VIC2_DIR"

## One scene-level element from each sampled GUI scene, as loaded by Dataloader::_load_interface_files.
## Scene-level elements are the direct children of the file's guiTypes; elements nested inside a
## windowType live in that window's own registry, so the window itself is referenced for topbar and
## province_interface. Generating the element proves the scene data is parsed and usable.
const SAMPLE_SCENE_ELEMENTS: Dictionary = {
	"topbar": "topbar",
	"menubar": "ButtonMenuButton",
	"province_interface": "province_view",
}

func test_interface_files_load_headlessly() -> void:
	var game_root: String = OS.get_environment(VIC2_DIR_ENV)
	if game_root.is_empty():
		push_warning("VIC2_DIR is not set - skipping the interface file load validation")
		return

	assert_int(GameSingleton.set_compatibility_mode_roots(game_root)).is_equal(OK)
	assert_int(GameSingleton.load_defines_compatibility_mode()).is_equal(OK)

	for scene_name: String in SAMPLE_SCENE_ELEMENTS:
		var element_name: String = SAMPLE_SCENE_ELEMENTS[scene_name]
		var element: Control = GUINode.generate_gui_element(scene_name, element_name)
		assert_object(element).is_not_null()
		if element != null:
			element.free()
