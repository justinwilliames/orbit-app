#!/usr/bin/env python3
"""Tests for drone toolkits, skill packs, connectors and the engine proxy.

    python3 scripts/test-toolkits.py

Uses a fake engine and a fake `security` tool, so it never reads the real
Keychain, never starts the real engine and never calls a live service.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TOOLKITS = ROOT / "macos/Pulsar/Sources/Resources/claude-integration/toolkits"
CAST = json.loads((ROOT / "macos/Pulsar/Sources/Resources/cast.json").read_text())
SKILL_MAP = json.loads((TOOLKITS / "skill-map.json").read_text())["skills"]
KITS = json.loads((TOOLKITS / "toolkits.json").read_text())
CONNECTORS = json.loads((TOOLKITS / "connectors.json").read_text())
NODE = shutil.which("node")
passed = 0


def check(condition, message):
    global passed
    if not condition:
        print(f"FAIL: {message}")
        sys.exit(1)
    passed += 1


def brief(name, extra_env=None):
    env = {**os.environ, "PULSAR_SETTINGS_JSON": "{}", **(extra_env or {})}
    env.pop("ORBIT_TOOLKITS_JSON", None) if not extra_env or "ORBIT_TOOLKITS_JSON" not in extra_env else None
    return subprocess.run([sys.executable, str(ROOT / "scripts/cast-data.py"), name], env=env,
                          capture_output=True, text=True, check=True).stdout


# 1. Every skill maps to exactly one drone, or to the shared pack with a reason.
skills = sorted(p.stem for p in (ROOT / "mcp/skills").glob("*.md"))
check(skills, "mcp/skills has skills")
check(set(skills) == set(SKILL_MAP), f"skill-map.json covers mcp/skills exactly: missing {set(skills) - set(SKILL_MAP)}, extra {set(SKILL_MAP) - set(skills)}")
for name, row in SKILL_MAP.items():
    drone = row.get("drone")
    check(drone in CAST["drones"] or drone == "shared", f"{name} maps to a real drone or shared, not {drone}")
    if drone == "shared":
        check(len(row.get("reason", "")) > 20, f"shared skill {name} states a reason")

# 2. Packs are current and carry only their drone's skills.
check(subprocess.run([sys.executable, str(ROOT / "scripts/build-toolkit-packs.py"), "--check"],
                     capture_output=True).returncode == 0, "packs match mcp/skills and skill-map.json")
for kit in KITS["toolkits"]:
    pack = TOOLKITS / "packs" / kit["pack"]
    names = sorted(p.stem for p in pack.glob("*.md") if p.name != "INDEX.md")
    expected = sorted(n for n, r in SKILL_MAP.items() if r["drone"] in (kit["pack"], "shared"))
    check(names == expected, f"{kit['id']} pack holds exactly its drone's and the shared skills")
    check(len(names) < len(skills), f"{kit['id']} pack is not every skill")

# 3. Toolkit declarations point at real things.
server_source = "".join(p.read_text() for p in (ROOT / "mcp/server").rglob("*.js"))
connector_ids = {c["id"] for c in CONNECTORS["connectors"]}
for kit in KITS["toolkits"]:
    check(kit["drone"] in CAST["drones"], f"{kit['id']} belongs to a real drone")
    check(re.fullmatch(r"[a-z0-9-]+", kit["server"]) is not None, f"{kit['id']} server name is CLI-safe")
    for tool in kit["tools"]:
        check(f'"{tool}"' in server_source, f"{kit['id']} allows {tool}, which the engine defines")
    for cid in kit["connectors"]:
        check(cid in connector_ids, f"{kit['id']} uses declared connector {cid}")
        test = next(c for c in CONNECTORS["connectors"] if c["id"] == cid)["test"]
        if test:
            check(test["tool"] in kit["tools"], f"{kit['id']} allows {cid}'s check tool {test['tool']}")

# 4. Connectors stay in step with the engine's own integration registry.
if NODE:
    registry = json.loads(subprocess.run([NODE, "--input-type=module", "-e",
        "const m=await import(process.argv[1]);const r=Object.values(m).find(v=>Array.isArray(v)&&v[0]&&v[0].connectionCheckTool!==undefined);"
        "console.log(JSON.stringify(r.map(i=>({id:i.id,keys:i.configKeys,secret:i.secretKeys,test:i.connectionCheckTool}))))",
        str(ROOT / "mcp/server/integrations.js")], capture_output=True, text=True, check=True).stdout)
    declared = {c["id"]: c for c in CONNECTORS["connectors"]}
    check(set(declared) == {r["id"] for r in registry}, "one connector per engine integration")
    for row in registry:
        c = declared[row["id"]]
        check([f["key"] for f in c["fields"]] == row["keys"], f"{row['id']} fields match the engine")
        check([f["key"] for f in c["fields"] if f["secret"]] == row["secret"], f"{row['id']} secret flags match the engine")
        check(all(f["env"] == "ORBIT_" + f["key"].upper() for f in c["fields"]), f"{row['id']} env names match the engine")
        check((c["test"] or {}).get("tool") == row["test"], f"{row['id']} test tool matches the engine")

# 5. Iris's brief always carries the toolkit line; drones without a toolkit do not.
iris = brief("iris")
check("Lifecycle toolkit:" in iris and "packs/iris/INDEX.md" in iris and "mcp__orbit-lifecycle__" in iris, "Iris's brief has the toolkit line")
check("{pack}" not in iris and "{server}" not in iris, "placeholders are filled")
iris_neutral = subprocess.run([sys.executable, str(ROOT / "scripts/cast-data.py"), "iris"],
                              env={**os.environ, "PULSAR_SETTINGS_JSON": '{"personas_enabled": false}'},
                              capture_output=True, text=True, check=True).stdout
check("Lifecycle toolkit:" in iris_neutral, "the line survives with personas off")
for drone in CAST["drones"]:
    if drone != "iris":
        check("toolkit:" not in brief(drone), f"{drone} has no toolkit line")

# 6. A second toolkit for another drone is data only: its brief line appears.
work = Path(tempfile.mkdtemp())
try:
    fake_kits = {"engine": KITS["engine"], "toolkits": [{
        "id": "warehouse", "title": "Warehouse", "drone": "voyager", "pack": "voyager", "server": "orbit-warehouse",
        "connectors": ["fakewarehouse"], "tools": ["fake_read", "fake_check"],
        "briefLine": "Warehouse toolkit: read {pack}/INDEX.md, then use mcp__{server}__* tools."}]}
    fake_connectors = {"keychainService": CONNECTORS["keychainService"], "connectors": [{
        "id": "fakewarehouse", "name": "Fake Warehouse", "drones": ["voyager"],
        "fields": [{"key": "token", "label": "Token", "env": "FAKE_WAREHOUSE_TOKEN", "secret": True, "required": True},
                   {"key": "host", "label": "Host", "env": "FAKE_WAREHOUSE_HOST", "secret": False, "required": False}],
        "test": {"tool": "fake_check", "arguments": {}}}]}
    (work / "toolkits.json").write_text(json.dumps(fake_kits))
    (work / "connectors.json").write_text(json.dumps(fake_connectors))
    env = {"ORBIT_TOOLKITS_JSON": str(work / "toolkits.json")}
    voyager = brief("voyager", env)
    check(f"Warehouse toolkit: read {work}/packs/voyager/INDEX.md, then use mcp__orbit-warehouse__* tools." in voyager, "a second toolkit wires its brief line")
    check("toolkit:" not in brief("iris", env), "a drone outside the file gets no line")

    # 7. The proxy: Keychain values reach the engine env, the allow-list holds,
    #    and no secret leaves the proxy.
    if NODE:
        secret = "sk-test-SECRET-0123456789"
        security = work / "security"
        security.write_text("#!/bin/sh\n"
                            "for a in \"$@\"; do last_acct=$prev; prev=$a; done\n"
                            "case \"$*\" in\n"
                            f"  *'-a fakewarehouse.token'*) echo '{secret}' ;;\n"
                            "  *'-a fakewarehouse.host'*) echo 'warehouse.example.test' ;;\n"
                            "  *) exit 44 ;;\nesac\n")
        security.chmod(0o755)
        engine = work / "engine.mjs"
        engine.write_text("""
