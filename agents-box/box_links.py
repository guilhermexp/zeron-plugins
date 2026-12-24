"""Local, bounded technical evidence. Never cache a command, result or conversation."""
from collections import defaultdict
import json
import os
from pathlib import Path
import re
from stat import S_ISREG
import tempfile
import time

HOME = Path.home()
ZERON = Path(os.environ.get('ZERON_DATA_DIR') or HOME/'.zeron')
STATE = Path(os.environ.get('XDG_STATE_HOME') or HOME/'.local/state')/'agents-box'
UUID = re.compile(r'[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}')
RUN = re.compile(r'\br_[a-z0-9]+\b')
BG = re.compile(r'\bb[0-9a-f]{8}\b')
PI_START = re.compile(
    r'^Started background task [^\n]*\((b[0-9a-f]{8})\)\nStatus: running\n'
    r'PID: ([1-9]\d{0,8})\nOutput: \.pi/tasks/([a-f0-9-]{36})-([1-9]\d{0,8})/\1\.output(?:\n|$)')
PI_ASYNC = re.compile(r'^(Async workflow|Async: [\w.-]{1,96}) \[(' + UUID.pattern + r')\]$',re.M)
PI_CALL = re.compile(r'(?:' + UUID.pattern + r'|call_[a-zA-Z0-9_%.-]{1,192}'
                     r'|call_[0-9a-f]{32}\|(?:fc|ctc)_[0-9a-f]{50})(?:/[0-9]{1,6})?')
PI_LAUNCH_VERSION = 3  # Backfill recent Pi calls and the ctc/child identifiers once.
PUSH = re.compile(r'^To (?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)([\w.-]+/[\w.-]+?)(?:\.git)?\s*$', re.M | re.I)
REF = re.compile(r'^\s*(?:\+\s*)?(?:[0-9a-f]{7,40}\.{2,3})([0-9a-f]{7,40})\s+\S+\s+->\s+([^\s]+)',re.M)
CLI = re.compile(r'(?:^|[\s;|&])(?:\S*/)?(git|gh|zeron|box-exec|agents-box)\s+')
WEEK = 7*86400
RETRY = re.compile(
    r'(?m)^[ \t]*gh run rerun ([1-9]\d{0,19})(?: --failed)?[ \t]*(&&[ \t]*|\n[ \t]*)'
    r'gh run view \1 --json [a-zA-Z,]+[ \t]*$')


def retry_receipt(run, output):
    # The same shell call may also have printed artifact lists. Require a single
    # machine-readable confirmation for this run, not a URL in free text.
    receipts = []
    for line in output.splitlines():
        if not line.startswith('{') or len(line)>4096:
            continue
        try:
            view = json.loads(line)
        except ValueError:
            continue
        match = re.fullmatch(r'https://github\.com/([\w.-]+/[\w.-]+)/actions/runs/'+run,
                             str(view.get('url')))
        sha, attempt = view.get('headSha'), view.get('attempt')
        if not match or not isinstance(sha,str) or not re.fullmatch('[0-9a-f]{40}',sha) or type(attempt) is not int:
            continue
        # Just after a rerun GitHub can still report the old counter. One can
        # only mean the first retry. Higher queued counters are ambiguous.
        if view.get('status') == 'queued' and attempt == 1:
            attempt = 2
        elif view.get('status') != 'in_progress' or attempt < 2:
            continue
        receipts.append([match[1].lower(), run, str(attempt), sha])
    if len(receipts)==1:
        return receipts[0]


def read(path):
    try:
        obj = json.loads(path.read_bytes())
        return obj if isinstance(obj,dict) else {}
    except (OSError, ValueError, RecursionError):
        return {}


def store(path, data):
    try:
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        with tempfile.NamedTemporaryFile('w',dir=path.parent,delete=False) as tmp:
            json.dump(data,tmp)
        os.replace(tmp.name, path)
    except OSError:
        pass


def checkout(meta, cwd):
    if isinstance(cwd,str) and cwd.startswith(str(HOME)+'/') and '..' not in Path(cwd).parts:
        meta['cwd'] = cwd


