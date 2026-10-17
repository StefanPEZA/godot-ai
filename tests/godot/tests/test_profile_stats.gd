@tool
extends McpTestSuite

const ProfileStats := preload("res://addons/godot_ai/runtime/profile_stats.gd")

## Statistics behind game_manage(op="profile_capture"), on synthetic samples.


func suite_name() -> String:
	return "profile_stats"


func _samples(frame_ms: Array) -> Dictionary:
	var at := []
	var t := 0.0
	for value in frame_ms:
		t += float(value)
		at.append(t)
	return {"frame_ms": frame_ms, "at_ms": at}


func test_percentile_is_nearest_rank() -> void:
	var sorted := [1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0, 9.0, 10.0]
	assert_eq(ProfileStats.percentile(sorted, 0.5), 5.0)
	assert_eq(ProfileStats.percentile(sorted, 0.95), 10.0)
	assert_eq(ProfileStats.percentile(sorted, 0.0), 1.0)
	assert_eq(ProfileStats.percentile([], 0.5), 0.0)


func test_summary_reports_distribution_and_spikes() -> void:
	var frames := []
	for i: int in 99:
		frames.append(10.0)
	frames.append(50.0)
	var summary := ProfileStats.summarize(_samples(frames), 1040.0, 3, {})
	assert_eq(summary.frame_count, 100)
	assert_eq(summary.frame_ms.p50, 10.0)
	assert_eq(summary.frame_ms.max, 50.0)
	assert_eq(summary.hitch_count, 1)
	assert_eq(summary.spike_count, 1)
	assert_eq(summary.worst_frames[0].frame, 99)
	assert_eq(summary.worst_frames[0].frame_ms, 50.0)
	assert_eq(summary.worst_frames.size(), 3)
	assert_true(absf(summary.fps_avg - 96.2) < 0.001, "100 frames in 1040 ms")


func test_empty_capture_explains_itself() -> void:
	var summary := ProfileStats.summarize({"frame_ms": []}, 0.0, 5, {})
	assert_eq(summary.frame_count, 0)
	assert_true(summary.hints.size() > 0)


func test_vsync_cap_hint() -> void:
	var frames := []
	for i: int in 60:
		frames.append(16.67)
	var summary := ProfileStats.summarize(_samples(frames), 1000.0, 1, {"vsync": true, "refresh_rate": 60.0})
	assert_true(str(summary.hints).contains("vsync-capped"))


func test_gpu_bound_hint_and_worst_frame_counters() -> void:
	var samples := _samples([10.0, 10.0, 30.0])
	samples["gpu_ms"] = [8.0, 8.0, 25.0]
	samples["draw_calls"] = [100, 100, 900]
	samples["nodes"] = [50, 50, 80]
	var summary := ProfileStats.summarize(samples, 50.0, 1, {})
	assert_true(str(summary.hints).contains("GPU-bound"))
	var worst: Dictionary = summary.worst_frames[0]
	assert_eq(worst.frame, 2)
	assert_eq(worst.gpu_ms, 25.0)
	assert_eq(worst.draw_calls, 900)
	assert_eq(worst.nodes_delta, 30)


func test_main_thread_hint_when_rendering_is_small() -> void:
	var samples := _samples([12.0, 12.0, 12.0])
	samples["gpu_ms"] = [1.0, 1.0, 1.0]
	samples["cpu_render_ms"] = [0.5, 0.5, 0.5]
	var summary := ProfileStats.summarize(samples, 36.0, 1, {"vsync": false})
	assert_true(str(summary.hints).contains("main-thread work"))


func test_capped_frames_skip_the_main_thread_hint() -> void:
	## At a vsync cap the frame is mostly waiting, not script work.
	var samples := _samples([16.67, 16.67, 16.67])
	samples["gpu_ms"] = [1.0, 1.0, 1.0]
	var summary := ProfileStats.summarize(samples, 50.0, 1, {"vsync": true, "refresh_rate": 60.0})
	assert_false(str(summary.hints).contains("main-thread work"))


func test_engine_process_times_report_only_their_maximum() -> void:
	## TIME_PROCESS is a once-a-second max, so no per-frame distribution.
	var samples := _samples([10.0, 10.0])
	samples["process_ms"] = [4.0, 7.5]
	samples["physics_ms"] = [0.2, 0.3]
	var summary := ProfileStats.summarize(samples, 20.0, 1, {})
	assert_false(summary.has("process_ms"))
	assert_eq(summary.engine_time_max_ms, {"process": 7.5, "physics": 0.3})


func test_zero_gpu_samples_are_omitted() -> void:
	## A renderer that does not report GPU time leaves gpu_ms at 0.
	var samples := _samples([10.0, 11.0])
	samples["gpu_ms"] = [0.0, 0.0]
	var summary := ProfileStats.summarize(samples, 21.0, 1, {})
	assert_false(summary.has("gpu_ms"))


func test_growth_hints() -> void:
	var samples := _samples([10.0, 10.0])
	samples["nodes"] = [100, 400]
	samples["orphans"] = [0, 12]
	var summary := ProfileStats.summarize(samples, 20.0, 1, {})
	assert_eq(summary.nodes, {"start": 100, "end": 400, "max": 400})
	assert_true(str(summary.hints).contains("Node count grew by 300"))
	assert_true(str(summary.hints).contains("Orphan nodes grew"))