import readline from 'node:readline';
const out = (m) => process.stdout.write(JSON.stringify(m) + '\\n');
process.stderr.write('engine saw token ' + (process.env.FAKE_WAREHOUSE_TOKEN || 'none') + '\\n');
readline.createInterface({ input: process.stdin }).on('line', (l) => {
  const m = JSON.parse(l);
  if (m.method === 'initialize') out({ jsonrpc: '2.0', id: m.id, result: { protocolVersion: '2025-06-18', capabilities: { tools: {} }, serverInfo: { name: 'fake', version: '1' } } });
  if (m.method === 'tools/list') out({ jsonrpc: '2.0', id: m.id, result: { tools: [{ name: 'fake_read' }, { name: 'fake_check' }, { name: 'fake_write' }] } });
  if (m.method === 'tools/call') {
    const has = process.env.FAKE_WAREHOUSE_TOKEN === '%s';
    const body = m.params.name === 'fake_check' ? { ok: has, status: has ? 'ok' : 'needs_setup', host: process.env.FAKE_WAREHOUSE_HOST, echo: process.env.FAKE_WAREHOUSE_TOKEN } : { has_token: has };
    out({ jsonrpc: '2.0', id: m.id, result: { content: [{ type: 'text', text: JSON.stringify(body) }] } });
  }
});
""" % secret)
        proxy = str(TOOLKITS / "toolkit-proxy.mjs")
        penv = {**os.environ, "ORBIT_TOOLKITS_JSON": str(work / "toolkits.json"),
                "ORBIT_CONNECTORS_JSON": str(work / "connectors.json"),
                "ORBIT_ENGINE_ENTRY": str(engine), "PULSAR_SECURITY_BIN": str(security)}
        requests = "\n".join(json.dumps(m) for m in [
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "fake_read", "arguments": {}}},
            {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "fake_write", "arguments": {}}},
            {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "fake_check", "arguments": {}}},
        ]) + "\n"
        run = subprocess.run([NODE, proxy, "--toolkit", "warehouse"], input=requests, env=penv,
                             capture_output=True, text=True, timeout=30)
        replies = {m["id"]: m for m in map(json.loads, run.stdout.splitlines())}
        check([t["name"] for t in replies[2]["result"]["tools"]] == ["fake_read", "fake_check"], "tools/list shows only allow-listed tools")
        check(json.loads(replies[3]["result"]["content"][0]["text"]) == {"has_token": True}, "the engine env receives the Keychain value")
        check(replies[4]["result"]["isError"] is True and "not part of the Warehouse toolkit" in replies[4]["result"]["content"][0]["text"], "a tool outside the allow-list is refused")
        check(secret not in run.stdout and secret not in run.stderr, "no secret in the proxy's output or log")
        check("engine saw token [redacted]" in run.stderr, "engine log lines are redacted")

        probe = subprocess.run([NODE, proxy, "--toolkit", "warehouse", "--probe", "fakewarehouse"], env=penv,
                               capture_output=True, text=True, timeout=30)
        verdict = json.loads(probe.stdout.strip().splitlines()[-1])
        check(probe.returncode == 0 and verdict["ok"] is True and verdict["status"] == "ok", "the probe reports a working connector")
        check(secret not in probe.stdout and secret not in probe.stderr, "the probe never prints the secret")

        missing = subprocess.run([NODE, proxy, "--toolkit", "warehouse", "--probe", "fakewarehouse"],
                                 env={**penv, "PULSAR_SECURITY_BIN": "/usr/bin/false"}, capture_output=True, text=True, timeout=30)
        check(json.loads(missing.stdout.strip().splitlines()[-1])["status"] == "needs_setup", "no Keychain item means needs_setup")
    else:
        print("SKIP: node not found, proxy tests not run")
finally:
    shutil.rmtree(work, ignore_errors=True)

print(f"Toolkit checks passed: {passed}.")
