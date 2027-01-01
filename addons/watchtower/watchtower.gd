@tool
extends Node
## Autoload "Watchtower" (exported players) and editor plugin node. Reads project settings
## `watchtower/*` or WT_* env vars, or call init(). Debug builds, the editor included, send nothing
## unless `send_in_debug` is set.

const PENDING := "user://watchtower-pending.json" # 0.1 spill file, still sent if present
const DIR := "user://watchtower"
const CRASHES := "user://watchtower/crashes"
const SESSION := "user://watchtower/session.json"
const MAX_DUMP := 10485760 # the edge refuses bodies over 11 MiB
const MAX_DUMPS := 5
const MAX_PARKED := 10
const TICK := 2.0 # seconds: saves the crash sidecar; every third tick also flushes

var options := {}
var _queue: Array = []
var _lock := Mutex.new()
var _trace := {}
var _http: HTTPRequest
var _timer: Timer
var _jobs: Array = []
var _cur := {}
var _busy := false
var _paused := false
var _closed := false
var _consent := true
var _anon := false
var _user := ""
var _sid := ""
var _crumbs: Array = []
var _dirty := false
var _events := 0
var _dropped := 0
var _ticks := 0
var _prev := {}
var _perf: WatchtowerPerf
var _crash: Object


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	var key := _setting("key", "WT_PUBLISHABLE_KEY", "")
	if not key.is_empty():
		init({"key": key})


func _setting(name: String, env: String, dflt: String) -> String:
	var e := OS.get_environment(env)
	if not e.is_empty():
		return e
	return str(ProjectSettings.get_setting("watchtower/" + name, dflt))


func _flag(name: String, dflt: bool) -> bool:
	return bool(ProjectSettings.get_setting("watchtower/" + name, dflt))


func init(o: Dictionary) -> void:
	if _http != null or _timer != null:
		return
	var key: String = o.get("key", "")
	if key.is_empty():
		push_warning("[watchtower] no key set; capture disabled")
		return
	if key.begins_with("wti_"):
		push_error("[watchtower] refusing a secret ingest key in a game build; use a publishable key")
		return
	if OS.is_debug_build() and not o.get("send_in_debug", _flag("send_in_debug", false)):
		print_verbose("[watchtower] debug build (the editor counts): capture off, set send_in_debug to enable")
		return
	options = {
		"key": key,
		"endpoint": o.get("endpoint", _setting("endpoint", "WT_OTLP_ENDPOINT", "http://localhost:4318")),
		"service": o.get("service", _setting("service", "WT_SERVICE", "godot-game")),
		"environment": o.get("environment", _setting("environment", "WT_ENVIRONMENT", "production")),
		"release": o.get("release", _setting("release", "WT_RELEASE", str(ProjectSettings.get_setting("application/config/version", "")))),
		"max_buffered": o.get("max_buffered", 500),
		"max_events": o.get("max_events", 100), # per session, crashes and perf summary excluded
		"before_send": o.get("before_send", Callable()),
		"transport": o.get("transport", Callable()), # (url, headers, body) -> http status; tests
	}
	_consent = o.get("consent", _flag("consent", true))
	_anon = o.get("anonymous", _flag("anonymous", false))
	_sid = WatchtowerCore.new_id()
	_refresh_resource()
	if not options["transport"].is_valid():
		_http = HTTPRequest.new()
		add_child(_http)
		_http.request_completed.connect(_on_done)
	_timer = Timer.new()
	_timer.wait_time = TICK
	_timer.timeout.connect(_tick)
	add_child(_timer)
	_timer.start()
	if o.get("perf", _flag("perf", false)):
		_perf = WatchtowerPerf.new()
		_perf.spike_s = float(o.get("spike_ms", 100)) / 1000.0
		set_process(true)
	if not Engine.is_editor_hint():
		get_tree().root.child_entered_tree.connect(_on_root_child)
	# Logger is Godot 4.5+; older engines still get capture_* calls.
	if ClassDB.class_exists("Logger"):
		OS.add_logger(load("res://addons/watchtower/logger.gd").new(self))
	_apply_consent()


