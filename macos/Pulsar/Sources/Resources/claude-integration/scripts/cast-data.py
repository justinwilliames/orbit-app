#!/usr/bin/env python3
"""Read the shipped cast, in either a source checkout or an installed skill."""
import json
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


def personality(cast, name):
    p = cast['drones'][name].get('personality')
    if not p:
        return ''
    return '\n'.join([cast['promptPreamble'], cast['promptGuardrails'], p['bio'], p['talk'], p['humour'], *p['examples']])


if __name__ == '__main__':
    cast = load_cast()
    arg = sys.argv[1] if len(sys.argv) > 1 else '--all'
    if arg == '--names':
        print('|'.join(cast['drones']))
    elif arg == '--all':
        for name in cast['drones']:
            block = personality(cast, name)
            if block:
                print(f'\n{name.capitalize()} (--agent {name})\n{block}')
    else:
        print(personality(cast, arg.lower()))
