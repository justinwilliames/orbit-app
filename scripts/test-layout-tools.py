#!/usr/bin/env python3
"""The seat's layout tools: pulsar-permissions offers them only with PULSAR_LAYOUT_TOOLS=1,
and they and the pulsar-layout CLI send the token and pass errors back. Uses a fake daemon
on a free port and a throwaway HOME, never the running app."""
import http.server
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading

SCRIPTS = Path(__file__).resolve().parent
TOKEN = "test-token"
seen = []


class Daemon(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def answer(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        seen.append(("GET", self.path, self.headers.get("X-Pulsar-Token"), None))
        self.answer(200, {"view": {"name": "Default"}, "columns": []})

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        seen.append(("POST", self.path, self.headers.get("X-Pulsar-Token"), body))
        op = body["actions"][0]
        if op.get("width", 0) > 0.8:
            self.answer(422, {"ok": False, "error": "Width 0.90 for Live map is outside 0.10 to 0.80", "action": 0})
        else:
            self.answer(200, {"ok": True})


def rpc(env, *messages):
    lines = "".join(json.dumps(m) + "\n" for m in messages)
    out = subprocess.run([sys.executable, str(SCRIPTS / "pulsar-permissions.py"), "--session", "s", "--cwd", "/tmp"],
                         input=lines, capture_output=True, text=True, env=env, timeout=30)
    return {m["id"]: m for m in map(json.loads, out.stdout.splitlines())}


def main():
    server = http.server.HTTPServer(("127.0.0.1", 0), Daemon)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    home = tempfile.mkdtemp()
    (Path(home) / ".pulsar").mkdir()
    (Path(home) / ".pulsar/daemon-token").write_text(TOKEN + "\n")
    env = dict(os.environ, HOME=home, SPEAK_PORT=str(server.server_port))

    listed = rpc(env, {"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
    assert [t["name"] for t in listed[1]["result"]["tools"]] == ["approve"], "no layout tools without the switch"

    env["PULSAR_LAYOUT_TOOLS"] = "1"
    replies = rpc(env,
                  {"jsonrpc": "2.0", "id": 1, "method": "tools/list"},
                  {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "layout_get", "arguments": {}}},
                  {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "layout_apply", "arguments": {
                      "actions": [{"op": "move", "module": "slack", "to": {"column": 0}}]}}},
                  {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "layout_apply", "arguments": {
                      "actions": [{"op": "resize", "module": "map", "width": 0.9}]}}},
                  {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "layout_preset", "arguments": {"name": "Map focus"}}},
                  {"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {"name": "layout_save_view", "arguments": {"name": "Focus"}}},
                  {"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": "layout_apply", "arguments": {"actions": "x"}}})
    names = [t["name"] for t in replies[1]["result"]["tools"]]
    assert names == ["approve", "layout_get", "layout_apply", "layout_preset", "layout_save_view"], names
    assert all(t["description"] and t["inputSchema"]["type"] == "object" for t in replies[1]["result"]["tools"])
    assert replies[2]["result"]["isError"] is False
    assert json.loads(replies[2]["result"]["content"][0]["text"])["view"]["name"] == "Default"
    assert replies[3]["result"]["isError"] is False
    refused = replies[4]["result"]
    assert refused["isError"] is True and "0.80" in json.loads(refused["content"][0]["text"])["error"], refused
    assert replies[7]["result"]["isError"] is True
    posts = [body for method, _, _, body in seen if method == "POST"]
    # Tool calls run on their own threads, so the daemon may see them in any order.
    assert {"actions": [{"op": "preset", "name": "Map focus"}]} in posts, posts
    assert {"actions": [{"op": "save_view", "name": "Focus"}]} in posts, posts
    assert len(posts) == 4, posts
    assert all(path == "/layout" and token == TOKEN for _, path, token, _ in seen), seen

    # The CLI: exit 0 on success, 1 with the daemon's error on a refusal.
    cli = [str(SCRIPTS / "pulsar-layout")]
    ok = subprocess.run(cli + ["apply", '[{"op":"hide","module":"slack"}]'], capture_output=True, text=True, env=env, timeout=30)
    assert ok.returncode == 0 and json.loads(ok.stdout)["ok"] is True, ok
    bad = subprocess.run(cli + ["apply", '{"op":"resize","module":"map","width":0.9}'], capture_output=True, text=True, env=env, timeout=30)
    assert bad.returncode == 1 and "0.80" in bad.stdout, bad
    usage = subprocess.run(cli + ["nope"], capture_output=True, text=True, env=env, timeout=30)
    assert usage.returncode == 2
    server.shutdown()
    print("layout tools: ok")


if __name__ == "__main__":
    main()
