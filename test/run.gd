extends SceneTree
## Headless tests: godot --headless --path . -s test/run.gd  (exit code 1 on failure)

var failed := 0


func check(cond: bool, name: String) -> void:
	if not cond:
		failed += 1
		printerr("FAIL: ", name)


func _init() -> void:
	var o := {"service": "g", "environment": "dev", "release": "1.0"}

	check(WatchtowerCore.mask_key("wtp_abcdefgh") == "wtp_****", "mask")
	check(WatchtowerCore.mask_key("") == "", "mask empty")

	var s := WatchtowerCore.scrub("Authorization: Bearer abc.def key wtp_zzz")
	check(not s.contains("abc.def") and not s.contains("wtp_zzz"), "scrub")

	var tp := WatchtowerCore.parse_traceparent("00-" + "A".repeat(32) + "-" + "b".repeat(16) + "-01")
	check(tp.get("trace_id", "") == "a".repeat(32), "traceparent ok")
	check(WatchtowerCore.parse_traceparent("nope").is_empty(), "traceparent bad")

	var r := WatchtowerCore.make_record(o, 17, "boom \"x\"\n", {"wt.tenant": "evil", "k": "v"}, tp)
	check(not r["attrs"].has("wt.tenant"), "wt.* dropped")
	var j := WatchtowerCore.build_otlp(o, [r])
	var parsed = JSON.parse_string(j)
	check(parsed != null, "valid json")
	var rec = parsed["resourceLogs"][0]["scopeLogs"][0]["logRecords"][0]
	check(rec["body"]["stringValue"] == "boom \"x\"\n", "body round trip")
	check(rec["traceId"] == "a".repeat(32), "trace id")
	check(rec["severityText"] == "ERROR", "severity")
	check(not j.contains("wt.tenant"), "no wt attr in payload")

	var q := []
	for i in 3:
		WatchtowerCore.push_bounded(q, {"i": i}, 2)
	check(q.size() == 2 and q[0]["i"] == 1, "bounded drops oldest")

	check(WatchtowerCore.path_pattern("https://api.x.io/v1/users/123/posts?token=1") == "/v1/users/:id/posts", "path pattern")
	var sc := WatchtowerCore.scrub("at C:\\Users\\bob\\g.gd and /home/amy/g.gd, https://h.io/home/x?k=v mail me@x.io")
	check(not sc.contains("bob") and not sc.contains("amy") and not sc.contains("k=v") and not sc.contains("me@x"), "scrub pii")
	check(sc.contains("~") and sc.contains("https://h.io/home/x"), "scrub keeps urls")

	var p := WatchtowerPerf.new()
	for dt in [0.01, 0.01, 0.5]:
		p.add_frame(dt)
	p.sample_memory(2097152)
	var ps := p.summary()
	check(ps["perf.frames"] == "3" and ps["perf.spikes"] == "1" and ps["perf.worst_frame_ms"] == "500", "perf summary")
	check(ps["perf.mem_peak_mb"] == "2.0", "perf memory")
	p.reset()
	check(p.frames == 0, "perf reset")

	var env := WatchtowerCore.build_crash_envelope({"event_id": "e"}, PackedByteArray([1, 2, 3]))
	check(env.size() > 3 and env.get_string_from_ascii().contains("event.minidump"), "crash envelope")


func fresh(extra := {}) -> Array:
	for d in ["user://watchtower/crashes", "user://watchtower"]:
		var da := DirAccess.open(d)
		if da != null:
			for f in da.get_files():
				da.remove(f)
	var t := WatchtowerMemoryTransport.new()
	var n: Node = load("res://addons/watchtower/watchtower.gd").new()
	root.add_child(n)
	var o := {"key": "wtp_testkey123", "endpoint": "http://x.test", "send_in_debug": true, "transport": t.send}
	o.merge(extra, true)
	n.init(o)
	return [n, t]


func texts(t: WatchtowerMemoryTransport) -> String:
	var s := ""
	for r in t.sent:
		s += r["text"]
	return s


var _ran := false


func _process(_d: float) -> bool:
	if not _ran:
		_ran = true
		run_node_tests()
	return true


