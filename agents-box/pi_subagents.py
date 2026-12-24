"""Read Pi's detached runner status only for journal-confirmed launches."""
from collections import Counter, defaultdict
import json
from itertools import islice
import os
from pathlib import Path
import stat
import subprocess
import tempfile

from box_links import UUID
from pi_activity import processes

# Never display arbitrary profile names, labels, tasks or session names.
PROFILES = frozenset('researcher scout v5-scout reviewer worker oracle delegate evidence-auditor '
                     'claude-code claude-code-writer codex-exec codex-exec-writer '
                     'cursor-agent cursor-agent-writer'.split())


def boot_id():
    try:
        return subprocess.check_output(['/usr/sbin/sysctl','-n','kern.bootsessionuuid'],
                                       stderr=subprocess.DEVNULL,text=True,timeout=0.5).strip()
    except (OSError,subprocess.SubprocessError,UnicodeError):
        return None


class Records:
    """Bound both file size and total work per snapshot. Never follow a session path."""
    def __init__(self):
        # macOS /var is an alias for /private/var. Trust only the system temp prefix.
        temp = Path(tempfile.gettempdir()).resolve()
        self.root = temp/f'pi-subagents-uid-{os.getuid()}'/'async-subagent-runs'
        self.remaining = 4*1024*1024
        self.files = 160
        # Current Pi releases keep empty markers here. Older versions without
        # this index can still be read within the same per-snapshot budget.
        markers = self.root/'.active-runs'
        if markers.resolve()!=markers:
            raise OSError('redirected Pi activity index')
        try:
            with os.scandir(markers) as entries:
                self.marked = {e.name for e in islice(entries,512)
                               if UUID.fullmatch(e.name) and e.is_file(follow_symlinks=False)}
        except FileNotFoundError:
            self.marked = None

    def read(self, run, name='status.json'):
        if not self.files or not self.remaining or self.marked is not None and run not in self.marked:
            return {}
        self.files -= 1
        path = self.root/run/name
        try:
            flags = os.O_RDONLY | os.O_NONBLOCK | getattr(os,'O_NOFOLLOW_ANY',os.O_NOFOLLOW)
            if not hasattr(os,'O_NOFOLLOW_ANY') and path.resolve()!=path:
                return {}
            with os.fdopen(os.open(path,flags),'rb') as stream:
                info = os.fstat(stream.fileno())
                limit = min(self.remaining,262144)
                if (not stat.S_ISREG(info.st_mode) or info.st_uid!=os.getuid()
                        or info.st_nlink!=1 or info.st_size>limit):
                    return {}
                data = stream.read(limit+1)
                self.remaining -= min(len(data),limit)
                if len(data)!=info.st_size:
                    return {}
                rec = json.loads(data)
                if isinstance(rec,dict) and rec.get('runId')==run:
                    return rec
        except (OSError,ValueError,RuntimeError):
            pass
        return {}


def active(rec, now):
    start, pid, deadline = rec.get('startedAt'),rec.get('pid'),rec.get('deadlineAt')
    return (rec.get('state')=='running' and rec.get('endedAt') is None
            and type(pid) is int and 1<pid<10**9
            and type(start) is int and 0<start//1000<=now
            and (deadline is None or type(deadline) is int and deadline>now*1000)
            and isinstance(rec.get('bootId'),str) and UUID.fullmatch(rec['bootId']))


def children(parent):
    # The same child may appear in both projections. A terminal observation wins.
    summary = parent.get('workflowChildren')
    if summary is not None and (not isinstance(summary,dict)
            or summary.get('workflowState')!='running'
            or summary.get('parentToolCallId')!=parent['toolCallId']
            or summary.get('workflowRunId')!=parent['runId']):
        return
    groups = defaultdict(list)
    for entries,state,key in ((parent.get('steps',[]),'status','workflowKey'),
                              ((summary or {}).get('children',[]),'state','childId')):
        if not isinstance(entries,list):
            return
        for entry in entries:
            if not isinstance(entry,dict):
                continue
            run = entry.get('runId')
            if isinstance(run,str) and UUID.fullmatch(run):
                groups[run].append((entry.get(key),entry.get(state)=='running'
                    and entry.get('endedAt') is None and entry.get('async',True) is True
                    and entry.get('parentWorkflowRunId',parent['runId'])==parent['runId']))
    # Count positions before filtering. A finished sibling must not rename
    # the remaining agents in the open composer.
    for slot,(run,proofs) in enumerate(groups.items(),1):
        key = proofs[0][0]
        if isinstance(key,str) and key and all(p==(key,True) for p in proofs):
            yield run,key,slot if len(groups)>1 else None


