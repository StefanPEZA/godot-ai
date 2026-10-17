extends RefCounted

## Summarizes per-frame samples from game_helper's profile_capture.
##
## Pure functions over plain arrays so the editor-side test suite can check
## the statistics without a running game. Preloaded by path from the game
## helper (the game process must not depend on the editor's class cache).

## Frames over this are visible hitches at any refresh rate (two 60 Hz frames).
const HITCH_MSEC := 33.3
## A frame this many times the median counts as a spike even when it stays
## under HITCH_MSEC (e.g. 12 ms in a 4 ms game).
const SPIKE_FACTOR := 2.0


## `samples` is {frame_ms, process_ms, physics_ms, gpu_ms, cpu_render_ms,
## draw_calls, objects, primitives, nodes, orphans, memory_static}: parallel
## arrays, one entry per frame. `context` is passed through and drives hints.
static func summarize(samples: Dictionary, duration_ms: float, top: int, context: Dictionary) -> Dictionary:
	var frame_ms: Array = samples.get("frame_ms", [])
	var count := frame_ms.size()
	var out := {"frame_count": count, "duration_ms": snapped(duration_ms, 0.01), "context": context}
	if count == 0:
		out["hints"] = ["No frames were sampled; the game may be suspended or its main loop blocked."]
		return out
	out["fps_avg"] = snapped(count * 1000.0 / maxf(duration_ms, 0.001), 0.1)
	out["frame_ms"] = distribution(frame_ms)
	## Measured per frame by the renderer (viewport render-time measurement).
	for key: String in ["gpu_ms", "cpu_render_ms"]:
		var values: Array = samples.get(key, [])
		if not values.is_empty() and _max(values) > 0.0:
			out[key] = distribution(values)
	## Performance.TIME_PROCESS / TIME_PHYSICS_PROCESS are not per-frame: the
	## engine refreshes them once a second with the slowest frame of that
	## second, and the process figure includes render submission and any vsync
	## wait. Only their capture-wide maximum is meaningful.
	var engine_max := {}
	for key: String in ["process_ms", "physics_ms"]:
		var values: Array = samples.get(key, [])
		if not values.is_empty():
			engine_max[key.trim_suffix("_ms")] = snapped(_max(values), 0.01)
	if not engine_max.is_empty():
		out["engine_time_max_ms"] = engine_max
	for key: String in ["draw_calls", "objects", "primitives"]:
		var values: Array = samples.get(key, [])
		if not values.is_empty():
			out[key] = {"avg": snapped(_mean(values), 0.1), "max": int(_max(values))}
	var nodes: Array = samples.get("nodes", [])
	if not nodes.is_empty():
		out["nodes"] = {"start": int(nodes[0]), "end": int(nodes[-1]), "max": int(_max(nodes))}
	var orphans: Array = samples.get("orphans", [])
	if not orphans.is_empty():
		out["orphan_nodes"] = {"start": int(orphans[0]), "end": int(orphans[-1])}
	var memory: Array = samples.get("memory_static", [])
	if not memory.is_empty():
		out["memory_static_mb"] = {
			"start": snapped(memory[0] / 1048576.0, 0.01),
			"end": snapped(memory[-1] / 1048576.0, 0.01),
			"max": snapped(_max(memory) / 1048576.0, 0.01),
		}
	var median: float = out.frame_ms.p50
	var spike_floor := median * SPIKE_FACTOR
	var hitches := 0
	var spikes := 0
	for value in frame_ms:
		if value > HITCH_MSEC:
			hitches += 1
		if value > spike_floor:
			spikes += 1
	out["hitch_count"] = hitches
	out["spike_count"] = spikes
	out["worst_frames"] = worst_frames(samples, top)
	out["hints"] = hints(out, context)
	return out


static func distribution(values: Array) -> Dictionary:
	var sorted := values.duplicate()
	sorted.sort()
	return {
		"avg": snapped(_mean(values), 0.01),
		"min": snapped(float(sorted[0]), 0.01),
		"p50": snapped(percentile(sorted, 0.50), 0.01),
		"p95": snapped(percentile(sorted, 0.95), 0.01),
		"p99": snapped(percentile(sorted, 0.99), 0.01),
		"max": snapped(float(sorted[-1]), 0.01),
	}


