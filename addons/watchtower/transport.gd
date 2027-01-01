class_name WatchtowerMemoryTransport
extends RefCounted
## Test transport: pass `memory.send` as the `transport` option and nothing touches the network.
## Every request is kept in `sent` as {url, headers, body (PackedByteArray), text}.

var sent: Array = []
var status := 200


func send(url: String, headers: PackedStringArray, body: PackedByteArray) -> int:
	sent.append({"url": url, "headers": headers, "body": body, "text": body.get_string_from_utf8()})
	return status
