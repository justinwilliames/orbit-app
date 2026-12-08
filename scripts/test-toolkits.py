#!/usr/bin/env python3
"""Tests for drone toolkits, skill packs, connectors and the engine proxy.

    python3 scripts/test-toolkits.py

Uses a fake engine and a fake `security` tool, so it never reads the real
Keychain, never starts the real engine and never calls a live service.
"""
import hashlib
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
SKILL_DOC = json.loads((TOOLKITS / "skill-map.json").read_text())
SKILL_MAP = SKILL_DOC["skills"]
PUBLIC_MAP = SKILL_DOC.get("publicSkills", {})
ALL_MAP = {**SKILL_MAP, **PUBLIC_MAP}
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

# 1b. Every vendored public skill maps to exactly one real drone, and comes from skills-public.
public = sorted(p.parent.name for p in (ROOT / "skills-public").glob("*/SKILL.md"))
check(public, "skills-public has skills")
check(set(public) == set(PUBLIC_MAP), f"publicSkills covers skills-public exactly: missing {set(public) - set(PUBLIC_MAP)}, extra {set(PUBLIC_MAP) - set(public)}")
check(not set(public) & set(skills), "no skill is both an engine skill and a public skill")
check((ROOT / "skills-public/SOURCE.md").is_file() and (ROOT / "skills-public/LICENSE").is_file(), "skills-public names its source and keeps its licence")
for name, row in PUBLIC_MAP.items():
    check(row.get("drone") in CAST["drones"], f"public skill {name} has one real home drone, not {row.get('drone')}")

# 2. Packs are current and carry only their drone's skills.
check(subprocess.run([sys.executable, str(ROOT / "scripts/build-toolkit-packs.py"), "--check"],
                     capture_output=True).returncode == 0, "packs match mcp/skills and skill-map.json")
for kit in KITS["toolkits"]:
    pack = TOOLKITS / "packs" / kit["pack"]
    names = sorted(p.stem for p in pack.glob("*.md") if p.name != "INDEX.md")
    expected = sorted(n for n, r in ALL_MAP.items() if r["drone"] in (kit["pack"], "shared"))
    check(names == expected, f"{kit['id']} pack holds exactly its drone's and the shared skills")
    check(len(names) < len(ALL_MAP), f"{kit['id']} pack is not every skill")
    index = (pack / "INDEX.md").read_text()
    for n in names:
        source = "public" if n in PUBLIC_MAP else "engine"
        check(f"- `{n}.md` ({source}):" in index, f"{kit['id']} INDEX.md names {n}'s source as {source}")

# 3. Toolkit declarations point at real things.
server_source = "".join(p.read_text() for p in (ROOT / "mcp/server").rglob("*.js"))
connector_ids = {c["id"] for c in CONNECTORS["connectors"]}
for kit in KITS["toolkits"]:
    check(kit["drone"] in CAST["drones"], f"{kit['id']} belongs to a real drone")
    check(re.fullmatch(r"[a-z0-9-]+", kit["server"]) is not None, f"{kit['id']} server name is CLI-safe")
    check(len(kit["tools"]) <= 60, f"{kit['id']} allow-list stays short")
    for tool in kit["tools"]:
        check(f'"{tool}"' in server_source, f"{kit['id']} allows {tool}, which the engine defines")
    for cid in kit["connectors"]:
        check(cid in connector_ids, f"{kit['id']} uses declared connector {cid}")
        test = next(c for c in CONNECTORS["connectors"] if c["id"] == cid)["test"]
        if test:
            check(test["tool"] in kit["tools"], f"{kit['id']} allows {cid}'s check tool {test['tool']}")

kit_by_id = {k["id"]: k for k in KITS["toolkits"]}
check({"lifecycle", "copy", "product", "orchestration"} <= set(kit_by_id), "the four version-one toolkits are declared")
for kid in ("product", "orchestration"):
    check(kit_by_id[kid]["tools"] == [] and kit_by_id[kid]["connectors"] == [], f"{kid} lists no tools and no connectors")
    check("mcp__" not in kit_by_id[kid]["briefLine"], f"{kid}'s brief line names no tools")
copy_kit = kit_by_id["copy"]
check(copy_kit["connectors"] == [] and 0 < len(copy_kit["tools"]) <= 25, "copy needs no connectors and allows at most 25 tools")
check({"orbit_score_subject_line", "orbit_score_preheader", "orbit_check_push_copy", "orbit_check_copy_readiness"} <= set(copy_kit["tools"]), "copy allows the copy scoring tools")
for kit in KITS["toolkits"]:
    check("Orbit MCP" not in json.dumps(kit), f"{kit['id']} never says Orbit MCP")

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

# 5. Iris, Echo, Vector and Pulsar always carry their toolkit line; the other drones do not.
iris = brief("iris")
check("Lifecycle toolkit:" in iris and "packs/iris/INDEX.md" in iris and "mcp__orbit-lifecycle__" in iris, "Iris's brief has the toolkit line")
check("{pack}" not in iris and "{server}" not in iris, "placeholders are filled")
echo = brief("echo")
check("Copy toolkit:" in echo and "packs/echo/INDEX.md" in echo and "mcp__orbit-copy__" in echo, "Echo's brief has the toolkit line")
vector = brief("vector")
check("Product toolkit:" in vector and "packs/vector/INDEX.md" in vector and "mcp__" not in vector, "Vector's brief has the toolkit line and no tools")
pulsar = brief("pulsar")
check("Orchestration toolkit:" in pulsar and "packs/pulsar/INDEX.md" in pulsar and "mcp__" not in pulsar, "Pulsar's brief has the toolkit line and no tools")
for line_brief in (echo, vector, pulsar):
    check("{pack}" not in line_brief and "{server}" not in line_brief, "placeholders are filled")