def capture(meta, chat, tag, output):
    if tag == 'who':
        for match in re.finditer(r'\{\s*"chat"\s*:', output):
            try:
                info = json.JSONDecoder().raw_decode(output,match.start())[0]['chat']
                if info.get('id') == chat:
                    # Side chats also have parentChatId. Only a delegated child
                    # transfers ownership beyond the chat where it launched.
                    if info.get('childKind') == 'subagent':
                        meta['delegator'] = info.get('parentChatId')
                    else:
                        meta.pop('delegator', None)
                    meta.pop('parent', None)
                    checkout(meta,info.get('cwd'))
                    break
            except (KeyError, ValueError, AttributeError):
                continue
    elif tag == 'bg':
        match = re.search(r'^Started background task [^\n]*\((b[0-9a-f]{8})\)',output,re.M)
        if match:
            meta.setdefault('bg',[]).append(match[1])
    elif tag == 'pi':
        match = PI_START.match(output)
        if match and meta.get('pi_session') == match[3]:
            job = [match[3],int(match[4]),match[1],int(match[2])]
            meta.setdefault('pi_jobs',[]).append(job)
            return job
    elif tag == 'exec':
        match = re.search(r'^Running as (r_[a-z0-9]+)\b',output,re.M)
        if match:
            meta.setdefault('runs',[]).append(match[1])
    elif tag == 'push':
        remotes = list(PUSH.finditer(output))
        for index, found in enumerate(remotes):
            end = remotes[index+1].start() if index+1<len(remotes) else len(output)
            for sha, ref in REF.findall(output[found.end():end]):
                meta.setdefault('push',[]).append([found[1].lower(),sha,ref[:180]])
    elif tag == 'dispatch':
        for repo, run in re.findall(r'https://github\.com/([\w.-]+/[\w.-]+)/actions/runs/(\d+)',output):
            meta.setdefault('dispatch',[]).append([repo.lower(), run])
    elif tag.startswith('retry:'):
        receipt = retry_receipt(tag[6:], output)
        if receipt:
            meta.setdefault('retries',[]).append(receipt)


def classify(call):
    command = call.get('command')
    if call.get('name') == 'bg_run':
        arg = call.get('input') or {}
        if isinstance(arg,dict) and re.search(r'\bbox-exec\s+agents-us/',str(arg.get('command',''))):
            return 'bg'
        if isinstance(arg,dict) and not re.search(r'\bbox-(?:test|exec)\b',str(arg.get('command',''))):
            return 'pi'
    if not isinstance(command,str) or not CLI.search(command):
        return None
    if 'gh run rerun ' in command:
        retry = RETRY.search(command)
        if retry and command.count('gh run rerun ')==1:
            # A following successful view must not mask a failed rerun.
            if retry[2].startswith('&&') or re.search(r'(?m)^set -[a-zA-Z]*e[a-zA-Z]*\b',command[:retry.start()]):
                return 'retry:' + retry[1]
    if re.search(r'\bgit\s+[^\n;&|]{0,350}?\bpush\b', command):
        return 'push'
    if re.search(r'\bgh\s+workflow\s+run\b',command):
        return 'dispatch'
    if re.search(r'\bagents-box\s+exec\s+agents-us/[^\n]*--detach',command):
        return 'exec'
    if re.search(r'\bzeron\s+tool\s+call\s+whoami\b',command):
        return 'who'


def valid_launch(receipt):
    if not isinstance(receipt,list) or len(receipt)!=4 or not all(isinstance(s,str) for s in receipt):
        return False
    sid,call,run,mode = receipt
    return (UUID.fullmatch(sid) and PI_CALL.fullmatch(call) and UUID.fullmatch(run)
            and mode in ('workflow','single'))


