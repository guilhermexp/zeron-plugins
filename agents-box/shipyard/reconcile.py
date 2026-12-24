"""One-shot migration for old, unnamed Shipyard permission alerts on agents-us."""
from collections import defaultdict
from datetime import datetime
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import urllib.request

def seconds(iso):
    return datetime.fromisoformat(iso.replace('Z','+00:00')).timestamp()

def reconcile(doc, events):
    waits, advanced = defaultdict(list), {}
    for e in events:
        d = e.get('data') or {}
        identity = d.get('agent_session_id')
        if e['type']=='agent.waiting':
            waits[d.get('path')].append((seconds(e['time']),identity,d.get('reason')))
        elif identity and e['type'] in ('agent.started','agent.ready','agent.finished','agent.exited'):
            advanced[identity] = max(advanced.get(identity,0),seconds(e['time']))

    def migrate(n):
        if (n.get('box')!='agents-us' or n.get('category')!='waiting' or n.get('resolved')
                or n.get('session') or not n.get('path') or n.get('agentSessionId')):
            return n
        t = seconds(n['time'])
        # Older UI recorded the receipt time, not the event time. Demand a
        # single identity in that interval, even when a path was reused.
        hits = [(at,s,r) for at,s,r in waits[n['path']] if abs(at-t)<=6]
        if len({(s,r) for _,s,r in hits})!=1:
            return n
        at,identity,reason = max(hits)
        if not identity or reason!='permission' or advanced.get(identity,0)<=at:
            return n
        return dict(n,read=True,resolved=True)
    return dict(doc, notes=[migrate(n) for n in doc['notes']])

def main():
    token = json.loads(subprocess.check_output(['berth','ui-token']))['token']
    def api(doc=None):
        req = urllib.request.Request('http://127.0.0.1:1378/v1/app/notifications',
            headers={'Authorization':'Bearer '+token, 'Origin':'http://localhost:1420',
                     'Content-Type':'application/json'},
            data=json.dumps(doc,ensure_ascii=False).encode() if doc else None,
            method='PUT' if doc else 'GET')
        with urllib.request.urlopen(req,timeout=5) as response:
            if doc is None:
                return json.load(response)
    def events():
        for path in sorted((Path.home()/'.config/berth/box/journal').glob('*.jsonl')):
            with path.open() as stream:
                for line in stream:
                    if '"agent.' in line and line.endswith('\n'):
                        yield json.loads(line)
    def metrics(doc):
        return dict(total=len(doc['notes']),waiting=sum(n['category']=='waiting'
            and not n.get('resolved') for n in doc['notes']),
            other_unread=sum(n['category']!='waiting' and not n['read'] for n in doc['notes']))
    before = api()
    if before.get('version')!=1:
        raise RuntimeError('Unknown document')
    after = reconcile(before,events())
    digest = hashlib.sha256(json.dumps(before,sort_keys=True).encode()).hexdigest()
    print('before', metrics(before), 'candidate',metrics(after),'sha256',digest)
    if len(sys.argv)==3 and sys.argv[1]=='--apply' and after!=before:
        if sys.argv[2]!=digest or api()!=before:
            raise RuntimeError('Concurrent change, recheck before writing')
        api(after)
        if api()!=after:
            raise RuntimeError('Read-back mismatch, do not overwrite concurrent changes')
        print('verified exact document',metrics(after))
if __name__=='__main__':
    main()
