"""Checks the vault endpoints of a running sync server (aurora-sync).

Usage: live_server.py <base url> [minutes to wait for them to appear]

Uses a vault of its own, with a random id, and erases it at the end.
"""
import json
import secrets
import sys
import threading
import time
import urllib.error
import urllib.request

BASE = sys.argv[1].rstrip('/') + '/api/vaults/'
WAIT = float(sys.argv[2]) if len(sys.argv) > 2 else 0
ID, TOKEN = secrets.token_hex(16), secrets.token_hex(32)
failed = []


def call(method, path='', data=None, token=TOKEN, vault=ID):
    request = urllib.request.Request(
        BASE + vault + path,
        method=method,
        data=None if data is None else json.dumps(data).encode(),
        headers={
            'Authorization': 'Bearer ' + token,
            'Accept': 'application/json',
            'Content-Type': 'application/json',
            'User-Agent': 'dawnplayer-check',
        },
    )
    try:
        with urllib.request.urlopen(request, timeout=20) as response:
            code, raw, headers = response.status, response.read(), response.headers
    except urllib.error.HTTPError as error:
        code, raw, headers = error.code, error.read(), error.headers
    try:
        return code, json.loads(raw), headers
    except ValueError:
        return code, raw[:200], headers


def check(ok, what, got=None):
    print(('ok       ' if ok else 'PROBLEM  ') + what + ('' if ok else f': {got}'))
    if not ok:
        failed.append(what)


until = time.time() + WAIT * 60
while True:
    code, body, headers = call('PUT')
    if code in (200, 201) or time.time() > until:
        break
    print(f'not there yet (HTTP {code})', flush=True)
    time.sleep(20)
if code != 201:
    print(f'PROBLEM  the server does not have this version: HTTP {code} {body}')
    sys.exit(1)

print('ok       the server has the new version')
check(headers.get('Date') is not None, 'it says what time it is')
code, body, _ = call('GET')
check((code, body) == (200, {'sections': {}}), 'a new vault is empty', (code, body))
code, body, _ = call('PUT', '/recent', {'base': 0, 'body': 'A'})
check((code, body) == (200, {'version': 1}), 'it stores', (code, body))
code, body, _ = call('PUT', '/recent', {'base': 0, 'body': 'late'})
check((code, body) == (409, {'version': 1, 'body': 'A'}), 'it refuses a late write', (code, body))
code, body, _ = call('GET', token=secrets.token_hex(32))
check(code == 404, 'the wrong token finds nothing', (code, body))

# As large as years of history, and what a web server may refuse by default.
large = 'x' * 1_500_000
code, body, _ = call('PUT', '/progress', {'base': 0, 'body': large})
check(code == 200, 'it takes a large history', (code, body))
code, body, _ = call('GET', '/progress')
check(code == 200 and body['body'] == large, 'and gives it back')


def add(letter):
    _, now, _ = call('GET', '/recent')
    for _ in range(40):
        code, body, _ = call('PUT', '/recent', {'base': now['version'], 'body': now['body'] + letter})
        if code == 200:
            return
        if code != 409:
            failed.append(f'add {letter}: {code}')
            return
        now = body


threads = [threading.Thread(target=add, args=(c,)) for c in 'BCDEF']
for t in threads:
    t.start()
for t in threads:
    t.join()
_, body, _ = call('GET', '/recent')
check(sorted(body['body']) == list('ABCDEF'), 'five devices at once lose nothing', body)

code, body, _ = call('DELETE')
check(code == 200, 'it erases', (code, body))
code, body, _ = call('GET')
check(code == 410, 'and says so afterwards', (code, body))
print(f'{len(failed)} problems')
sys.exit(1 if failed else 0)
