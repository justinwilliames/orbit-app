"""Pulsar permission MCP server, newline-delimited JSON-RPC over stdio."""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import re
import sys
import threading
import urllib.request


def deny(message):
    return {"behavior": "deny", "message": message}


def approve(arguments, context):
    # CLI calls the tool with {tool_name, input}. Session and cwd are supplied
    # by the host process's config, never by a model's tool arguments.
    body = dict(session=context.session, name=context.name, cwd=context.cwd,
                tool_name=arguments["tool_name"], input=arguments["input"])
    endpoint = os.environ.get("PULSAR_PERMISSION_URL", "http://127.0.0.1:7865/permissions/request")
    if not re.fullmatch(r"http://127\.0\.0\.1:\d+/permissions/request", endpoint):
        return deny("Invalid daemon endpoint")
    try:
        token = (Path.home() / ".pulsar/daemon-token").read_text().strip()
        request = urllib.request.Request(endpoint, data=json.dumps(body).encode(),
            headers={"Content-Type": "application/json", "X-Pulsar-Token": token})
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        with opener.open(request, timeout=600) as response:
            answer = json.load(response)
        if not isinstance(answer, dict):
            return deny("Invalid permission response")
        if answer.get("behavior") == "allow" and answer.get("updatedInput") == arguments["input"]:
            return {"behavior": "allow", "updatedInput": arguments["input"]}
        return deny(answer.get("message", "Permission denied"))
    except (OSError, ValueError, KeyError):
        return deny("Permission service unavailable or request timed out")


def layout_module():
    """The layout tools, only for the Pulsar seat: its MCP config sets PULSAR_LAYOUT_TOOLS=1.
    Spawned sessions share this server without them. A missing pulsar-layout.py drops the tools."""
    if os.environ.get("PULSAR_LAYOUT_TOOLS") != "1":
        return None
    path = Path(__file__).resolve().with_name("pulsar-layout.py")
    try:
        spec = importlib.util.spec_from_file_location("pulsar_layout", path)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module
    except (OSError, ImportError, AttributeError, SyntaxError):
        return None


def serve(context):
    layout = layout_module()
    layout_names = {tool["name"] for tool in layout.TOOLS} if layout else set()
    lock = threading.Lock()
    def send(value):
        with lock:
            print(json.dumps(value, separators=(",", ":")), flush=True)
    def call(message):
        try:
            params = message.get("params", {})
            if params.get("name") in layout_names:
                try:
                    failed, answer = layout.call_tool(params["name"], params.get("arguments") or {})
                except (OSError, ValueError) as error:
                    failed, answer = True, {"ok": False, "error": f"Orbit is not reachable: {error}"}
                send(dict(jsonrpc="2.0", id=message["id"], result={"isError": failed, "content": [
                    {"type": "text", "text": json.dumps(answer, sort_keys=True)}]}))
                return
            if params.get("name") != "approve":
                raise ValueError("Unknown tool")
            answer = approve(params["arguments"], context)
            # The CLI parses the first MCP text content block as its permission
            # response, not structuredContent and not a control_response envelope.
            send(dict(jsonrpc="2.0", id=message["id"], result={"content": [
                {"type": "text", "text": json.dumps(answer)}]}))
        except (KeyError, TypeError, ValueError):
            send(dict(jsonrpc="2.0", id=message.get("id"), error={"code": -32602, "message": "Invalid tool request"}))
    workers = []
    for line in sys.stdin:
        try:
            message = json.loads(line)
            method = message.get("method")
            if "id" not in message:
                continue
            if method == "initialize":
                result = {"protocolVersion": message.get("params", {}).get("protocolVersion", "2024-11-05"),
                          "capabilities": {"tools": {}}, "serverInfo": {"name": "pulsar_permissions", "version": "1.0"}}
            elif method == "tools/list":
                result = {"tools": [{"name": "approve", "description": "Ask the user in Pulsar for this exact permission.",
                    "inputSchema": {"type": "object", "properties": {"tool_name": {"type": "string"}, "input": {"type": "object"}},
                                    "required": ["tool_name", "input"]}}] + (layout.TOOLS if layout else [])}
            elif method == "ping":
                result = {}
            elif method == "tools/call":
                worker = threading.Thread(target=call, args=(message,))
                worker.start(); workers.append(worker)
                continue
            else:
                send(dict(jsonrpc="2.0", id=message["id"], error={"code": -32601, "message": "Method not found"}))
                continue
            send(dict(jsonrpc="2.0", id=message["id"], result=result))
        except (ValueError, TypeError):
            send(dict(jsonrpc="2.0", id=None, error={"code": -32700, "message": "Parse error"}))
    for worker in workers:
        worker.join()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--session", required=True)
    parser.add_argument("--name", default="Claude session")
    parser.add_argument("--cwd", required=True)
    serve(parser.parse_args())
