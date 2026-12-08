#!/usr/bin/env python3
"""Read the shipped cast, in either a source checkout or an installed skill."""
import json
import os
import urllib.request
import sys
from pathlib import Path


def load_cast():
    here = Path(__file__).resolve().parent
    candidates = [here.parent / 'cast.json',
                  here.parent / 'macos/Pulsar/Sources/Resources/cast.json',
                  here.parent.parent / 'cast.json']
    for path in candidates:
        if path.is_file():
            return json.loads(path.read_text())
    raise FileNotFoundError('Pulsar cast.json is missing; reinstall the integration')


def personas_enabled():
    """Read daemon preferences, including when invoked outside SessionStart."""
    raw = os.environ.get("PULSAR_SETTINGS_JSON")
    if raw is None:
        try:
            token_file = Path(os.environ.get("PULSAR_TOKEN_FILE", str(Path.home() / ".pulsar/daemon-token")))
            headers = {"X-Pulsar-Token": token_file.read_text().strip()} if token_file.is_file() else {}
            request = urllib.request.Request("http://127.0.0.1:7865/settings", headers=headers)
            with urllib.request.urlopen(request, timeout=1) as response:
                raw = response.read(65536).decode()
        except (OSError, ValueError):
            raw = "{}"
    try:
        return json.loads(raw).get("personas_enabled", True) is not False
    except (ValueError, AttributeError):
        return True


def load_toolkits():
    """Return (toolkits document, folder it came from), or (None, None)."""
    override = os.environ.get('ORBIT_TOOLKITS_JSON')
    here = Path(__file__).resolve().parent
    candidates = [Path(override)] if override else [
        here.parent / 'toolkits/toolkits.json',
        here.parent / 'macos/Pulsar/Sources/Resources/claude-integration/toolkits/toolkits.json']
    for path in candidates:
        if path.is_file():
            return json.loads(path.read_text()), path.parent
    return None, None


def toolkit_lines(name):
    """Brief lines for the drone's toolkits. Drones without a toolkit get none."""
    doc, folder = load_toolkits()
    if not doc:
        return []
    return [kit['briefLine'].replace('{pack}', str(folder / 'packs' / kit['pack'])).replace('{server}', kit['server'])
            for kit in doc.get('toolkits', []) if kit.get('drone') == name]


def personality(cast, name, enabled=None):
    if enabled is None:
        enabled = personas_enabled()
    tools = toolkit_lines(name)
    if not enabled:
        return '\n'.join([cast["promptGuardrails"] + "\n" + cast["drones"][name]["role"] + ": Use neutral, factual language and plain role titles. No character names, personas, jokes or catchphrases. Use the default voice.", *tools])
    p = cast['drones'][name].get('personality')
    if not p:
        return '\n'.join(tools)
    return '\n'.join([cast['promptPreamble'], cast['promptGuardrails'], p['bio'], p['talk'], p['humour'], *p['examples'], *tools])


def fail(message):
    """One line on stderr, exit 2: a cast error never prints a traceback."""
    sys.stderr.write('cast-data: ' + message.replace('\n', ' ') + '\n')
    sys.exit(2)


def main():
    try:
        cast = load_cast()
        enabled = personas_enabled()
        arg = sys.argv[1] if len(sys.argv) > 1 else '--all'
        if arg == '--names':
            print('|'.join(cast['drones']))
        elif arg == '--all':
            for name in cast['drones']:
                block = personality(cast, name, enabled)
                if block:
                    label = cast['drones'][name]['name' if enabled else 'role']
                    print(f'\n{label} (--agent {name})\n{block}')
        else:
            name = arg.lower()
            if name not in cast['drones']:
                fail(f"unknown drone '{arg}' (known: {', '.join(cast['drones'])})")
            print(personality(cast, name, enabled))
    except (OSError, ValueError) as error:
        # Missing or unreadable cast file, or invalid JSON.
        fail(f'cannot read the cast: {error}')
    except (KeyError, TypeError, AttributeError) as error:
        fail(f'cast.json is malformed (missing or wrong field {error})')


if __name__ == '__main__':
    main()
