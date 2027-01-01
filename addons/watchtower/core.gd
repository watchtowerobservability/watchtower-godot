class_name WatchtowerCore
extends RefCounted
## Engine-free helpers (no scene tree), unit-tested headless.

const SDK_VERSION := "0.2.0"

static var _res: Dictionary = {}

static func mask_key(key: String) -> String:
	if key.is_empty():
		return ""
	return "****" if key.length() <= 8 else key.substr(0, 4) + "****"


static func _re(pattern: String) -> RegEx:
	if not _res.has(pattern):
		var re := RegEx.new()
		re.compile(pattern)
		_res[pattern] = re
	return _res[pattern]


## Secrets, URL query strings, home directories (-> ~) and email addresses out of any text.
static func scrub(s: String) -> String:
	s = _re("(?i)(bearer\\s+[A-Za-z0-9._~+/=-]+|wt[pi]_[A-Za-z0-9_]+)").sub(s, "[redacted]", true)
	s = _re("(https?://[^\\s?#\"']+)\\?[^\\s#\"']*").sub(s, "$1", true)
	s = _re("(?<![\\w.])(?:[A-Za-z]:[/\\\\]|/)(?:Users|home)[/\\\\][^/\\\\\\s\"']+").sub(s, "~", true)
	for env in ["HOME", "USERPROFILE"]:
		var h := OS.get_environment(env)
		if h.length() > 3:
			s = s.replace(h, "~")
	return _re("[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\\.[A-Za-z0-9-]+)+").sub(s, "[email]", true)


## "https://api.x/v1/users/123/posts?token=1" -> "/v1/users/:id/posts" (no host, no query).
static func path_pattern(url: String) -> String:
	var p := url
	var i := p.find("://")
	if i >= 0:
		p = p.substr(i + 3)
		var slash := p.find("/")
		p = "/" if slash < 0 else p.substr(slash)
	p = p.split("?")[0].split("#")[0]
	var out := PackedStringArray()
	for seg in p.split("/"):
		var idlike: bool = not seg.is_empty() and (seg.is_valid_int() or (seg.length() >= 8 and seg.replace("-", "").is_valid_hex_number()))
		out.append(":id" if idlike else seg)
	return "/".join(out)


static func make_crumb(cat: String, msg: String, level := "info") -> Dictionary:
	return {"ts": int(Time.get_unix_time_from_system()), "cat": cat, "msg": scrub(msg), "level": level}


static func parse_traceparent(tp: String) -> Dictionary:
	var p := tp.split("-")
	if p.size() < 4 or p[1].length() != 32 or p[2].length() != 16:
		return {}
	if not (p[1] + p[2]).is_valid_hex_number():
		return {}
	return {"trace_id": p[1].to_lower(), "span_id": p[2].to_lower()}


static func severity_text(n: int) -> String:
	if n >= 21:
		return "FATAL"
	if n >= 17:
		return "ERROR"
	if n >= 13:
		return "WARN"
	return "INFO" if n >= 9 else "DEBUG"


static func make_record(o: Dictionary, severity: int, body: String, attrs: Dictionary, trace: Dictionary = {}) -> Dictionary:
	var a := {}
	for k in attrs:
		# the gateway stamps tenant identity; wt.* from clients is never accepted
		if not str(k).begins_with("wt."):
			a[str(k)] = scrub(str(attrs[k]))
	var r := {
		"time_ns": int(Time.get_unix_time_from_system() * 1000000000.0),
		"severity": severity,
		"body": scrub(body),
		"attrs": a,
	}
	if not trace.is_empty():
		r["trace_id"] = trace["trace_id"]
		r["span_id"] = trace["span_id"]
	return r


static func _kv(k: String, v: String) -> Dictionary:
	return {"key": k, "value": {"stringValue": v}}


## OTLP/HTTP JSON logs body.
static func build_otlp(o: Dictionary, records: Array) -> String:
	var res := [
		_kv("service.name", o.get("service", "godot-game")),
		_kv("deployment.environment.name", o.get("environment", "production")),
		_kv("telemetry.sdk.name", "watchtower-godot"),
		_kv("telemetry.sdk.language", "gdscript"),
		_kv("telemetry.sdk.version", SDK_VERSION),
	]
	if not str(o.get("release", "")).is_empty():
		res.append(_kv("service.version", o["release"]))
	var extra: Dictionary = o.get("resource", {})
	for k in extra:
		res.append(_kv(str(k), str(extra[k])))
	var recs := []
	for r in records:
		var attrs := []
		for k in r["attrs"]:
			attrs.append(_kv(k, r["attrs"][k]))
		var rec := {
			"timeUnixNano": str(r["time_ns"]),
			"severityNumber": r["severity"],
			"severityText": severity_text(r["severity"]),
			"body": {"stringValue": r["body"]},
			"attributes": attrs,
		}
		if r.has("trace_id"):
			rec["traceId"] = r["trace_id"]
			rec["spanId"] = r["span_id"]
		recs.append(rec)
	return JSON.stringify({"resourceLogs": [{
		"resource": {"attributes": res},
		"scopeLogs": [{"scope": {"name": "watchtower-godot", "version": SDK_VERSION}, "logRecords": recs}],
	}]})


## Bounded queue: drops the oldest when full.
static func push_bounded(q: Array, r: Dictionary, max_len: int) -> void:
	q.append(r)
	while q.size() > max_len:
		q.pop_front()


## Sentry-shaped fatal event for a minidump left by the previous run. `prev` is that run's saved
## session (breadcrumbs, user, context); `rec` is the record after before_send.
static func make_crash_event(o: Dictionary, prev: Dictionary, rec: Dictionary, event_id: String) -> Dictionary:
	var tags := {"service.name": o.get("service", "godot-game")}
	for k in rec["attrs"]:
		tags[k] = rec["attrs"][k]
	var crumbs := []
	for c in prev.get("crumbs", []):
		crumbs.append({"timestamp": c["ts"], "category": c["cat"], "message": c["msg"], "level": c["level"]})
	var ev := {
		"event_id": event_id,
		"timestamp": int(Time.get_unix_time_from_system()),
		"platform": "native",
		"level": "fatal",
		"sdk": {"name": "watchtower.godot", "version": SDK_VERSION},
		"release": prev.get("release", o.get("release", "")),
		"environment": prev.get("environment", o.get("environment", "production")),
		"tags": tags,
		"contexts": {
			"os": {"name": prev.get("os", "")},
			"runtime": {"name": "Godot", "version": prev.get("godot", "")},
			"device": {"family": prev.get("device", "")},
		},
		"logentry": {"formatted": rec["body"]},
		"breadcrumbs": {"values": crumbs},
	}
	if prev.has("user") and not str(prev["user"]).is_empty():
		ev["user"] = {"id": prev["user"]}
	return ev


## Sentry envelope: the event plus the minidump as an `event.minidump` attachment.
static func build_crash_envelope(event: Dictionary, dump: PackedByteArray) -> PackedByteArray:
	var ev := JSON.stringify(event).to_utf8_buffer()
	var b := PackedByteArray()
	b.append_array(('{"event_id":"%s"}\n{"type":"event","length":%d}\n' % [event["event_id"], ev.size()]).to_utf8_buffer())
	b.append_array(ev)
	b.append_array(('\n{"type":"attachment","length":%d,"attachment_type":"event.minidump","filename":"upload_file_minidump.dmp"}\n' % dump.size()).to_utf8_buffer())
	b.append_array(dump)
	b.append(10)
	return b


static func new_id() -> String:
	var c := Crypto.new().generate_random_bytes(16)
	return c.hex_encode()
