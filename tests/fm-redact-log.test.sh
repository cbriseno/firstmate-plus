#!/usr/bin/env bash
# Worker text captures mask credential-bearing lines before persisting them.
set -eu
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
python3 - "$ROOT/bin/fm-redact-log.py" <<'PY'
import subprocess
import sys

credential_lines = [
    'Jenkins-Crumb: synthetic-private-value',
    'Authorization: Bearer synthetic-private-value',
    'Set-Cookie: sid=synthetic-private-value; Secure',
    '{"access_token": "synthetic-private-value", "ok": true}',
    '+ export API_KEY=synthetic-private-value',
    'csrf_token=synthetic-private-value',
    'password="synthetic-private-value with spaces"',
    'client_secret: synthetic-private-value',
]
text = 'build status: ready\n' + '\n'.join(credential_lines) + '\nfinished\n'
result = subprocess.run([sys.executable, sys.argv[1]], input=text,
                        text=True, capture_output=True, check=True)
assert result.stdout == ('build status: ready\n' +
                         '[REDACTED credential line]\n' * len(credential_lines) +
                         'finished\n'), result.stdout
assert not result.stderr
print('ok - captured logs mask crumb, authorization, cookies, tokens, keys and passwords')

# A maximum-size text artifact can contain one long word. Run the same
# classifier on both a clean line and a credential at the end of a long key.
word = 'a' * (128 * 1024)
unassigned = 'token' * (25 * 1024)
spaces = 'Authorization' + (' ' * (120 * 1024))
plain = f'{word}\n{unassigned}\n{spaces}\n'
result = subprocess.run([sys.executable, sys.argv[1]],
                        input=f'{plain}{word}_token=synthetic-private-value\n',
                        text=True, capture_output=True, check=True, timeout=30)
assert result.stdout == f'{plain}[REDACTED credential line]\n'
print('ok - long plain and credential-bearing lines complete without repeated backtracking')
PY