def scan(path, previous, info, *, size=None, until=None):
    import pi_stream
    # First read: session header and a bounded tail. Then only appended bytes.
    if size is None:
        size = info.st_size
    meta = previous if (isinstance(previous,dict) and previous.get('inode')==info.st_ino
                        and type(previous.get('offset')) is int and 0<=previous['offset']<=size) else {}
    if not isinstance(meta.get('calls'),dict):
        meta.pop('calls',None)
    if not isinstance(meta.get('pi_session'),str) or not UUID.fullmatch(meta['pi_session']):
        meta.pop('pi_session',None)
    if 'pi_jobs' in meta:
        jobs = meta['pi_jobs']
        meta['pi_jobs'] = [job for job in jobs if pi_stream.valid_job(job)] if isinstance(jobs,list) else []
    if 'pi_launches' in meta:
        launches = meta['pi_launches']
        meta['pi_launches'] = [r for r in launches if valid_launch(r)] if isinstance(launches,list) else []
    if meta.get('pi_session') and 'calls' in meta:
        meta['calls'] = {k:v for k,v in meta['calls'].items() if PI_CALL.fullmatch(k) and isinstance(v,str)}
    if until is not None and time.monotonic() >= until:
        # Retry the same cursor next pass. Keep the composer's existing receipts.
        return meta
    cursor = meta.get('offset',0)
    if cursor and ('pi_jobs' not in meta or 'pi_launches' not in meta
                   or meta.get('pi_launch_version')!=PI_LAUNCH_VERSION):
        # Backfill only new fields from recent bounded tails, preserving older proof.
        if time.time()-info.st_mtime < pi_stream.TTL:
            fresh = scan(path,{},info,size=cursor)
            meta.pop('pi_stream',None)
            if 'pi_stream' in fresh:
                meta['pi_stream'] = fresh['pi_stream']
            fields = ['pi_session']
            meta.pop('pi_session',None)
            if 'pi_jobs' not in meta:
                fields.append('retries')
            if 'cwd' not in meta:
                fields.append('cwd')
            for name in ('pi_launches','pi_jobs'):
                prior = meta.get(name,[])
                for receipt in fresh[name]:
                    if receipt not in prior:
                        prior.append(receipt)
                meta[name] = prior[-128:]
            for field in fields:
                if field in fresh:
                    meta[field] = fresh[field]
            meta.setdefault('calls',{}).update(fresh.get('calls',{}))
        meta.setdefault('pi_jobs',[])
        meta.setdefault('pi_launches',[])
        meta['pi_launch_version'] = PI_LAUNCH_VERSION
    if size==meta.get('size',cursor) and meta.get('mtime')==info.st_mtime_ns:
        return meta
    if cursor==size:
        meta, cursor = {}, 0
    pending = meta.setdefault('calls',{})
    pi_stream.clean(meta, time.time())
    at = min(int(time.time()), int(info.st_mtime))
    def events(buf):
        for line in buf.splitlines():
            if b'"toolCall"' not in line and b'"toolResult"' not in line and b'"sessionStarted"' not in line:
                continue
            try:
                e = json.loads(line)['event']
                kind = e['type']
                if kind=='sessionStarted':
                    checkout(meta,e.get('cwd'))
                    meta.pop('pi_session',None)
                    sid = e.get('sessionId')
                    if e.get('harness')=='pi' and UUID.fullmatch(str(sid)):
                        meta['pi_session'] = sid
                elif kind=='toolCall':
                    call = e['call']
                    pi_stream.start(meta,e['id'],call,at)
                    tag = classify(call)
                    if call.get('name')=='subagent' and meta.get('pi_session'):
                        args = call.get('input') or {}
                        if (isinstance(args,dict) and not args.get('action') and
                                (args.get('workflow') or args.get('workflowScript') or args.get('agent'))
                                and PI_CALL.fullmatch(e['id'])):
                            tag = 'subagent/'+meta['pi_session']
                    if tag:
                        pending[e['id']] = tag
                elif kind=='toolResult':
                    item = pi_stream.finish(meta,e['id'],e.get('isError'))
                    tag = pending.pop(e['id'],None)
                    if tag and not e.get('isError') and isinstance(e.get('output'),str):
                        if tag.startswith('subagent/'):
                            sid = tag.partition('/')[2]
                            receipts = PI_ASYNC.findall(e['output'][:4096])
                            if e.get('isError') is False and sid==meta.get('pi_session') and len(receipts)==1:
                                headline,run = receipts[0]
                                mode = 'workflow' if headline=='Async workflow' else 'single'
                                meta.setdefault('pi_launches',[]).append([sid,e['id'],run,mode])
                        else:
                            job = capture(meta,path.stem,tag,e['output'])
                            if item and job and item['kind']=='bg_run':
                                item['job'] = job
            except (ValueError,KeyError,TypeError,AttributeError,RecursionError):
                continue
    with path.open('rb') as stream:
        tail = max(cursor,size-2*1024*1024)
        if not cursor and tail:
            events(stream.read(min(tail,65536)))
        stream.seek(tail)
        buf = stream.read(size-tail)
        end = buf.rfind(b'\n')+1
        events(buf[:end])
    meta.setdefault('pi_jobs',[])
    meta.setdefault('pi_launches',[])
    for name in ('bg','runs','push','dispatch','retries','pi_jobs','pi_launches'):
        if name in meta:
            meta[name] = meta[name][-128:]
    if len(meta.get('pi_stream',{})) > pi_stream.PER_CHAT:
        pi_stream.clean(meta,time.time())
    # Keep compatibility with old short IDs within one read, but never persist
    # unvalidated Pi identifiers as pending calls.
    pending = [(k,v) for k,v in pending.items() if isinstance(k,str)
               and (not meta.get('pi_session') or PI_CALL.fullmatch(k))]
    meta.update(size=size, offset=tail+end, inode=info.st_ino, mtime=info.st_mtime_ns,
                pi_launch_version=PI_LAUNCH_VERSION, calls=dict(pending[-32:]))
    return meta