iris_neutral = subprocess.run([sys.executable, str(ROOT / "scripts/cast-data.py"), "iris"],
                              env={**os.environ, "PULSAR_SETTINGS_JSON": '{"personas_enabled": false}'},
                              capture_output=True, text=True, check=True).stdout
check("Lifecycle toolkit:" in iris_neutral, "the line survives with personas off")
with_kits = {"iris", "echo", "vector", "pulsar"}
check({k["drone"] for k in KITS["toolkits"]} == with_kits, "exactly iris, echo, vector and pulsar have toolkits")
for drone in CAST["drones"]:
    if drone not in with_kits:
        check("toolkit:" not in brief(drone), f"{drone} has no toolkit line")

# 5b. Release hygiene: the denylist stores words only as hashes, a clean copy of the
#     packs passes, and a planted hashed word, home path or employer-style workspace id
#     in any pack file fails the check. The planted word is a fake ("acmecorp") listed
#     in a scratch denylist by its hash, so no real denylisted word is written here.
build = [sys.executable, str(ROOT / "scripts/build-toolkit-packs.py"), "--check", "--packs"]
denylist_data = json.loads((ROOT / "scripts/pack-denylist.json").read_text())
hashed = denylist_data["hashedWords"]
check(len(hashed) >= 8 and all(re.fullmatch(r"[0-9a-f]{64}", r["sha256"]) and r["match"] in {"word", "prefix", "substring"}
                               and r["scope"] in {"packs", "repo"} for r in hashed), "the denylist stores only SHA-256 hashed words")
check(sum(r["scope"] == "repo" for r in hashed) >= 5, "the employer words are scanned repo-wide")
check(all(re.compile(r["pattern"]) for r in denylist_data["patterns"]), "the denylist regex rows load")
fake = "acmecorp"
fake_list = Path(tempfile.mkdtemp()) / "denylist.json"
fake_list.write_text(json.dumps({"hashedWords": hashed + [
    {"sha256": hashlib.sha256(fake.encode()).hexdigest(), "length": len(fake), "match": "substring", "scope": "repo", "why": "test employer"}],
    "patterns": denylist_data["patterns"]}))
check(fake not in (ROOT / "scripts/pack-denylist.json").read_text(), "the denylist file holds no plain word")
for planted in ["Ask Acmecorp first.", "See the acmecorp-lifecycle repo.", "Saved in /Users/someone/notes.", "Workspace braze-698b-prod."]:
    scratch = Path(tempfile.mkdtemp())
    try:
        copy = scratch / "packs"
        shutil.copytree(TOOLKITS / "packs", copy)
        clean = subprocess.run(build + [str(copy), "--denylist", str(fake_list)], capture_output=True, text=True)
        check(clean.returncode == 0, "a clean copy of the packs passes the check")
        target = copy / "echo" / "writing-craft.md"
        target.write_text(target.read_text() + "\n" + planted + "\n")
        dirty = subprocess.run(build + [str(copy), "--denylist", str(fake_list)], capture_output=True, text=True)
        check(dirty.returncode == 1 and "Hygiene check failed" in dirty.stdout and "echo/writing-craft.md" in dirty.stdout,
              f"the hygiene scan fails on a planted fixture: {planted}")
    finally:
        shutil.rmtree(scratch, ignore_errors=True)

# 5c. Repo-wide hygiene: the real repository is clean, and a hashed employer word
#     anywhere outside macos/Pulsar/Vendor fails --repo, while the Vendor folder is skipped.
repo_check = [sys.executable, str(ROOT / "scripts/build-toolkit-packs.py"), "--repo"]
real = subprocess.run(repo_check, capture_output=True, text=True)
check(real.returncode == 0, f"the repository holds no denylisted employer name: {real.stdout.strip()}")
scratch = Path(tempfile.mkdtemp())
try:
    (scratch / "macos/Pulsar/Vendor/dict").mkdir(parents=True)
    (scratch / "docs").mkdir()
    (scratch / "macos/Pulsar/Vendor/dict/words.json").write_text('{"acmecorp": "ok"}\n')
    (scratch / "docs/note.md").write_text("Nothing to see.\n")
    clean = subprocess.run(repo_check + [str(scratch), "--denylist", str(fake_list)], capture_output=True, text=True)
    check(clean.returncode == 0, "the Vendor folder is skipped by the repo scan")
    (scratch / "docs/note.md").write_text("Nothing to see.\nBuilt at AcmeCorp.\n")
    dirty = subprocess.run(repo_check + [str(scratch), "--denylist", str(fake_list)], capture_output=True, text=True)
    check(dirty.returncode == 1 and "docs/note.md:2" in dirty.stdout and "acmecorp" not in dirty.stdout.lower(),
          "the repo scan fails on a planted word outside Vendor and does not print it")
finally:
    shutil.rmtree(scratch, ignore_errors=True)
    shutil.rmtree(fake_list.parent, ignore_errors=True)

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
        # A toolkit with no tools has no server: the proxy refuses to start it.
        for kid in ("product", "orchestration"):
            empty = subprocess.run([NODE, proxy, "--toolkit", kid], input="", env={**os.environ, "ORBIT_ENGINE_ENTRY": str(engine)},
                                   capture_output=True, text=True, timeout=30)
            check(empty.returncode == 2 and "has no tools" in empty.stderr and empty.stdout == "", f"the proxy refuses the empty {kid} toolkit")
    else:
        print("SKIP: node not found, proxy tests not run")
finally:
    shutil.rmtree(work, ignore_errors=True)

print(f"Toolkit checks passed: {passed}.")