func _refresh_resource() -> void:
	var r := {
		"godot.version": Engine.get_version_info().get("string", ""),
		"godot.runtime": "editor" if Engine.is_editor_hint() else "game",
		"os.name": OS.get_name(),
	}
	if not _anon:
		r["session.id"] = _sid
		if not _user.is_empty():
			r["user.id"] = _user
	options["resource"] = r


func _device() -> String:
	if XRServer.get_primary_interface() != null:
		return "headset"
	return "mobile" if OS.has_feature("mobile") else "desktop"


## Same text as options, key masked.
func describe() -> String:
	return "Watchtower(key=%s, endpoint=%s, service=%s)" % [WatchtowerCore.mask_key(options.get("key", "")), options.get("endpoint", ""), options.get("service", "")]


func set_trace_context(traceparent: String) -> void:
	_trace = WatchtowerCore.parse_traceparent(traceparent)


## Our opaque account id only; ignored in anonymous mode.
func set_user(id: String) -> void:
	_user = id
	_dirty = true
	if not options.is_empty():
		_refresh_resource()


## Follow the consent decision. false wipes everything kept on disk and stops the crash handler.
func set_consent(yes: bool) -> void:
	if yes == _consent or options.is_empty():
		return
	_consent = yes
	_apply_consent()


func set_anonymous(yes: bool) -> void:
	_anon = yes
	if not options.is_empty():
		_refresh_resource()
		_dirty = true


func add_breadcrumb(cat: String, msg: String, level := "info") -> void:
	if options.is_empty() or not _consent:
		return
	WatchtowerCore.push_bounded(_crumbs, WatchtowerCore.make_crumb(cat, msg, level), 50)
	_dirty = true


## Our own API calls: method, path pattern and status only, never the raw URL.
func add_http_breadcrumb(method: String, url: String, status: int) -> void:
	add_breadcrumb("http", "%s %s -> %d" % [method, WatchtowerCore.path_pattern(url), status], "error" if status >= 400 else "info")


func capture_message(msg: String, severity := 9, attrs := {}) -> void:
	_add(severity, msg, attrs)


## Explicit error capture, e.g. from your own result handling.
func capture_error(msg: String, stack := "", attrs := {}) -> void:
	var a := attrs.duplicate()
	a["exception.message"] = msg
	a["exception.stacktrace"] = stack
	_add(17, msg, a)


func _add(severity: int, body: String, attrs: Dictionary) -> void:
	if options.is_empty() or not _consent:
		return
	if _events >= options["max_events"]:
		_dropped += 1
		return
	_events += 1
	var a := attrs.duplicate()
	if severity >= 17 and not _crumbs.is_empty():
		a["breadcrumbs"] = JSON.stringify(_crumbs.slice(-20))
	_push(WatchtowerCore.make_record(options, severity, body, a, _trace), severity >= 17)


func _push(rec: Dictionary, now: bool) -> void:
	var r: Variant = rec
	var cb: Callable = options["before_send"]
	if cb.is_valid():
		r = cb.call(rec)
		if r == null:
			return
	_lock.lock()
	WatchtowerCore.push_bounded(_queue, r, options["max_buffered"])
	_lock.unlock()
	if now:
		flush()


func _tick() -> void:
	if _paused:
		return
	_ticks += 1
	if _dirty:
		_save_session()
	if _perf != null:
		_perf.sample_memory(OS.get_static_memory_usage())
	if _ticks % 3 == 0:
		flush()


func _process(delta: float) -> void:
	if _perf != null:
		_perf.add_frame(delta)


