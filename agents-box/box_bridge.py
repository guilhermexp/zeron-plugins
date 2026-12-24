"""Forward verified origin metadata to the private Shipyard app."""
import json
import os
from pathlib import Path
import shlex
import subprocess
import time
import urllib.parse
from box_links import UUID, STATE, read, store
from shipyard.bridge import key_for

SERVER = os.environ.get('AGENTS_BOX_URL','').rstrip('/')
SCRIPT = Path(__file__).parent/'shipyard'/'bridge.py'
CACHE = STATE/'shipyard.json'

def background_turns(cache, now):
    from box import iso_seconds
    stamp = cache.get('at')
    if not isinstance(stamp,(float,int)) or not 0 <= now-stamp < 40:
        return {}
    return {(s.get('name'),iso_seconds(s.get('created'))):s['state_since']
            for s in cache.get('sessions',[]) if isinstance(s,dict) and not s.get('exited')
            and s.get('agent_state')=='finished' and s.get('background') is True
            and isinstance(s.get('state_since'),str) and isinstance(s.get('created'),str)}


def sync_links(rows):
    if not isinstance(rows,list) or len(rows)>128:
        raise ValueError('Invalid batch')
    # The hook has no URL or command field. Keep raw job IDs on this Mac.
    clean=[]
    turns=background_turns(read(STATE/'.box-sessions.json'),time.time())
    for row in rows:
        if not isinstance(row,dict):
            continue
        item={k:row[k] for k in ('chat','state','workspace','kind','project','ref')
              if isinstance(row.get(k),str) and len(row[k])<=512}
        # Local Pi tasks have no remote destination, even after a stale UI reload.
        if item.get('kind') in ('pi', 'pi-subagent') or item.get('ref','').startswith(('pi/', 'pi-subagent/')):
            continue
        if item.get('kind')=='session':
            # Luau can encode a timestamp as a whole-valued JSON float.
            created=row.get('created')
            if type(created) not in (int,float) or not 0 < created < 2**53 or int(created) != created:
                continue
            item['created']=int(created)
            since=turns.get((item.get('ref','').removeprefix('session/'),item['created']))
            if since and item.get('state')=='working':
                item['backgroundSince']=since
        elif item.get('kind')!='agent':
            item['ref']=item.get('kind','')+'/'+key_for(item.get('ref',''))
        clean.append(item)
    command='export PATH="$HOME/.local/bin:$PATH"; python3 -IB -c '+shlex.quote(SCRIPT.read_text())
    result=subprocess.run(['ssh','-o','BatchMode=yes','-o','ConnectTimeout=4','agents-us-agent',command],
        capture_output=True,input=json.dumps(clean),text=True,timeout=12,check=False)
    if result.returncode:
        raise RuntimeError('Shipyard sync unavailable')
    result=json.loads(result.stdout)
    rows=result.get('agents',[])
    # No URLs or credentials in the local cache or the plugin store.
    store(CACHE,dict(at=int(time.time()),count=result['count'],agents=[
        dict(chat=r['chat'],key=r['key']) for r in rows]))
    return dict(count=result['count'],agents=rows)

def agent_key(chat,data,now):
    if not 0 <= now-data.get('at',0) < 60:
        return None
    rows=[r['key'] for r in data.get('agents',[]) if r.get('chat')==chat]
    if len(rows)==1 and len(rows[0])==24 and all(c in '0123456789abcdef' for c in rows[0]):
        return rows[0]
    return None

def open_activity(chat,ref):
    if not SERVER:
        raise RuntimeError('AGENTS_BOX_URL is not set')
    # Require the same active task in the launch journal and current snapshot.
    from box_activity import CACHE as ACTIVITY, present
    from box_links import Links
    if not isinstance(ref,str) or not UUID.fullmatch(str(chat)):
        raise ValueError('Invalid origin')
    if ref=='agent/'+chat:
        key=agent_key(chat,read(CACHE),int(time.time()))
        if not key:
            raise PermissionError('Agent no longer available')
    else:
        activity=present(Links(),read(ACTIVITY),int(time.time()))['activity']
        if not any(r['id']==ref and r['origin']==chat and r['status']=='working' for r in activity):
            raise PermissionError('Activity no longer available')
        key=key_for(ref.partition('/')[0]+'/'+key_for(ref))
    token=json.loads(subprocess.check_output(['ssh','-o','BatchMode=yes','agents-us-agent',
        '~/.local/bin/berth ui-token'],stderr=subprocess.DEVNULL,timeout=8))['token']
    # A fragment never reaches the web server. Never send credentials to Zeron.
    address=SERVER+'/?source=agents-box-030#'+urllib.parse.urlencode(dict(activity=key,access=token))
    subprocess.run(['/usr/bin/osascript','-'],input='open location '+json.dumps(address),
                   capture_output=True,text=True,timeout=5,check=True)
    return dict(opened=True)
