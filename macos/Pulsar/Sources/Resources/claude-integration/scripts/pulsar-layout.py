"""Read and change the Orbit window's layout through the local daemon.

The CLI (`pulsar-layout get | apply JSON | preset NAME | save NAME`) and the
layout tools on the pulsar_permissions MCP server share this module, so a
prompt like "put Slack on the left" becomes the same POST /layout either way.
"""
import json
import os
from pathlib import Path
import re
import sys
import urllib.error
import urllib.request

ACTION_HELP = (
    'Actions run in order and apply all or nothing. Modules: cast (Agents), missions, chat (Pulsar), '
    'map (Live map), systemHealth (System Health), slack. Columns count from 0 at the left. '
    'Ops: {"op":"move","module":"slack","to":{"column":0,"index":0}} (index optional, end of column if left out; '
    '{"newColumnAt":0} opens a new column at the left edge); '
    '{"op":"resize","module":"map","width":0.5} (fraction of the window, 0.1 to 0.8; or "widthBy":0.1 to grow by a step; '
    '"height":0.6 is the share of its column, 0.1 to 0.9); '
    '{"op":"show"|"hide"|"collapse"|"expand","module":"slack"}; '
    '{"op":"preset","name":"Map focus"} (a built-in or saved view, first); {"op":"reset"}; '
    '{"op":"save_view","name":"Focus"} (last).'
)

TOOLS = [
    {"name": "layout_get",
     "description": "Read the Orbit window layout: the current view, the columns left to right with their widths, "
                    "and for each module whether it is shown or collapsed, its column and index, width, height share "
                    "and limits. Call this before changing the layout.",
     "inputSchema": {"type": "object", "properties": {}}},
    {"name": "layout_apply",
     "description": "Change the Orbit window layout: move, resize, show, hide, collapse or expand modules, "
                    "optionally after switching view and before saving. Example: 'put Slack on the left and make the "
                    "live map bigger' is [{\"op\":\"move\",\"module\":\"slack\",\"to\":{\"column\":0}}, "
                    "{\"op\":\"resize\",\"module\":\"map\",\"widthBy\":0.1}]. " + ACTION_HELP,
     "inputSchema": {"type": "object", "properties": {"actions": {"type": "array", "items": {"type": "object"}}},
                     "required": ["actions"]}},
    {"name": "layout_preset",
     "description": "Switch the Orbit window to a view by name: a built-in one (Default, Comms, Map focus) "
                    "or one the user saved. 'Switch to the focus preset' means Map focus unless a saved view matches better.",
     "inputSchema": {"type": "object", "properties": {"name": {"type": "string"}}, "required": ["name"]}},
    {"name": "layout_save_view",
     "description": "Save the current Orbit window layout as a named view, replacing a saved view of the same name. "
                    "Built-in view names are refused.",
     "inputSchema": {"type": "object", "properties": {"name": {"type": "string"}}, "required": ["name"]}},
]


def endpoint():
    port = os.environ.get("SPEAK_PORT", "7865")
    url = f"http://127.0.0.1:{port}/layout"
    if not re.fullmatch(r"http://127\.0\.0\.1:\d+/layout", url):
        raise ValueError("Invalid daemon endpoint")
    return url


def request(body=None):
    """GET /layout when body is None, else POST it. Returns (status, parsed JSON)."""
    token = (Path.home() / ".pulsar/daemon-token").read_text().strip()
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(endpoint(), data=data, method="GET" if body is None else "POST",
                                 headers={"Content-Type": "application/json", "X-Pulsar-Token": token})
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with opener.open(req, timeout=15) as response:
            return response.status, json.load(response)
    except urllib.error.HTTPError as error:
        try:
            return error.code, json.load(error)
        except ValueError:
            return error.code, {"ok": False, "error": f"HTTP {error.code}"}


def call_tool(name, arguments):
    """Runs one MCP layout tool. Returns (is_error, JSON-able result)."""
    arguments = arguments or {}
    if name == "layout_get":
        status, answer = request()
    elif name == "layout_apply":
        actions = arguments.get("actions")
        if not isinstance(actions, list):
            return True, {"ok": False, "error": "actions must be a list"}
        status, answer = request({"actions": actions})
    elif name == "layout_preset":
        status, answer = request({"actions": [{"op": "preset", "name": arguments.get("name", "")}]})
    elif name == "layout_save_view":
        status, answer = request({"actions": [{"op": "save_view", "name": arguments.get("name", "")}]})
    else:
        raise ValueError("Unknown tool")
    return status != 200, answer


USAGE = """usage: pulsar-layout get
       pulsar-layout apply '<actions JSON list or {"actions": [...]}>'
       pulsar-layout preset NAME
       pulsar-layout save NAME
"""


def main(argv):
    if not argv or argv[0] in ("-h", "--help"):
        sys.stdout.write(USAGE + "\n" + ACTION_HELP + "\n")
        return 0 if argv else 2
    command, rest = argv[0], argv[1:]
    try:
        if command == "get" and not rest:
            failed, answer = call_tool("layout_get", {})
        elif command == "apply" and len(rest) == 1:
            parsed = json.loads(rest[0])
            actions = parsed.get("actions") if isinstance(parsed, dict) and "actions" in parsed else parsed
            if isinstance(actions, dict):
                actions = [actions]
            failed, answer = call_tool("layout_apply", {"actions": actions})
        elif command == "preset" and rest:
            failed, answer = call_tool("layout_preset", {"name": " ".join(rest)})
        elif command == "save" and rest:
            failed, answer = call_tool("layout_save_view", {"name": " ".join(rest)})
        else:
            sys.stderr.write(USAGE)
            return 2
    except (OSError, ValueError) as error:
        sys.stderr.write(f"pulsar-layout: {error}\n")
        return 1
    print(json.dumps(answer, indent=2, sort_keys=True))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