## Nearest-rank percentile over an ascending array.
static func percentile(sorted: Array, fraction: float) -> float:
	if sorted.is_empty():
		return 0.0
	var rank := clampi(int(ceil(fraction * sorted.size())) - 1, 0, sorted.size() - 1)
	return float(sorted[rank])


## The `top` slowest frames, slowest first, with what else happened in them.
static func worst_frames(samples: Dictionary, top: int) -> Array:
	var frame_ms: Array = samples.get("frame_ms", [])
	var order: Array = range(frame_ms.size())
	order.sort_custom(func(a: int, b: int) -> bool: return frame_ms[a] > frame_ms[b])
	var at_ms: Array = samples.get("at_ms", [])
	var nodes: Array = samples.get("nodes", [])
	var out: Array = []
	for i: int in order.slice(0, top):
		var entry := {"frame": i, "frame_ms": snapped(float(frame_ms[i]), 0.01)}
		if i < at_ms.size():
			entry["at_ms"] = snapped(float(at_ms[i]), 0.1)
		for key: String in ["gpu_ms", "cpu_render_ms"]:
			var values: Array = samples.get(key, [])
			if i < values.size() and float(values[i]) > 0.0:
				entry[key] = snapped(float(values[i]), 0.01)
		var draws: Array = samples.get("draw_calls", [])
		if i < draws.size():
			entry["draw_calls"] = int(draws[i])
		if i > 0 and i < nodes.size() and int(nodes[i]) != int(nodes[i - 1]):
			entry["nodes_delta"] = int(nodes[i]) - int(nodes[i - 1])
		out.append(entry)
	return out


static func hints(summary: Dictionary, context: Dictionary) -> Array:
	var out: Array = []
	var frame: Dictionary = summary.frame_ms
	var p50: float = frame.p50
	var capped := false
	var refresh: float = float(context.get("refresh_rate", 0.0))
	if context.get("vsync", false) and refresh > 0.0 and absf(p50 - 1000.0 / refresh) < 1.5:
		capped = true
		out.append(("Median frame time matches the %d Hz refresh rate: frames are vsync-capped, so "
			+ "frame_ms hides headroom. gpu_ms / cpu_render_ms show the real render cost; run with vsync off "
			+ "to measure script cost.") % int(refresh))
	var max_fps := int(context.get("max_fps", 0))
	if max_fps > 0 and absf(p50 - 1000.0 / max_fps) < 1.5:
		capped = true
		out.append("Median frame time matches Engine.max_fps=%d: frames are capped by the limiter." % max_fps)
	if not context.get("focused", true):
		out.append("The game window was not focused; the OS or low-processor mode may throttle an unfocused window.")
	var gpu: Dictionary = summary.get("gpu_ms", {})
	var render_cpu: Dictionary = summary.get("cpu_render_ms", {})
	if not gpu.is_empty() and gpu.p95 >= frame.p95 * 0.7:
		out.append("GPU-bound: p95 gpu %.2f ms of a %.2f ms p95 frame. Look at draw calls, shaders, overdraw, shadows and resolution." % [gpu.p95, frame.p95])
	elif not capped and not gpu.is_empty():
		var render_p50: float = gpu.p50 + float(render_cpu.get("p50", 0.0))
		if p50 > render_p50 * 1.5 + 1.0:
			out.append(("Rendering accounts for ~%.2f ms of a %.2f ms median frame; the rest is main-thread work "
				+ "(_process/_physics_process scripts, physics, signals). Use the editor's Profiler for per-function cost.") % [render_p50, p50])
	var nodes: Dictionary = summary.get("nodes", {})
	if not nodes.is_empty() and nodes.end - nodes.start > 100:
		out.append("Node count grew by %d during the capture; check for nodes that are spawned and never freed." % (nodes.end - nodes.start))
	var orphans: Dictionary = summary.get("orphan_nodes", {})
	if not orphans.is_empty() and orphans.end > orphans.start:
		out.append("Orphan nodes grew from %d to %d: nodes removed from the tree without queue_free() leak memory." % [orphans.start, orphans.end])
	if int(summary.get("hitch_count", 0)) > 0:
		out.append("%d frame(s) took over %.1f ms; worst_frames shows when and what else spiked." % [summary.hitch_count, HITCH_MSEC])
	return out


static func _mean(values: Array) -> float:
	var total := 0.0
	for value in values:
		total += float(value)
	return total / maxf(values.size(), 1)


static func _max(values: Array) -> float:
	var best := -INF
	for value in values:
		best = maxf(best, float(value))
	return best