def runner(records, rec, parent=None, key=None):
    steps = rec.get('steps')
    owner = rec.get('completionOwnerProcess')
    if (rec.get('mode')!='single' or not isinstance(steps,list) or len(steps)!=1
            or not isinstance(steps[0],dict) or not isinstance(owner,dict)
            or type(owner.get('pid')) is not int or owner['pid']<=1
            or owner.get('bootId')!=rec['bootId']):
        return
    if parent and (rec.get('parentWorkflowRunId')!=parent['runId'] or rec.get('workflowKey')!=key
            or rec.get('sessionId')!=parent['sessionId'] or rec['bootId']!=parent['bootId']
            or owner['pid']!=parent['pid'] or rec['startedAt']<parent['startedAt']):
        return
    step = steps[0]
    proof = rec.get('processTerminal')
    if (step.get('status')!='running' or step.get('endedAt') is not None or step.get('exitCode') is not None
            or not isinstance(proof,dict) or proof.get('state')!='pending'
            or proof.get('runId')!=rec['runId'] or not UUID.fullmatch(str(proof.get('runnerProcessInstanceId')))
            or step.get('processTerminal',proof)!=proof):
        return
    # Pi can publish terminal proof before updating status.json.
    terminal = records.read(rec['runId'],'process-terminal.json')
    if terminal!=proof:
        return
    agent = step.get('agent')
    title = agent if isinstance(agent,str) and agent in PROFILES else 'Pi'
    return rec['pid'],owner['pid'],rec['startedAt']//1000,rec['bootId'],title


def subagent_activity(launches, now):
    if not launches:
        return []
    try:
        records = Records()
    except (OSError,RuntimeError):
        return []
    candidates, slots = {}, {}
    for run,owners in launches.items():
        if len(owners)!=1:
            continue
        chat,sid,call,mode = next(iter(owners))
        rec = records.read(run)
        session = rec.get('sessionId')
        if (not active(rec,now) or rec.get('mode')!=mode or rec.get('toolCallId')!=call
                or rec.get('parentWorkflowRunId') or not isinstance(session,str)
                or not (session==sid or session.endswith('_'+sid+'.jsonl'))):
            continue
        if mode=='workflow':
            for child,key,slot in children(rec):
                item = records.read(child)
                if active(item,now):
                    job = runner(records,item,rec,key)
                    if job:
                        candidates[child] = (chat,job)
                        if slot:
                            slots[child] = slot
        else:
            job = runner(records,rec)
            if job:
                candidates[run] = (chat,job)
    if not candidates:
        return []
    boot = boot_id()
    pids = Counter(job[0] for _,job in candidates.values())
    live = processes(set(pids))
    rows = []
    labels = defaultdict(list)
    for run,(chat,(pid,owner,start,recorded_boot,title)) in candidates.items():
        if (recorded_boot!=boot or pids[pid]!=1 or pid not in live
                or live[pid][0]!=owner or abs(live[pid][1]-start)>2):
            continue
        if run in slots:
            title = f'{title} {slots[run]}'
        row = dict(id='pi-subagent/'+run,kind='pi-subagent',origin=chat,chats=[chat],
                   project='Pi',agent='Pi',title=title,status='working',started=start,
                   duration=now-start,pending=False)
        rows.append(row)
        labels[chat,title].append(row)
    for (_,title),group in labels.items():
        if len(group)>1:
            for i,row in enumerate(group,1):
                row['title'] = f'{title} {i}'
    return rows
