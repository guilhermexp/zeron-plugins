"""Ephemeral publisher. Executed on the box via SSH, with no persistent daemon."""
from collections import defaultdict
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
import time
import urllib.request

UUID = re.compile(r'[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}')
LABEL = re.compile(r'[a-zA-Z0-9_.-]{1,96}')
KINDS = {'agent','exec','test','ci','session'}
STATES = {'working','input','ended'}

def journal(root, chat):
    paths = list(root.glob('*/user_*/journals/'+chat+'.jsonl'))
    if len(paths)!=1 or paths[0].is_symlink():
        return
    with paths[0].open('rb') as f:
        header = f.read(262144)
        f.seek(max(len(header),paths[0].stat().st_size-131072))
        tail = f.read(131072)
    sessions = {}
    for line in (header+b'\n'+tail).splitlines():
        if b'"sessionStarted"' not in line:
            continue
        try:
            e = json.loads(line)['event']
            sid = e.get('sessionId')
            if e.get('type')=='sessionStarted' and UUID.fullmatch(str(sid)):
                cwd = Path(e.get('cwd') or '')
                sessions[sid] = (cwd,e.get('harness'))
        except (ValueError,KeyError,TypeError,AttributeError):
            continue
    if len(sessions)==1:
        sid,(project,harness)=sessions.popitem()
        return sid,project,harness

def key_for(ref):
    return hashlib.sha256(ref.encode()).hexdigest()[:24]

def document(rows,root,now):
    bykey = defaultdict(dict)
    for row in rows:
        chat,workspace,kind,state = (row.get(k) for k in ('chat','workspace','kind','state'))
        if not (UUID.fullmatch(str(chat)) and re.fullmatch('[0-9a-f]{16}',str(workspace))
                and kind in KINDS and state in STATES):
            continue
        item = dict(chat=chat,workspace=workspace,kind=kind,state=state)
        if kind=='agent':
            match=journal(root,chat)
            if not match:
                continue
            sid,cwd,agent = match
            project = cwd.name
            item['inProjects'] = cwd.parent==Path('/home/agent/projects') and bool(LABEL.fullmatch(project))
            item['agentSessionId']=sid
            ref='agent/'+sid
        else:
            ref=row.get('ref','')
            if not ref.startswith(kind+'/') or len(ref)>512:
                continue
            project=row.get('project','')
            agent=kind
            if kind=='session' and LABEL.fullmatch(ref[8:]):
                item['session']=ref[8:]
                item['created']=row.get('created')
                since=row.get('backgroundSince')
                if state=='working' and isinstance(since,str) and re.fullmatch(r'[0-9T:.+Z-]{19,40}',since):
                    item['backgroundSince']=since
        item.update(key=key_for(ref),project=project if LABEL.fullmatch(project) else 'agents-us',
                    agent=agent if isinstance(agent,str) and LABEL.fullmatch(agent) else kind)
        bykey[item['key']][chat]=item
    items=[next(iter(v.values())) for v in bykey.values() if len(v)==1]
    return dict(version=1,at=now,items=items)

def publish(rows):
    doc=document(rows,Path.home()/'.zeron/orgs',int(time.time()))
    token=json.loads(subprocess.check_output(['berth','ui-token']))['token']
    req=urllib.request.Request('http://127.0.0.1:1378/v1/app/agents-box-links',
        method='PUT',data=json.dumps(doc).encode(),headers={'Authorization':'Bearer '+token,
        'Origin':'http://localhost:1420','Content-Type':'application/json'})
    with urllib.request.urlopen(req,timeout=4):
        agents = [{k: r[k] for k in ('chat','key','project','agent','state')}
                  for r in doc['items'] if r['kind']=='agent' and r['state']!='ended']
        print(json.dumps(dict(count=len(doc['items']),agents=agents)))

if __name__=='__main__':
    publish(json.load(sys.stdin))