func run_node_tests() -> void:
	# debug builds send nothing unless asked
	var t0 := WatchtowerMemoryTransport.new()
	var n0: Node = load("res://addons/watchtower/watchtower.gd").new()
	root.add_child(n0)
	n0.init({"key": "wtp_k", "transport": t0.send})
	n0.capture_error("x")
	n0.flush()
	check(t0.sent.is_empty() and n0.options.is_empty(), "debug build sends nothing")

	# no consent, nothing sent and nothing kept
	var a := fresh({"consent": false})
	a[0].capture_error("x")
	a[0].flush()
	check(a[1].sent.is_empty() and not FileAccess.file_exists("user://watchtower/session.json"), "no consent: nothing sent or kept")
	a[0].set_consent(true)
	a[0].capture_error("after yes")
	check(a[1].sent.size() == 1, "consent granted later sends")
	a[0].set_consent(false)
	a[0].add_breadcrumb("nav", "x")
	a[0].capture_error("after no")
	check(a[1].sent.size() == 1 and not FileAccess.file_exists("user://watchtower/session.json"), "consent withdrawn wipes and stops")

	# PII scrubbing and the request shape
	var b := fresh()
	b[0].capture_error("save failed at /Users/bob/g.gd?x=1 for me@x.io via https://a.io/p?token=s3cr3t")
	check(b[1].sent.size() == 1, "error sent at once")
	var body: String = texts(b[1])
	check(b[1].sent[0]["url"] == "http://x.test/v1/logs", "logs url")
	check(not body.contains("bob") and not body.contains("s3cr3t") and not body.contains("me@x.io"), "payload has no pii")
	check("Authorization: Bearer wtp_testkey123" in b[1].sent[0]["headers"], "bearer header")

	# beforeSend drops
	var c := fresh({"before_send": func(r): return null})
	c[0].capture_error("x")
	c[0].flush()
	check(c[1].sent.is_empty(), "before_send drop")

	# rate limit
	var d := fresh({"max_events": 3})
	for i in 10:
		d[0].capture_error("e%d" % i)
	check(texts(d[1]).count("\"body\":{\"stringValue\":\"e") == 3, "rate limit per session")

	# anonymous mode and user id
	var e := fresh({"anonymous": true})
	e[0].set_user("acct_1")
	e[0].capture_error("x")
	check(not texts(e[1]).contains("session.id") and not texts(e[1]).contains("acct_1"), "anonymous: no session or user id")
	var f := fresh()
	f[0].set_user("acct_1")
	f[0].capture_error("x")
	check(texts(f[1]).contains("acct_1") and texts(f[1]).contains("session.id"), "identified: user and session id")

	# headset sleep: nothing sent while paused, parked, sent after resume
	var g := fresh()
	g[0].capture_message("queued", 9)
	g[0].notification(Node.NOTIFICATION_APPLICATION_PAUSED)
	g[0].capture_error("while paused")
	g[0].flush()
	check(g[1].sent.is_empty(), "no send while paused")
	g[0].notification(Node.NOTIFICATION_APPLICATION_RESUMED)
	g[0].flush()
	check(texts(g[1]).contains("queued") and texts(g[1]).contains("while paused"), "sent after resume")

	# offline: a 503 keeps records for the retry
	var h := fresh()
	h[1].status = 503
	h[0].capture_error("offline")
	h[1].status = 200
	h[0].flush()
	check(h[1].sent.size() == 2 and h[1].sent[1]["text"].contains("offline"), "retry after failure")

	# perf summary is aggregated, emitted once at pause
	var i := fresh({"perf": true, "spike_ms": 50})
	for dt in [0.016, 0.016, 0.2]:
		i[0]._perf.add_frame(dt)
	i[0].notification(Node.NOTIFICATION_APPLICATION_PAUSED)
	i[0].notification(Node.NOTIFICATION_APPLICATION_RESUMED)
	i[0].flush()
	var pb := texts(i[1])
	check(pb.contains("session.perf") and pb.contains("perf.spikes") and pb.count("session.perf") == 1, "perf summary")

	# scene breadcrumbs reach the crash sidecar
	var j := fresh()
	var lvl := Node.new()
	lvl.name = "Level1"
	root.add_child(lvl)
	j[0]._save_session()
	check(FileAccess.get_file_as_string("user://watchtower/session.json").contains("Level1"), "scene breadcrumb saved")

	# a dump left by the previous run is sent with its breadcrumbs, then removed
	DirAccess.make_dir_recursive_absolute("user://watchtower/crashes")
	var sf := FileAccess.open("user://watchtower/session.json", FileAccess.WRITE)
	sf.store_string(JSON.stringify({"id": "abc123", "release": "0.9", "crumbs": [WatchtowerCore.make_crumb("scene", "-> res://a.tscn /Users/bob/x")]}))
	sf.close()
	var df := FileAccess.open("user://watchtower/crashes/abc123.dmp", FileAccess.WRITE)
	df.store_buffer(PackedByteArray([77, 68, 77, 80]))
	df.close()
	var t := WatchtowerMemoryTransport.new()
	var k: Node = load("res://addons/watchtower/watchtower.gd").new()
	root.add_child(k)
	k.init({"key": "wtp_k", "endpoint": "http://x.test", "send_in_debug": true, "transport": t.send})
	var ct := texts(t)
	check(ct.contains("event.minidump") and ct.contains("\"level\":\"fatal\"") and ct.contains("res://a.tscn") and ct.contains("\"release\":\"0.9\""), "crash dump sent with context")
	check(not ct.contains("bob") and t.sent[0]["url"] == "http://x.test/api/0/envelope/", "crash event scrubbed")
	check(not FileAccess.file_exists("user://watchtower/crashes/abc123.dmp"), "dump removed after send")

	quit(1 if failed > 0 else 0)