def index():
    file = STATE/'technical-index.json'
    saved = read(file)
    now = time.time()
    # Leave room for the remote timeout and process probes even on a cold index.
    until = time.monotonic()+1.5
    paths = []
    journals = {}
    parents = {}
    for folder in (ZERON/'orgs').glob('*/user_*'):
        if any(p.is_symlink() for p in (folder/'journals',folder,folder.parent,folder.parent.parent)):
            continue
        tasks = read(folder/'delegated-tasks.json').get('tasks',[])
        for rec in tasks if isinstance(tasks,list) else []:
            if isinstance(rec,dict) and isinstance(rec.get('childChatId'),str):
                parents[rec.get('childChatId')] = rec.get('parentChatId')
        for path in (folder/'journals').glob('*.jsonl'):
            if not UUID.fullmatch(path.stem):
                continue
            try:
                stat = path.lstat()
                if not S_ISREG(stat.st_mode):
                    continue
                if now-stat.st_mtime > WEEK and path.stem not in saved:
                    continue
                if now-stat.st_mtime > 4*WEEK:
                    continue
                paths.append((stat.st_mtime_ns,path,stat))
            except OSError:
                continue
    for _,path,stat in sorted(paths,reverse=True):
        try:
            journals[path.stem] = scan(path,saved.get(path.stem,{}),stat,until=until)
        except OSError:
            continue
    from pi_stream import recent
    recent(journals,time.time())
    store(file,journals)
    return journals, parents


def single(choices):
    ids = set(choices)
    return ids.pop() if len(ids)==1 else None


class Links:
    def __init__(self):
        journals, self.parents = index()
        self.pi_stream = []
        self.origins = {}
        self.pending = {}
        self.pushes = defaultdict(set)
        self.dispatched = defaultdict(set)
        self.retries = defaultdict(set)
        self.pi_jobs = defaultdict(set)
        self.pi_launches = defaultdict(set)
        roots = {HOME/'orchestrator.v5'}
        by_task = defaultdict(set)
        candidates = defaultdict(set)
        for chat,meta in journals.items():
            self.pi_stream.extend((chat,key,item) for key,item in reversed(meta.get('pi_stream',{}).items()))
            for sid,call,run,mode in meta.get('pi_launches',[]):
                self.pi_launches[run].add((chat,sid,call,mode))
            # Older indexes and launch receipts contain an untyped parent.
            # Use only delegated-tasks.json or an explicit subagent identity.
            if meta.get('delegator'):
                self.parents.setdefault(chat,meta['delegator'])
            if isinstance(meta.get('cwd'),str) and meta['cwd'].startswith(str(HOME)+'/') and '\0' not in meta['cwd']:
                roots.add(Path(meta['cwd']))
                for sid,host,task,pid in meta.get('pi_jobs',[]):
                    self.pi_jobs[(sid,host,task)].add((chat,meta['cwd'],pid))
            for task in meta.get('bg',[]):
                by_task[task].add(chat)
            for run in meta.get('runs',[]):
                candidates[run].add(chat)
            for push in meta.get('push',[]):
                self.pushes[tuple(push)].add(chat)
            for link in meta.get('dispatch',[]):
                self.dispatched[tuple(link)].add(chat)
            for retry in meta.get('retries',[]):
                self.retries[tuple(retry)].add(chat)
        for path in (STATE/'origins').glob('*.json'):
            rec = read(path)
            if not UUID.fullmatch(str(rec.get('origin'))) or rec.get('id')!=path.stem:
                continue
            self.origins[rec['id']] = rec
            meta = {}
            checkout(meta,rec.get('cwd'))
            if meta:
                roots.add(Path(meta['cwd']))
        for root in roots:
            for path in (root/'.tmp/delegations').glob('*.json'):
                rec = read(path)
                worker = str(rec.get('worker') or '')
                if 'box-exec' not in worker or 'agents-us/' not in worker:
                    continue
                runs = RUN.findall(worker)
                if len(runs)!=1:
                    continue
                key = runs[0]
                for task in BG.findall(worker):
                    candidates[key].update(by_task[task])
                if not rec.get('acceptance') and rec.get('state') in {
                        'running','awaiting-acceptance','tracking-lost','turn-ended'}:
                    self.pending[key] = worker
        for key,ids in candidates.items():
            if key not in self.origins and single(ids):
                self.origins[key] = dict(origin=single(ids))

    def ci_chat(self, job):
        repo = job.get('repo','').lower()
        trigger = job.get('trigger') or job
        for source in (job, job.get('trigger')):
            if not source:
                continue
            key = (repo, source.get('run'), source.get('attempt'), source.get('sha'))
            if key in self.retries:
                return single(self.retries[key])
        direct = self.dispatched.get((repo, job.get('run')))
        if direct:
            return single(direct)
        sha = trigger.get('sha') or ''
        if trigger.get('event') != 'push' or len(sha)<7:
            return None
        return single(chat for (project,short,ref),chats in self.pushes.items()
                      if project==repo and sha.startswith(short) and ref==trigger.get('ref')
                      for chat in chats)

    def chain(self, chat):
        out = []
        while UUID.fullmatch(str(chat)) and chat not in out and len(out)<32:
            out.append(chat)
            chat = self.parents.get(chat)
        return out
