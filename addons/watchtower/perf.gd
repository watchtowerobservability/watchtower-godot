class_name WatchtowerPerf
extends RefCounted
## Per-session aggregate of frame times and memory. Never keeps per-frame data.

var spike_s := 0.1
var frames := 0
var seconds := 0.0
var spikes := 0
var worst_s := 0.0
var mem_peak := 0
var mem_last := 0


func add_frame(dt: float) -> void:
	frames += 1
	seconds += dt
	worst_s = maxf(worst_s, dt)
	if dt > spike_s:
		spikes += 1


func sample_memory(bytes: int) -> void:
	mem_last = bytes
	mem_peak = maxi(mem_peak, bytes)


func summary() -> Dictionary:
	return {
		"perf.frames": str(frames),
		"perf.avg_fps": "%.1f" % (frames / seconds if seconds > 0.0 else 0.0),
		"perf.spikes": str(spikes),
		"perf.worst_frame_ms": "%.0f" % (worst_s * 1000.0),
		"perf.mem_peak_mb": "%.1f" % (mem_peak / 1048576.0),
		"perf.mem_last_mb": "%.1f" % (mem_last / 1048576.0),
		"perf.seconds": "%.0f" % seconds,
	}


func reset() -> void:
	frames = 0
	seconds = 0.0
	spikes = 0
	worst_s = 0.0
	mem_peak = 0
	mem_last = 0
