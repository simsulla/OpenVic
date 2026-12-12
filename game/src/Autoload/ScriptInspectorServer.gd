extends Node
## Loopback-only, token-gated HTTP bridge to the simulation script inspector.
##
## The simulation library owns the inspector (ScriptInspector); this autoload is the host
## transport. It binds to 127.0.0.1 only, rejects requests whose path does not carry the
## per-session token, and forwards command lines to GameSingleton.handle_script_inspector_command.
##
## Endpoints:
## - GET  /<token>/         -> the self-served debugger page
## - POST /<token>/command  -> body is one command line; returns the inspector's reply
##
## When the build does not include the inspector (OPENVIC_SCRIPTING_QUICKJS off) it disables itself.

const LOOPBACK_HOST := "127.0.0.1"
const DEBUGGER_PORT := 8181
const MAX_REQUEST_BYTES := 16384

const DEBUGGER_PAGE := """<!doctype html>
<html><head><meta charset="utf-8"><title>OpenVic script inspector</title>
<style>
body{font-family:monospace;margin:1rem;background:#111;color:#ddd}
textarea{width:100%;height:6rem;background:#000;color:#0f0}
#out{white-space:pre-wrap;border:1px solid #333;padding:.5rem;min-height:6rem}
button,input{margin:.2rem}
</style></head><body>
<h1>OpenVic script inspector</h1>
<div>
<button onclick="send('status')">status</button>
<button onclick="send('trace on')">trace on</button>
<button onclick="send('trace off')">trace off</button>
<button onclick="send('break')">break</button>
<button onclick="send('scripts')">list scripts</button>
<input id="budget" value="1000" size="6">
<button onclick="send('budget '+document.getElementById('budget').value)">set budget</button>
</div>
<textarea id="cmd">status</textarea>
<button onclick="send(document.getElementById('cmd').value)">send</button>
<div id="out">connecting...</div>
<script>
let endpoint = location.pathname;
if (!endpoint.endsWith('/')) endpoint += '/';
endpoint += 'command';
async function send(line){
  try {
    const response = await fetch(endpoint, {method:'POST', body: line});
    document.getElementById('out').textContent = await response.text();
  } catch (error) {
    document.getElementById('out').textContent = 'error: ' + error;
  }
}
send('status');
</script>
</body></html>
"""

var _server: TCPServer
var _token := ""
var _clients := {}  # StreamPeerTCP -> PackedByteArray (pending request bytes)

func _ready() -> void:
	if not GameSingleton.has_method(&"is_script_inspector_available"):
		set_process(false)
		return
	_server = TCPServer.new()
	var error := _server.listen(DEBUGGER_PORT, LOOPBACK_HOST)
	if error != OK:
		push_warning("ScriptInspectorServer: failed to listen on %s:%d (%s)." % [LOOPBACK_HOST, DEBUGGER_PORT, error_string(error)])
		_server = null
		set_process(false)

func _exit_tree() -> void:
	for peer in _clients.keys():
		peer.disconnect_from_host()
	_clients.clear()
	if _server != null:
		_server.stop()
		_server = null

func _process(_delta: float) -> void:
	if _server == null:
		return
	if _token.is_empty() and GameSingleton.is_game_instance_setup():
		_token = str(GameSingleton.call(&"get_script_inspector_token"))
		if not _token.is_empty():
			print("ScriptInspectorServer: debugger at http://%s:%d/%s/" % [LOOPBACK_HOST, DEBUGGER_PORT, _token])
	while _server.is_connection_available():
		var peer := _server.take_connection()
		if peer != null:
			_clients[peer] = PackedByteArray()
	for peer in _clients.keys():
		_poll_client(peer)

func _poll_client(peer: StreamPeerTCP) -> void:
	peer.poll()
	if peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		peer.disconnect_from_host()
		_clients.erase(peer)
		return
	var available := peer.get_available_bytes()
	if available <= 0:
		return
	var chunk := peer.get_data(available)
	if chunk[0] != OK:
		_clients.erase(peer)
		peer.disconnect_from_host()
		return
	var buffer: PackedByteArray = _clients[peer]
	buffer.append_array(chunk[1])
	if buffer.size() > MAX_REQUEST_BYTES:
		_respond(peer, 413, "Payload Too Large", "text/plain", "request too large")
		_clients.erase(peer)
		return
	var request := _try_parse(buffer)
	if request.is_empty():
		_clients[peer] = buffer
		return
	_handle(peer, request)
	_clients.erase(peer)

func _try_parse(buffer: PackedByteArray) -> Dictionary:
	var text := buffer.get_string_from_utf8()
	var header_end := text.find("\r\n\r\n")
	if header_end == -1:
		return {}
	var head := text.substr(0, header_end)
	var body := text.substr(header_end + 4)
	var lines := head.split("\r\n")
	if lines.is_empty():
		return {}
	var request_line := lines[0].split(" ")
	if request_line.size() < 2:
		return {}
	var content_length := 0
	for index in range(1, lines.size()):
		var header := lines[index]
		var colon := header.find(":")
		if colon == -1:
			continue
		var name := header.substr(0, colon).strip_edges().to_lower()
		var value := header.substr(colon + 1).strip_edges()
		if name == "content-length":
			content_length = int(value)
		elif name == "host" and not _is_loopback_host(value):
			return {"error": 421, "reason": "Misdirected Request"}
	if body.length() < content_length:
		return {}
	if body.length() > content_length:
		body = body.substr(0, content_length)
	return {"method": request_line[0], "path": request_line[1], "body": body}

func _is_loopback_host(host_value: String) -> bool:
	var host := host_value.to_lower()
	var port_suffix := ":%d" % DEBUGGER_PORT
	if not host.ends_with(port_suffix):
		return host == LOOPBACK_HOST or host == "localhost"
	var name := host.substr(0, host.length() - port_suffix.length())
	return name == LOOPBACK_HOST or name == "localhost"

func _handle(peer: StreamPeerTCP, request: Dictionary) -> void:
	if request.has("error"):
		_respond(peer, request["error"], request["reason"], "text/plain", request["reason"])
		return
	if _token.is_empty():
		_respond(peer, 503, "Service Unavailable", "text/plain", "no game instance")
		return
	var prefix := "/" + _token + "/"
	var path: String = request["path"]
	if not path.begins_with(prefix):
		_respond(peer, 403, "Forbidden", "text/plain", "forbidden")
		return
	var rest := path.substr(prefix.length())
	var method: String = request["method"]
	if method == "GET" and (rest.is_empty() or rest == "index.html"):
		_respond(peer, 200, "OK", "text/html; charset=utf-8", DEBUGGER_PAGE)
		return
	if method == "POST" and rest == "command":
		GameSingleton.call(&"handle_script_inspector_command", "auth " + _token)
		var response: String = str(GameSingleton.call(&"handle_script_inspector_command", request["body"]))
		_respond(peer, 200, "OK", "text/plain; charset=utf-8", response)
		return
	_respond(peer, 404, "Not Found", "text/plain", "not found")

func _respond(peer: StreamPeerTCP, status: int, reason: String, content_type: String, body: String) -> void:
	var body_bytes := body.to_utf8_buffer()
	var head := "HTTP/1.1 %d %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % [status, reason, content_type, body_bytes.size()]
	var payload := head.to_utf8_buffer()
	payload.append_array(body_bytes)
	peer.put_data(payload)
	peer.disconnect_from_host()

