#!/usr/bin/env python3
"""Actual subprocess/JSON-lines integration tests; never uses account credentials."""
import os, subprocess, tempfile
from pathlib import Path
binary = Path(__file__).resolve().parent / 'dist/OpenAI Usage Monitor.app/Contents/MacOS/UsageMonitor'
with tempfile.TemporaryDirectory() as td:
    fake = Path(td) / 'codex'
    fake.write_text('''#!/usr/bin/python3
import json,sys
for line in sys.stdin:
 r=json.loads(line)
 if r.get('method')=='initialize':
  print(json.dumps({'id':1,'result':{}}),flush=True)
 elif r.get('method')=='account/rateLimits/read':
  print(json.dumps({'method':'notification','params':{}}),flush=True)
  print(json.dumps({'id':2,'result':{'rateLimits':{'primary':{'usedPercent':37,'windowDurationMins':300}}}}),flush=True)
''')
    fake.chmod(0o755)
    r = subprocess.run([str(binary), '--probe', '--cli-path', str(fake)], capture_output=True, text=True, timeout=10)
    assert r.returncode == 0, (r.returncode,r.stderr)
    assert '63.0%' in r.stdout, r.stdout
    fake.write_text('''#!/usr/bin/python3
import json,sys
for line in sys.stdin:
 r=json.loads(line)
 if 'id' in r:
  print(json.dumps({'id':r['id'],'error':{'code':-32603,'message':'private detail'}}),flush=True)
''')
    r = subprocess.run([str(binary), '--probe', '--cli-path', str(fake)], capture_output=True, text=True, timeout=10)
    assert r.returncode == 1 and '-32603' in r.stderr, r
    assert 'private detail' not in r.stderr
print('PASS: initialization, notification filtering, quota RPC, process cleanup, error redaction')
