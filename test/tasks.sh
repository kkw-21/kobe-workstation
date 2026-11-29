#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
testdir="$(mktemp -d)"
trap 'rm -rf "$testdir"' EXIT
swiftc "$root/tasks/main.swift" -o "$testdir/runner"
export WORKSTATION_TASK_ROOT="$testdir/runs"
export WORKSTATION_WRAP_DIR="$testdir/Wrap"
mkdir -p "$WORKSTATION_WRAP_DIR"
cd "$testdir"
python3 - <<'PY'
import base64, concurrent.futures, json, os, pathlib, subprocess, time, uuid
exe=str(pathlib.Path('runner').resolve())
def invoke(*args):
 return json.loads(subprocess.check_output([exe,*args]))
def wait_for(id, predicate):
 for _ in range(120):
  view=invoke('read',id,'0')
  if predicate(view): return view
  time.sleep(.1)
 raise AssertionError('timed out')
new=lambda: str(uuid.uuid4())
run=new()
with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
 results=list(pool.map(lambda _:invoke('start',run,'machine'),range(6)))
assert len({r['started'] for r in results})==1
assert [item['id'] for item in invoke('list')]==[run]
view=wait_for(run,lambda v:v['run']['status']=='succeeded')
log=base64.b64decode(view['chunk']);assert log.count(b'$ /usr/bin/sw_vers')==1
assert base64.b64decode(invoke('read',run,'12')['chunk'])==log[12:]
assert invoke('read',run,str(len(log)))['chunk']==''
assert subprocess.run([exe,'start',run,'storage'],capture_output=True).returncode!=0
assert subprocess.run([exe,'start',new(),'arbitrary'],capture_output=True).returncode!=0
failed=new();invoke('start',failed,'wrap-test')
assert 'package.json' in wait_for(failed,lambda v:v['run']['status']=='failed')['run']['detail']
pathlib.Path('Wrap/package.json').write_text(json.dumps({'scripts':{'test':'echo STARTED && sleep 60'}}))
cancel=new();invoke('start',cancel,'wrap-test')
wait_for(cancel,lambda v:b'STARTED' in base64.b64decode(v['chunk']))
invoke('cancel',cancel);wait_for(cancel,lambda v:v['run']['status']=='cancelled')
print('PASS: concurrent retry, persisted result, byte cursor, action validation, missing project, live cancellation')
PY