func flush() -> void:
	if _paused or options.is_empty() or not _consent:
		return
	_lock.lock()
	var batch := _queue.slice(0, 100)
	_queue = _queue.slice(batch.size())
	_lock.unlock()
	if not batch.is_empty():
		_enqueue("/v1/logs", "application/json", WatchtowerCore.build_otlp(options, batch).to_utf8_buffer(), "", batch)
	_pump()


func _enqueue(path: String, ctype: String, body: PackedByteArray, file := "", records := []) -> void:
	_jobs.append({"url": str(options["endpoint"]).rstrip("/") + path, "ctype": ctype, "body": body, "file": file, "records": records})


func _pump() -> void:
	if _busy or _paused or _jobs.is_empty():
		return
	_cur = _jobs.pop_front()
	_busy = true
	var h := PackedStringArray(["Content-Type: " + _cur["ctype"], "Authorization: Bearer " + options["key"]])
	var t: Callable = options["transport"]
	if t.is_valid():
		var code: int = t.call(_cur["url"], h, _cur["body"])
		_done(HTTPRequest.RESULT_SUCCESS if code > 0 else HTTPRequest.RESULT_CANT_CONNECT, code)
	elif _http.request_raw(_cur["url"], h, HTTPClient.METHOD_POST, _cur["body"]) != OK:
		_done(HTTPRequest.RESULT_CANT_CONNECT, 0)


func _on_done(result: int, code: int, _h: PackedStringArray, _b: PackedByteArray) -> void:
	_done(result, code)


func _done(result: int, code: int) -> void:
	_busy = false
	var retry := result != HTTPRequest.RESULT_SUCCESS or code >= 500 or code == 429
	var j := _cur
	_cur = {}
	if retry:
		# logs go back to the queue; a dump or parked file stays on disk for the next launch
		_lock.lock()
		_queue = j.get("records", []) + _queue
		while _queue.size() > options["max_buffered"]:
			_queue.pop_front()
		_lock.unlock()
	else:
		if not str(j.get("file", "")).is_empty():
			DirAccess.remove_absolute(j["file"])
		_pump()


# ---- consent, crash files, sidecar ----

func _apply_consent() -> void:
	if not _consent:
		_wipe()
		return
	DirAccess.make_dir_recursive_absolute(CRASHES)
	_load_prev()
	if _crash == null and ClassDB.class_exists("WatchtowerCrash"):
		_crash = ClassDB.instantiate("WatchtowerCrash")
	if _crash != null:
		_crash.install(ProjectSettings.globalize_path(CRASHES), _sid)
	_send_crashes()
	_send_parked()
	_save_session()


func _wipe() -> void:
	_jobs.clear()
	_crumbs.clear()
	_queue.clear()
	if _crash != null:
		_crash.uninstall()
	for d in [CRASHES, DIR]:
		var da := DirAccess.open(d)
		if da != null:
			for f in da.get_files():
				da.remove(f)
	DirAccess.remove_absolute(ProjectSettings.globalize_path(PENDING))


func _load_prev() -> void:
	_prev = {}
	if FileAccess.file_exists(SESSION):
		var j = JSON.parse_string(FileAccess.get_file_as_string(SESSION))
		if j is Dictionary:
			_prev = j


func _save_session() -> void:
	_dirty = false
	if not _consent or options.is_empty():
		return
	var f := FileAccess.open(SESSION, FileAccess.WRITE)
	if f:
		f.store_string(JSON.stringify({
			"id": _sid, "crumbs": _crumbs, "user": "" if _anon else _user,
			"release": options["release"], "environment": options["environment"],
			"godot": Engine.get_version_info().get("string", ""), "os": OS.get_name(), "device": _device(),
		}))


func _send_crashes() -> void:
	var da := DirAccess.open(CRASHES)
	if da == null:
		return
	var files := []
	for f in da.get_files():
		if f.ends_with(".dmp") and f != _sid + ".dmp":
			files.append(f)
	files.sort()
	while files.size() > MAX_DUMPS:
		da.remove(files.pop_front())
	for f in files:
		var path: String = CRASHES + "/" + f
		var data := FileAccess.get_file_as_bytes(path)
		if data.is_empty() or data.size() > MAX_DUMP: # empty = a clean run's placeholder
			da.remove(f)
			continue
		var prev: Dictionary = _prev if _prev.get("id", "") == f.get_basename() else {}
		var rec: Variant = WatchtowerCore.make_record(options, 21, "Native crash (minidump)", {"crash.kind": "minidump"})
		var cb: Callable = options["before_send"]
		if cb.is_valid():
			rec = cb.call(rec)
			if rec == null:
				da.remove(f)
				continue
		# the id derives from the file name, so a resend after a pause cannot double-count
		var ev := WatchtowerCore.make_crash_event(options, prev, rec, f.md5_text())
		_enqueue("/api/0/envelope/", "application/x-sentry-envelope", WatchtowerCore.build_crash_envelope(ev, data), ProjectSettings.globalize_path(path))
	_pump()


# ---- offline parking ----

func _park_queue() -> void:
	_lock.lock()
	var q := _queue
	_queue = []
	_lock.unlock()
	for j in _jobs:
		q = j["records"] + q
	_jobs.clear()
	if q.is_empty() or not _consent:
		return
	var da := DirAccess.open(DIR)
	if da == null:
		DirAccess.make_dir_recursive_absolute(DIR)
		da = DirAccess.open(DIR)
	var parked := []
	for f in da.get_files():
		if f.begins_with("pending-"):
			parked.append(f)
	parked.sort()
	while parked.size() >= MAX_PARKED:
		da.remove(parked.pop_front())
	var f := FileAccess.open("%s/pending-%d.json" % [DIR, Time.get_ticks_usec()], FileAccess.WRITE)
	if f:
		f.store_string(WatchtowerCore.build_otlp(options, q))


func _send_parked() -> void:
	var files := []
	var da := DirAccess.open(DIR)
	if da != null:
		for f in da.get_files():
			if f.begins_with("pending-"):
				files.append(DIR + "/" + f)
	if FileAccess.file_exists(PENDING):
		files.append(PENDING)
	for p in files:
		var body := FileAccess.get_file_as_bytes(p)
		if body.is_empty():
			DirAccess.remove_absolute(ProjectSettings.globalize_path(p))
		else:
			_enqueue("/v1/logs", "application/json", body, ProjectSettings.globalize_path(p))
	_pump()


# ---- lifecycle: Quest sleep/wake, exit, scene breadcrumbs ----

func _notification(what: int) -> void:
	if options.is_empty():
		return
	if what == NOTIFICATION_APPLICATION_PAUSED:
		_paused = true
		_timer.stop()
		set_process(false)
		_emit_perf()
		_save_session()
		_park_queue()
	elif what == NOTIFICATION_APPLICATION_RESUMED and _paused:
		_paused = false
		_timer.start()
		set_process(_perf != null)
		_send_parked()
		_send_crashes()
	elif (what == NOTIFICATION_WM_CLOSE_REQUEST or what == NOTIFICATION_PREDELETE) and not _closed:
		_closed = true
		_emit_perf()
		_park_queue()
		if _crash != null:
			_crash.uninstall() # a clean exit leaves no dump file
		DirAccess.remove_absolute(ProjectSettings.globalize_path(SESSION))


func _emit_perf() -> void:
	if _perf == null or _perf.frames == 0 or not _consent:
		return
	var a := _perf.summary()
	a["perf.dropped_events"] = str(_dropped)
	_perf.reset()
	_push(WatchtowerCore.make_record(options, 9, "session.perf", a, _trace), false)


func _on_root_child(n: Node) -> void:
	if n == self or n is Window or ProjectSettings.has_setting("autoload/" + str(n.name)):
		return
	add_breadcrumb("scene", "-> " + (n.scene_file_path if not n.scene_file_path.is_empty() else str(n.name)))
